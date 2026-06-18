// echo-server: minimal static HTTP + TCP server for e2e-m15 distroless probe tests.
//
// Listens on:
//   - :8080  HTTP server — returns 200 OK for all GET requests.
//   - :8081  TCP server  — accepts connections and immediately closes them.
//
// Built as a fully static ARM64 binary (CGO_ENABLED=0) and embedded in
// gcr.io/distroless/base-debian12 so that kanata-probe can be exercised
// on an image with no sh/curl/nc/printf.
package main

import (
	"fmt"
	"net"
	"net/http"
	"os"
)

func main() {
	// TCP server on :8081 — accepts and closes connections (tcpSocket probe target).
	ln, err := net.Listen("tcp", ":8081")
	if err != nil {
		fmt.Fprintf(os.Stderr, "echo-server: listen tcp :8081: %v\n", err)
		os.Exit(1)
	}
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				continue
			}
			conn.Close()
		}
	}()

	// HTTP server on :8080 — returns 200 OK (httpGet probe target).
	http.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("ok\n"))
	})
	fmt.Fprintln(os.Stderr, "echo-server: listening on :8080 (HTTP) and :8081 (TCP)")
	if err := http.ListenAndServe(":8080", nil); err != nil {
		fmt.Fprintf(os.Stderr, "echo-server: http: %v\n", err)
		os.Exit(1)
	}
}
