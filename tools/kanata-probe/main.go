// kanata-probe: minimal static probe binary for kanata.
// Injected via virtiofs into Pod VMs and invoked via execInContainer.
// All subcommands return 0 on success, 1 on failure.
package main

import (
	"crypto/tls"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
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
