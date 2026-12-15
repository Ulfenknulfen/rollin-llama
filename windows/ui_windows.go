// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler

//go:build windows

package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"syscall"
	"unsafe"
)

var (
	user32   = syscall.NewLazyDLL("user32.dll")
	shell32  = syscall.NewLazyDLL("shell32.dll")
	kernel32 = syscall.NewLazyDLL("kernel32.dll")

	pRegisterClassExW       = user32.NewProc("RegisterClassExW")
	pCreateWindowExW        = user32.NewProc("CreateWindowExW")
	pDefWindowProcW         = user32.NewProc("DefWindowProcW")
	pGetMessageW            = user32.NewProc("GetMessageW")
	pTranslateMessage       = user32.NewProc("TranslateMessage")
	pDispatchMessageW       = user32.NewProc("DispatchMessageW")
	pPostQuitMessage        = user32.NewProc("PostQuitMessage")
	pPostMessageW           = user32.NewProc("PostMessageW")
	pDestroyWindow          = user32.NewProc("DestroyWindow")
	pCreatePopupMenu        = user32.NewProc("CreatePopupMenu")
	pAppendMenuW            = user32.NewProc("AppendMenuW")
	pSetMenuDefaultItem     = user32.NewProc("SetMenuDefaultItem")
	pTrackPopupMenu         = user32.NewProc("TrackPopupMenu")
	pDestroyMenu            = user32.NewProc("DestroyMenu")
	pSetForegroundWindow    = user32.NewProc("SetForegroundWindow")
	pGetCursorPos           = user32.NewProc("GetCursorPos")
	pLoadImageW             = user32.NewProc("LoadImageW")
	pGetSystemMetrics       = user32.NewProc("GetSystemMetrics")
	pMessageBoxW            = user32.NewProc("MessageBoxW")
	pRegisterWindowMessageW = user32.NewProc("RegisterWindowMessageW")
	pShellNotifyIconW       = shell32.NewProc("Shell_NotifyIconW")
	pGetModuleHandleW       = kernel32.NewProc("GetModuleHandleW")
	pGetUserDefaultUILang   = kernel32.NewProc("GetUserDefaultUILanguage")
)

const (
	wmDestroy     = 0x0002
	wmCommand     = 0x0111
	wmNull        = 0x0000
	wmApp         = 0x8000
	wmTray        = wmApp + 1
	wmLButtonUp   = 0x0202
	wmRButtonUp   = 0x0205
	wmContextMenu = 0x007B

	nimAdd    = 0
	nimModify = 1
	nimDelete = 2
	nifMsg    = 0x01
	nifIcon   = 0x02
	nifTip    = 0x04
	nifInfo   = 0x10
	niifUser  = 0x04
	niifLarge = 0x20

	mfString    = 0x0000
	mfSeparator = 0x0800
	tpmRetCmd   = 0x0100
	tpmRightBtn = 0x0002
	tpmBottom   = 0x0020

	imageIcon = 1
	smCxIcon  = 11
	smCyIcon  = 12
	smCxSmIco = 49
	smCySmIco = 50

	cmdOpen = 1
	cmdQuit = 2
)

type wndClassEx struct {
	cbSize        uint32
	style         uint32
	lpfnWndProc   uintptr
	cbClsExtra    int32
	cbWndExtra    int32
	hInstance     uintptr
	hIcon         uintptr
	hCursor       uintptr
	hbrBackground uintptr
	lpszMenuName  *uint16
	lpszClassName *uint16
	hIconSm       uintptr
}

type msgT struct {
	hwnd    uintptr
	message uint32
	wParam  uintptr
	lParam  uintptr
	time    uint32
	ptX     int32
	ptY     int32
	private uint32
}

type notifyIconData struct {
	cbSize           uint32
	hWnd             uintptr
	uID              uint32
	uFlags           uint32
	uCallbackMessage uint32
	hIcon            uintptr
	szTip            [128]uint16
	dwState          uint32
	dwStateMask      uint32
	szInfo           [256]uint16
	uVersion         uint32
	szInfoTitle      [64]uint16
	dwInfoFlags      uint32
	guidItem         [16]byte
	hBalloonIcon     uintptr
}

var (
	hwnd           uintptr
	iconSmall      uintptr
	iconLarge      uintptr
	taskbarCreated uintptr
)

// tr picks the German text on a German Windows.
func tr(en, de string) string {
	if l, _, _ := pGetUserDefaultUILang.Call(); l&0x3FF == 0x07 {
		return de
	}
	return en
}

func u16(s string) *uint16 { p, _ := syscall.UTF16PtrFromString(s); return p }

func copyU16(dst []uint16, s string) {
	src, _ := syscall.UTF16FromString(s)
	if len(src) > len(dst) {
		src = src[:len(dst)-1]
		src = append(src, 0)
	}
	copy(dst, src)
}

func loadIcon(hInst uintptr, cxMetric, cyMetric uintptr) uintptr {
	cx, _, _ := pGetSystemMetrics.Call(cxMetric)
	cy, _, _ := pGetSystemMetrics.Call(cyMetric)
	h, _, _ := pLoadImageW.Call(hInst, 1, imageIcon, cx, cy, 0)
	return h
}

func trayData(flags uint32) *notifyIconData {
	nid := &notifyIconData{
		hWnd:             hwnd,
		uID:              1,
		uFlags:           flags,
		uCallbackMessage: wmTray,
		hIcon:            iconSmall,
	}
	nid.cbSize = uint32(unsafe.Sizeof(*nid))
	copyU16(nid.szTip[:], "Rollin' Llama Web Flasher – "+appURL)
	return nid
}

