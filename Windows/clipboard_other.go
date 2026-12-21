//go:build !windows

package main

import "sync"

// An in-process clipboard so the viewer and its tests run off Windows.
var localClipboard struct {
	sync.Mutex
	text string
}

func readClipboard() (string, error) {
	localClipboard.Lock()
	defer localClipboard.Unlock()
	return localClipboard.text, nil
}

func writeClipboard(text string) error {
	if !validClipboardText(text) {
		return errClipboardText
	}
	localClipboard.Lock()
	defer localClipboard.Unlock()
	localClipboard.text = text
	return nil
}
