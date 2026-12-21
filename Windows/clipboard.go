package main

import (
	"encoding/json"
	"errors"
	"strings"
	"unicode/utf8"
)

// Plain text only. Files and images keep using the attachment channel.
const maxClipboardText = 256 << 10

var errClipboardText = errors.New("剪贴板内容过大或格式无效。")

// A desktop that can read and replace the system clipboard. The host
// advertises supportsClipboard only when its desktop implements this.
type clipboardDesktop interface {
	clipboardText() (string, error)
	setClipboardText(string) error
}

// validClipboardText rejects oversized text and NUL, which Windows uses as
// the CF_UNICODETEXT terminator. Line breaks and tabs are ordinary text.
func validClipboardText(s string) bool {
	return len(s) <= maxClipboardText && utf8.ValidString(s) && !strings.ContainsRune(s, 0)
}

// clipboardRequest serves {"clipboard":{"_0":"read"}} and
// {"clipboard":{"_0":"write","_1":"text"}}. It runs under the host lock,
// after the paused check, like every other authenticated request.
func (h *host) clipboardRequest(raw json.RawMessage) object {
	d, ok := h.desktop.(clipboardDesktop)
	if !ok {
		return reject("这台电脑暂不支持剪贴板同步，请更新电脑端。")
	}
	var p struct {
		Op   string  `json:"_0"`
		Text *string `json:"_1"`
	}
	if json.Unmarshal(raw, &p) != nil {
		return reject("剪贴板请求无效。")
	}
	switch p.Op {
	case "read":
		if p.Text != nil {
			return reject("剪贴板请求无效。")
		}
		text, err := d.clipboardText()
		if err != nil {
			return reject(err.Error())
		}
		if !validClipboardText(text) {
			return reject(errClipboardText.Error())
		}
		state := h.state(nil)
		state["state"].(object)["_0"].(object)["clipboardText"] = text
		return state
	case "write":
		if p.Text == nil || !validClipboardText(*p.Text) {
			return reject(errClipboardText.Error())
		}
		if err := d.setClipboardText(*p.Text); err != nil {
			return reject(err.Error())
		}
		return h.state(nil)
	default:
		return reject("剪贴板请求无效。")
	}
}
