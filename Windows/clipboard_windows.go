package main

import (
	"errors"
	"runtime"
	"syscall"
	"time"
	"unicode/utf16"
	"unsafe"
)

const (
	cfUnicodeText = 13
	gmemMoveable  = 0x0002
)

var (
	kernel         = syscall.NewLazyDLL("kernel32.dll")
	openClipboard  = user.NewProc("OpenClipboard")
	closeClipboard = user.NewProc("CloseClipboard")
	emptyClipboard = user.NewProc("EmptyClipboard")
	getClipData    = user.NewProc("GetClipboardData")
	setClipData    = user.NewProc("SetClipboardData")
	clipFormat     = user.NewProc("IsClipboardFormatAvailable")
	globalAlloc    = kernel.NewProc("GlobalAlloc")
	globalFree     = kernel.NewProc("GlobalFree")
	globalLock     = kernel.NewProc("GlobalLock")
	globalUnlock   = kernel.NewProc("GlobalUnlock")
	globalSize     = kernel.NewProc("GlobalSize")
)

var errClipboardBusy = errors.New("剪贴板正被其他程序占用，请稍后重试。")

// Another process may hold the clipboard briefly. OpenClipboard and
// CloseClipboard must run on the same OS thread.
func withClipboard(f func() error) error {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	opened := false
	for i := 0; i < 20; i++ {
		if r, _, _ := openClipboard.Call(0); r != 0 {
			opened = true
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	if !opened {
		return errClipboardBusy
	}
	defer closeClipboard.Call()
	return f()
}

func readClipboard() (string, error) {
	var text string
	err := withClipboard(func() error {
		if r, _, _ := clipFormat.Call(cfUnicodeText); r == 0 {
			return nil // Empty or non-text clipboard reads as empty text.
		}
		h, _, _ := getClipData.Call(cfUnicodeText)
		if h == 0 {
			return errors.New("无法读取剪贴板。")
		}
		size, _, _ := globalSize.Call(h)
		p, _, _ := globalLock.Call(h)
		if p == 0 {
			return errors.New("无法读取剪贴板。")
		}
		defer globalUnlock.Call(h)
		// Bound the read by the allocation, not by an unterminated buffer.
		units := unsafe.Slice((*uint16)(unsafe.Pointer(p)), size/2)
		n := 0
		for n < len(units) && units[n] != 0 {
			n++
		}
		if n > maxClipboardText {
			return errClipboardText
		}
		text = string(utf16.Decode(units[:n]))
		return nil
	})
	return text, err
}

func writeClipboard(text string) error {
	if !validClipboardText(text) {
		return errClipboardText
	}
	units := append(utf16.Encode([]rune(text)), 0)
	return withClipboard(func() error {
		if r, _, _ := emptyClipboard.Call(); r == 0 {
			return errors.New("无法清空剪贴板。")
		}
		h, _, _ := globalAlloc.Call(gmemMoveable, uintptr(len(units)*2))
		if h == 0 {
			return errors.New("无法写入剪贴板。")
		}
		p, _, _ := globalLock.Call(h)
		if p == 0 {
			globalFree.Call(h)
			return errors.New("无法写入剪贴板。")
		}
		copy(unsafe.Slice((*uint16)(unsafe.Pointer(p)), len(units)), units)
		globalUnlock.Call(h)
		// After a successful SetClipboardData the system owns the memory.
		if r, _, _ := setClipData.Call(cfUnicodeText, h); r == 0 {
			globalFree.Call(h)
			return errors.New("无法写入剪贴板。")
		}
		return nil
	})
}

func (d *winDesktop) clipboardText() (string, error)     { return readClipboard() }
func (d *winDesktop) setClipboardText(text string) error { return writeClipboard(text) }
