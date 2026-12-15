// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// Rollin' Llama Web Flasher – standalone Windows launcher.
// Serves the embedded web flasher (a copy of docs/, put in place by build.sh)
// on http://localhost, a secure context for WebUSB/WebMIDI, and opens it in
// Chrome or Edge.
package main

import (
	"crypto/sha256"
	"embed"
	"fmt"
	"io/fs"
	"mime"
	"net"
	"net/http"
	"os"
	"strconv"
	"time"
)

//go:embed flasher
var content embed.FS

const marker = "X-Rollin-Llama"

// buildID tells this build apart from another version that may be running.
func buildID() string {
	b, _ := content.ReadFile("flasher/build.json")
	return fmt.Sprintf("%x", sha256.Sum256(b))[:16]
}

var appURL string

func main() {
	start := 8000
	if len(os.Args) > 1 {
		if p, err := strconv.Atoi(os.Args[1]); err == nil {
			start = p
		}
	}

	// This build already running? Then just open that instance's page.
	if u := findRunning(start); u != "" {
		openBrowser(u)
		return
	}

	_ = mime.AddExtensionType(".js", "text/javascript")
	_ = mime.AddExtensionType(".mjs", "text/javascript")
	_ = mime.AddExtensionType(".json", "application/json")
	_ = mime.AddExtensionType(".svg", "image/svg+xml")

	sub, err := fs.Sub(content, "flasher")
	if err != nil {
		fail(err.Error())
	}
	files := http.FileServer(http.FS(sub))
	id := buildID()
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set(marker, id)
		files.ServeHTTP(w, r)
	})

	var ln net.Listener
	for port := start; port < start+50; port++ {
		ln, err = net.Listen("tcp", "127.0.0.1:"+strconv.Itoa(port))
		if err == nil {
			appURL = fmt.Sprintf("http://localhost:%d/", port)
			break
		}
	}
	if ln == nil {
		fail(fmt.Sprintf(tr("No free port between %d and %d.", "Kein freier Port zwischen %d und %d."), start, start+49))
	}

	go func() {
		if err := http.Serve(ln, handler); err != nil {
			fail(err.Error())
		}
	}()
	go func() {
		time.Sleep(300 * time.Millisecond)
		openBrowser(appURL)
	}()

	runUI() // blocks until "Quit"
}

func findRunning(start int) string {
	c := http.Client{Timeout: 250 * time.Millisecond}
	for port := start; port < start+50; port++ {
		conn, err := net.DialTimeout("tcp", "127.0.0.1:"+strconv.Itoa(port), 100*time.Millisecond)
		if err != nil {
			continue
		}
		conn.Close()
		u := fmt.Sprintf("http://localhost:%d/", port)
		resp, err := c.Head(u + "build.json")
		if err == nil {
			resp.Body.Close()
			if resp.Header.Get(marker) == buildID() {
				return u
			}
		}
	}
	return ""
}
