// kanata-probe: minimal static probe binary for kanata.
// Injected via virtiofs into Pod VMs and invoked via execInContainer.
// All subcommands return 0 on success, 1 on failure.
package main

import (
	"crypto/tls"
	"encoding/binary"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"sync"
	"time"
)

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: kanata-probe <httpget|tcp|writefile|portforward|route> [flags/args]")
		os.Exit(1)
	}

	subcmd := os.Args[1]
	args := os.Args[2:]

	switch subcmd {
	case "httpget":
		os.Exit(runHTTPGet(args))
	case "tcp":
		os.Exit(runTCP(args))
	case "writefile":
		os.Exit(runWriteFile(args))
	case "portforward":
		os.Exit(runPortForward(args))
	case "route":
		os.Exit(runRoute(args))
	case "tcp-proxy":
		os.Exit(runTCPProxy(args))
	default:
		fmt.Fprintf(os.Stderr, "unknown subcommand: %s\n", subcmd)
		os.Exit(1)
	}
}

// runHTTPGet implements:
//
//	kanata-probe httpget --url <URL> --timeout <sec> [--insecure] [--header 'K: V']...
//
// HTTP/HTTPS GET. exit 0 on status 200-399, exit 1 otherwise.
func runHTTPGet(args []string) int {
	fs := flag.NewFlagSet("httpget", flag.ContinueOnError)
	urlFlag := fs.String("url", "", "URL to GET")
	timeoutFlag := fs.Float64("timeout", 1, "timeout in seconds")
	insecureFlag := fs.Bool("insecure", false, "skip TLS certificate verification")
	headers := &multiFlag{}
	fs.Var(headers, "header", "HTTP header in 'Key: Value' form (repeatable)")

	if err := fs.Parse(args); err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}

	if *urlFlag == "" {
		fmt.Fprintln(os.Stderr, "httpget: --url is required")
		return 1
	}

	timeout := time.Duration(float64(time.Second) * (*timeoutFlag))
	tlsConf := &tls.Config{InsecureSkipVerify: *insecureFlag} //nolint:gosec // intentional for kubelet-equivalent probe
	transport := &http.Transport{TLSClientConfig: tlsConf}
	client := &http.Client{
		Timeout:   timeout,
		Transport: transport,
		// do not follow redirects; a redirect is still a valid response (3xx → exit 0)
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}

	req, err := http.NewRequest(http.MethodGet, *urlFlag, nil)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	for _, h := range headers.values {
		k, v, ok := splitHeader(h)
		if !ok {
			fmt.Fprintf(os.Stderr, "httpget: malformed header %q\n", h)
			return 1
		}
		req.Header.Add(k, v)
	}

	resp, err := client.Do(req)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	defer resp.Body.Close()
	// drain body so connection can be reused (not critical for probe, but tidy)
	_, _ = io.Copy(io.Discard, resp.Body)

	if resp.StatusCode >= 200 && resp.StatusCode < 400 {
		return 0
	}
	fmt.Fprintf(os.Stderr, "httpget: status %d\n", resp.StatusCode)
	return 1
}

// runTCP implements:
//
//	kanata-probe tcp --host <H> --port <P> --timeout <sec>
//
// TCP connect. exit 0 on success, exit 1 on failure.
func runTCP(args []string) int {
	fs := flag.NewFlagSet("tcp", flag.ContinueOnError)
	hostFlag := fs.String("host", "", "target host")
	portFlag := fs.Int("port", 0, "target port")
	timeoutFlag := fs.Float64("timeout", 1, "timeout in seconds")

	if err := fs.Parse(args); err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}

	if *hostFlag == "" {
		fmt.Fprintln(os.Stderr, "tcp: --host is required")
		return 1
	}
	if *portFlag == 0 {
		fmt.Fprintln(os.Stderr, "tcp: --port is required")
		return 1
	}

	addr := net.JoinHostPort(*hostFlag, strconv.Itoa(*portFlag))
	timeout := time.Duration(float64(time.Second) * (*timeoutFlag))

	conn, err := net.DialTimeout("tcp", addr, timeout)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	conn.Close()
	return 0
}