func addTray(balloon bool) {
	nid := trayData(nifMsg | nifIcon | nifTip)
	pShellNotifyIconW.Call(nimAdd, uintptr(unsafe.Pointer(nid)))
	if balloon {
		nid.uFlags = nifInfo
		copyU16(nid.szInfoTitle[:], tr("Rollin' Llama Web Flasher is running", "Rollin' Llama Web Flasher läuft"))
		copyU16(nid.szInfo[:], tr("Click the llama to open the flasher, right-click to quit.",
			"Klick auf das Lama öffnet den Flasher, Rechtsklick zum Beenden."))
		nid.dwInfoFlags = niifUser | niifLarge
		nid.hBalloonIcon = iconLarge
		pShellNotifyIconW.Call(nimModify, uintptr(unsafe.Pointer(nid)))
	}
}

func removeTray() {
	nid := trayData(0)
	pShellNotifyIconW.Call(nimDelete, uintptr(unsafe.Pointer(nid)))
}

func showMenu() {
	menu, _, _ := pCreatePopupMenu.Call()
	pAppendMenuW.Call(menu, mfString, cmdOpen, uintptr(unsafe.Pointer(u16(tr("Open flasher in browser", "Flasher im Browser öffnen")))))
	pAppendMenuW.Call(menu, mfSeparator, 0, 0)
	pAppendMenuW.Call(menu, mfString, cmdQuit, uintptr(unsafe.Pointer(u16(tr("Quit", "Beenden")))))
	pSetMenuDefaultItem.Call(menu, cmdOpen, 0)

	var pt struct{ x, y int32 }
	pGetCursorPos.Call(uintptr(unsafe.Pointer(&pt)))
	pSetForegroundWindow.Call(hwnd)
	cmd, _, _ := pTrackPopupMenu.Call(menu, tpmRetCmd|tpmRightBtn|tpmBottom,
		uintptr(pt.x), uintptr(pt.y), 0, hwnd, 0)
	pPostMessageW.Call(hwnd, wmNull, 0, 0)
	pDestroyMenu.Call(menu)

	switch cmd {
	case cmdOpen:
		go openBrowser(appURL)
	case cmdQuit:
		removeTray()
		pDestroyWindow.Call(hwnd)
	}
}

func wndProc(h, msg, wParam, lParam uintptr) uintptr {
	switch {
	case msg == wmTray:
		switch lParam & 0xFFFF {
		case wmLButtonUp:
			go openBrowser(appURL)
		case wmRButtonUp, wmContextMenu:
			showMenu()
		}
		return 0
	case msg == wmDestroy:
		pPostQuitMessage.Call(0)
		return 0
	case taskbarCreated != 0 && msg == taskbarCreated:
		addTray(false) // Explorer restarted
		return 0
	}
	r, _, _ := pDefWindowProcW.Call(h, msg, wParam, lParam)
	return r
}

func runUI() {
	runtime.LockOSThread()
	hInst, _, _ := pGetModuleHandleW.Call(0)
	iconSmall = loadIcon(hInst, smCxSmIco, smCySmIco)
	iconLarge = loadIcon(hInst, smCxIcon, smCyIcon)
	taskbarCreated, _, _ = pRegisterWindowMessageW.Call(uintptr(unsafe.Pointer(u16("TaskbarCreated"))))

	className := u16("RollinLlamaFlasherTray")
	wc := wndClassEx{
		lpfnWndProc:   syscall.NewCallback(wndProc),
		hInstance:     hInst,
		hIcon:         iconLarge,
		hIconSm:       iconSmall,
		lpszClassName: className,
	}
	wc.cbSize = uint32(unsafe.Sizeof(wc))
	pRegisterClassExW.Call(uintptr(unsafe.Pointer(&wc)))

	hwnd, _, _ = pCreateWindowExW.Call(0, uintptr(unsafe.Pointer(className)),
		uintptr(unsafe.Pointer(u16("Rollin' Llama Web Flasher"))), 0, 0, 0, 0, 0, 0, 0, hInst, 0)
	if hwnd == 0 {
		fail(tr("Could not create the tray icon window.", "Das Symbol im Infobereich konnte nicht angelegt werden."))
	}
	addTray(true)

	var m msgT
	for {
		r, _, _ := pGetMessageW.Call(uintptr(unsafe.Pointer(&m)), 0, 0, 0)
		if int32(r) <= 0 {
			break
		}
		pTranslateMessage.Call(uintptr(unsafe.Pointer(&m)))
		pDispatchMessageW.Call(uintptr(unsafe.Pointer(&m)))
	}
	os.Exit(0)
}

// Prefer a Chromium browser (WebUSB/WebMIDI), else the default browser.
func openBrowser(url string) {
	for _, env := range []string{"ProgramFiles", "ProgramFiles(x86)", "LocalAppData"} {
		base := os.Getenv(env)
		if base == "" {
			continue
		}
		for _, rel := range []string{`Google\Chrome\Application\chrome.exe`, `Microsoft\Edge\Application\msedge.exe`} {
			p := filepath.Join(base, rel)
			if _, err := os.Stat(p); err == nil && exec.Command(p, url).Start() == nil {
				return
			}
		}
	}
	_ = exec.Command("rundll32", "url.dll,FileProtocolHandler", url).Start()
}

func fail(msg string) {
	pMessageBoxW.Call(0, uintptr(unsafe.Pointer(u16(msg))),
		uintptr(unsafe.Pointer(u16("Rollin' Llama Web Flasher"))), 0x10)
	os.Exit(1)
}
