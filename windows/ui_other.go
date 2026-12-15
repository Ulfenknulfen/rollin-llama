// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler

//go:build !windows

package main

import (
	"fmt"
	"os"
	"os/exec"
)

func tr(en, de string) string { return en }

func runUI() {
	fmt.Println("Rollin' Llama Web Flasher running at", appURL, "- press Ctrl+C to quit.")
	select {}
}

func openBrowser(url string) {
	if exec.Command("xdg-open", url).Start() != nil {
		fmt.Println("Please open", url, "in Chrome or Edge.")
	}
}

func fail(msg string) {
	fmt.Println("Error:", msg)
	os.Exit(1)
}