// runWriteFile implements:
//
//	kanata-probe writefile --path <PATH>
//
// Reads stdin and writes it to PATH, creating parent dirs as needed.
func runWriteFile(args []string) int {
	fs := flag.NewFlagSet("writefile", flag.ContinueOnError)
	pathFlag := fs.String("path", "", "destination file path")

	if err := fs.Parse(args); err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}

	if *pathFlag == "" {
		fmt.Fprintln(os.Stderr, "writefile: --path is required")
		return 1
	}

	if err := os.MkdirAll(filepath.Dir(*pathFlag), 0o755); err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}

	data, err := io.ReadAll(os.Stdin)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}

	if err := os.WriteFile(*pathFlag, data, 0o644); err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	return 0
}

// runPortForward implements:
//
//	kanata-probe portforward --host <H> --port <P>
//
// Connects to host:port via TCP and bidirectionally pipes stdin↔conn / conn↔stdout.
// exit 0 on normal close, exit 1 on connect failure.
func runPortForward(args []string) int {
	fs := flag.NewFlagSet("portforward", flag.ContinueOnError)
	hostFlag := fs.String("host", "127.0.0.1", "target host")
	portFlag := fs.Int("port", 0, "target port")

	if err := fs.Parse(args); err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}

	if *portFlag == 0 {
		fmt.Fprintln(os.Stderr, "portforward: --port is required")
		return 1
	}

	conn, err := net.DialTimeout("tcp", net.JoinHostPort(*hostFlag, strconv.Itoa(*portFlag)), 10*time.Second)
	if err != nil {
		fmt.Fprintln(os.Stderr, "portforward:", err)
		return 1
	}
	defer conn.Close()

	done := make(chan struct{}, 2)
	go func() {
		io.Copy(conn, os.Stdin) //nolint:errcheck
		if tc, ok := conn.(*net.TCPConn); ok {
			tc.CloseWrite() //nolint:errcheck
		}
		done <- struct{}{}
	}()
	go func() {
		io.Copy(os.Stdout, conn) //nolint:errcheck
		done <- struct{}{}
	}()
	<-done
	return 0
}

// ────────────────────────────────────────────────────────────────────────────
// tcp-proxy subcommand
// ────────────────────────────────────────────────────────────────────────────

// Frame flag constants.
const (
	flagSYN  uint8 = 0x01
	flagFIN  uint8 = 0x02
	flagRST  uint8 = 0x04
	flagDATA uint8 = 0x00

	maxPayload = 65536
)

// frameHeader is the fixed 9-byte prefix of every frame.
//
//	[stream_id: 4 bytes BE] [flags: 1 byte] [length: 4 bytes BE]
const frameHeaderSize = 9

// readFrame reads exactly one frame from r.
// It uses io.ReadFull for both the header and the payload so partial reads
// from the underlying stream do not corrupt framing.
func readFrame(r io.Reader) (streamID uint32, flags uint8, payload []byte, err error) {
	hdr := make([]byte, frameHeaderSize)
	if _, err = io.ReadFull(r, hdr); err != nil {
		return
	}
	streamID = binary.BigEndian.Uint32(hdr[0:4])
	flags = hdr[4]
	length := binary.BigEndian.Uint32(hdr[5:9])
	if length > maxPayload {
		err = fmt.Errorf("tcp-proxy: frame length %d exceeds max %d", length, maxPayload)
		return
	}
	if length > 0 {
		payload = make([]byte, length)
		if _, err = io.ReadFull(r, payload); err != nil {
			return
		}
	}
	return
}

