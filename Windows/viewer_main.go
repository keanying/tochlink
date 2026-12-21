package main

import "fmt"

// runViewer opens the controller window (sharkode.exe --viewer).
func runViewer() {
	release, err := prepareViewerWindow()
	if err != nil {
		showStartupError(err)
		return
	}
	if release == nil {
		return // Already open, or not on Windows.
	}
	defer release()
	account, err := readViewerAccount()
	if err != nil {
		// An unreadable file (another user, damaged) only means signing in again.
		fmt.Println("远程控制账号：", err)
		account = viewerAccount{}
	}
	page, stop, err := serveViewer(newViewerApp(account))
	if err != nil {
		showStartupError(err)
		return
	}
	defer stop()
	if err := runViewerWindow(page); err != nil {
		showStartupError(err)
	}
}