// writeFrame serialises and writes a single frame to w under mu.
// mu must be held for the entire write so concurrent goroutines do not
// interleave frame bytes on stdout.
func writeFrame(w io.Writer, mu *sync.Mutex, streamID uint32, flags uint8, payload []byte) error {
	frame := make([]byte, frameHeaderSize+len(payload))
	binary.BigEndian.PutUint32(frame[0:4], streamID)
	frame[4] = flags
	binary.BigEndian.PutUint32(frame[5:9], uint32(len(payload)))
	copy(frame[frameHeaderSize:], payload)

	mu.Lock()
	defer mu.Unlock()
	_, err := w.Write(frame)
	return err
}

// runTCPProxy implements:
//
//	kanata-probe tcp-proxy --upstream <host:port>
//
// Reads multiplexed frames from stdin and proxies each logical stream to the
// configured upstream TCP address.  Frames written to stdout carry replies.
// A single persistent process replaces the per-connection portforward model,
// eliminating vminitd process saturation.
func runTCPProxy(args []string) int {
	fs := flag.NewFlagSet("tcp-proxy", flag.ContinueOnError)
	upstreamFlag := fs.String("upstream", "", "upstream address as host:port (required)")

	if err := fs.Parse(args); err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	if *upstreamFlag == "" {
		fmt.Fprintln(os.Stderr, "tcp-proxy: --upstream is required")
		return 1
	}
	upstream := *upstreamFlag

	// streams maps stream_id → open TCP connection.
	var streamsMu sync.Mutex
	streams := make(map[uint32]net.Conn)

	// stdoutMu serialises all writes to stdout; stdout is the data channel and
	// must never have interleaved partial frame bytes from concurrent goroutines.
	var stdoutMu sync.Mutex

	// closeStream removes the connection from the map and closes it, holding
	// streamsMu for the map operation only (not across the network close).
	closeStream := func(id uint32) {
		streamsMu.Lock()
		conn, ok := streams[id]
		if ok {
			delete(streams, id)
		}
		streamsMu.Unlock()
		if ok {
			conn.Close()
		}
	}

	// closeAll closes every open stream and drains the map. Called on stdin EOF.
	closeAll := func() {
		streamsMu.Lock()
		conns := make([]net.Conn, 0, len(streams))
		for id, c := range streams {
			conns = append(conns, c)
			delete(streams, id)
		}
		streamsMu.Unlock()
		for _, c := range conns {
			c.Close()
		}
	}

	for {
		streamID, flags, payload, err := readFrame(os.Stdin)
		if err != nil {
			if err == io.EOF || err == io.ErrUnexpectedEOF {
				// Stdin closed: peer is done; drain all connections and exit cleanly.
				closeAll()
				return 0
			}
			fmt.Fprintf(os.Stderr, "tcp-proxy: read frame: %v\n", err)
			closeAll()
			return 1
		}

		switch flags {
		case flagSYN:
			// Open a new upstream connection for this stream_id.
			conn, dialErr := net.DialTimeout("tcp", upstream, 10*time.Second)
			if dialErr != nil {
				fmt.Fprintf(os.Stderr, "tcp-proxy: dial %s (stream %d): %v\n", upstream, streamID, dialErr)
				// Inform the client that this stream could not be established.
				if wErr := writeFrame(os.Stdout, &stdoutMu, streamID, flagRST, nil); wErr != nil {
					fmt.Fprintf(os.Stderr, "tcp-proxy: write RST (stream %d): %v\n", streamID, wErr)
				}
				continue
			}

			streamsMu.Lock()
			if old, exists := streams[streamID]; exists {
				// Close the old connection before overwriting. The old goroutine's
				// Read will fail; we guard below so it won't delete the new entry.
				delete(streams, streamID)
				old.Close()
			}
			streams[streamID] = conn
			streamsMu.Unlock()

			// Start a goroutine that pumps upstream → stdout as DATA frames,
			// and sends a FIN when the upstream connection closes.
			go func(id uint32, c net.Conn) {
				buf := make([]byte, maxPayload)
				for {
					n, readErr := c.Read(buf)
					if n > 0 {
						if wErr := writeFrame(os.Stdout, &stdoutMu, id, flagDATA, buf[:n]); wErr != nil {
							fmt.Fprintf(os.Stderr, "tcp-proxy: write DATA (stream %d): %v\n", id, wErr)
							break
						}
					}
					if readErr != nil {
						// EOF or any error: send FIN and clean up.
						// Remove from map first so the main loop does not try to write
						// to a half-closed connection.
						// Only remove/close if OUR connection is still the one in the map;
						// a duplicate SYN may have already replaced it with a newer conn.
						streamsMu.Lock()
						current, stillOpen := streams[id]
						if stillOpen && current == c {
							delete(streams, id)
						} else {
							stillOpen = false
						}
						streamsMu.Unlock()
						if stillOpen {
							c.Close()
							if wErr := writeFrame(os.Stdout, &stdoutMu, id, flagFIN, nil); wErr != nil {
								fmt.Fprintf(os.Stderr, "tcp-proxy: write FIN (stream %d): %v\n", id, wErr)
							}
						}
						return
					}
				}
				// Write error path: close without sending FIN (channel may be broken).
				// Guard against replacing a newer connection that reused the same stream ID.
				streamsMu.Lock()
				current, stillOpen := streams[id]
				if stillOpen && current == c {
					delete(streams, id)
				} else {
					stillOpen = false
				}
				streamsMu.Unlock()
				if stillOpen {
					c.Close()
				}
			}(streamID, conn)

		case flagDATA:
			streamsMu.Lock()
			conn, ok := streams[streamID]
			streamsMu.Unlock()
			if !ok {
				// Stream already gone; tell the client.
				if wErr := writeFrame(os.Stdout, &stdoutMu, streamID, flagRST, nil); wErr != nil {
					fmt.Fprintf(os.Stderr, "tcp-proxy: write RST (stream %d): %v\n", streamID, wErr)
				}
				continue
			}
			if _, wErr := conn.Write(payload); wErr != nil {
				fmt.Fprintf(os.Stderr, "tcp-proxy: write to upstream (stream %d): %v\n", streamID, wErr)
				closeStream(streamID)
				if wErr2 := writeFrame(os.Stdout, &stdoutMu, streamID, flagRST, nil); wErr2 != nil {
					fmt.Fprintf(os.Stderr, "tcp-proxy: write RST (stream %d): %v\n", streamID, wErr2)
				}
			}

		case flagFIN:
			// Write any trailing payload, then close.
			streamsMu.Lock()
			conn, ok := streams[streamID]
			streamsMu.Unlock()
			if ok && len(payload) > 0 {
				if _, wErr := conn.Write(payload); wErr != nil {
					fmt.Fprintf(os.Stderr, "tcp-proxy: write FIN payload (stream %d): %v\n", streamID, wErr)
				}
			}
			closeStream(streamID)

		case flagRST:
			// Abort immediately; do not write anything back.
			closeStream(streamID)

		default:
			fmt.Fprintf(os.Stderr, "tcp-proxy: unknown flags 0x%02x (stream %d), ignoring\n", flags, streamID)
		}
	}
}

// multiFlag allows a flag to be specified multiple times.
type multiFlag struct {
	values []string
}

func (m *multiFlag) String() string { return "" }

func (m *multiFlag) Set(v string) error {
	m.values = append(m.values, v)
	return nil
}

// splitHeader splits "Key: Value" into ("Key", "Value", true).
func splitHeader(h string) (string, string, bool) {
	for i := 0; i < len(h); i++ {
		if h[i] == ':' {
			k := h[:i]
			v := h[i+1:]
			if len(v) > 0 && v[0] == ' ' {
				v = v[1:]
			}
			return k, v, true
		}
	}
	return "", "", false
}
