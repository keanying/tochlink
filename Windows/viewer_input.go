package main

import (
	"errors"
	"math"
	"strings"
	"time"
)

// viewerInput is one event from the controller page. Coordinates are
// normalized to the shared picture (0…1); deltas are fractions of it.
type viewerInput struct {
	T       string   `json:"t"`
	X       float64  `json:"x"`
	Y       float64  `json:"y"`
	DX      float64  `json:"dx"`
	DY      float64  `json:"dy"`
	Button  int      `json:"button"`
	Notches int      `json:"notches"`
	Key     string   `json:"key"`
	Mods    []string `json:"mods"`
	Text    string   `json:"text"`
}

var errInvalidInput = errors.New("无效操作。")

// The host key vocabulary shared by the Windows and Mac hosts.
var viewerKeys = func() map[string]bool {
	keys := map[string]bool{}
	for _, k := range strings.Split("abcdefghijklmnopqrstuvwxyz0123456789", "") {
		keys[k] = true
	}
	for _, k := range []string{"-", "=", "[", "]", "\\", ";", "'", ",", ".", "/", "`", "←", "→", "↑", "↓", "⌫", "↩", "Esc", "Tab", "space", "Home", "End", "Del", "PgUp", "PgDn", "Ins"} {
		keys[k] = true
	}
	for i := 1; i <= 12; i++ {
		keys["F"+itoa(i)] = true
	}
	return keys
}()

func itoa(i int) string {
	if i < 10 {
		return string(rune('0' + i))
	}
	return "1" + string(rune('0'+i-10))
}

// hostKey builds a manualKey chord such as "⌃|⇧|t". On a Mac host the
// Windows Ctrl key acts as Command, so Ctrl+C copies on either system.
func hostKey(platform, key string, mods []string) (string, error) {
	if !viewerKeys[key] || len(mods) > 4 {
		return "", errInvalidInput
	}
	mac := platform == "macos" || platform == "macOS"
	if mac && key == "Ins" {
		return "", errors.New("Mac 没有 Insert 键。")
	}
	names := map[string]string{"ctrl": "⌃", "alt": "⌥", "shift": "⇧", "meta": "Win"}
	if mac {
		names["ctrl"], names["meta"] = "⌘", "⌃"
	}
	order := []string{"ctrl", "meta", "alt", "shift"}
	seen := map[string]bool{}
	for _, m := range mods {
		if names[m] == "" || seen[m] {
			return "", errInvalidInput
		}
		seen[m] = true
	}
	var parts []string
	for _, m := range order {
		if seen[m] {
			parts = append(parts, names[m])
		}
	}
	return strings.Join(append(parts, key), "|"), nil
}

func unit(v float64) bool { return v >= 0 && v <= 1 && !math.IsNaN(v) }

type point struct {
	X float64 `json:"_0"`
	Y float64 `json:"_1"`
}

type relative struct {
	Kind string  `json:"_0"`
	X    float64 `json:"_1"`
	Y    float64 `json:"_2"`
}

type scrollArgs struct {
	X     float64 `json:"_0"`
	Y     float64 `json:"_1"`
	Delta int     `json:"_2"`
}

type single struct {
	Value string `json:"_0"`
}

// clipboardSync is the controller's local side: this PC's clipboard.
type clipboardSync struct {
	read  func() (string, error)
	write func(string) error
}

var systemClipboard = clipboardSync{read: readClipboard, write: writeClipboard}

// apply executes one page event. It returns a short message for the page
// when the event finished something the user should know about.
func (s *remoteSession) apply(ev viewerInput, sync bool, local clipboardSync) (string, error) {
	switch ev.T {
	case "move":
		if !unit(ev.X) || !unit(ev.Y) {
			return "", nil
		}
		return "", s.gesture("pointerMove", point{ev.X, ev.Y}, false)
	case "click":
		if !unit(ev.X) || !unit(ev.Y) {
			return "", errInvalidInput
		}
		name := "click"
		if ev.Button == 2 {
			name = "secondaryClick"
		}
		return "", s.gesture(name, point{ev.X, ev.Y}, false)
	case "dragStart":
		if !unit(ev.X) || !unit(ev.Y) {
			return "", errInvalidInput
		}
		if err := s.gesture("pointerMove", point{ev.X, ev.Y}, false); err != nil {
			return "", err
		}
		return "", s.gesture("padRelative", relative{"dragDown", 0, 0}, true)
	case "dragMove":
		if math.Abs(ev.DX) > 1 || math.Abs(ev.DY) > 1 || math.IsNaN(ev.DX) || math.IsNaN(ev.DY) {
			return "", errInvalidInput
		}
		return "", s.gesture("padRelative", relative{"dragMove", ev.DX, ev.DY}, false)
	case "dragEnd":
		return "", s.gesture("padRelative", relative{"dragUp", 0, 0}, false)
	case "wheel":
		if !unit(ev.X) || !unit(ev.Y) || ev.Notches == 0 {
			return "", errInvalidInput
		}
		return "", s.gesture("scroll", scrollArgs{ev.X, ev.Y, max(-10, min(10, ev.Notches))}, false)
	case "text":
		if ev.Text == "" || len(ev.Text) > 4096 {
			return "", errInvalidInput
		}
		return "", s.gesture("manualText", single{ev.Text}, false)
	case "key":
		chord, err := hostKey(s.platform, ev.Key, ev.Mods)
		if err != nil {
			return "", err
		}
		return "", s.gesture("manualKey", single{chord}, false)
	case "copy":
		// Copy or cut on the remote computer, then bring its text here.
		chord, err := hostKey(s.platform, ev.Key, ev.Mods)
		if err != nil {
			return "", err
		}
		if err = s.gesture("manualKey", single{chord}, true); err != nil || !sync || !s.clipboard {
			return "", err
		}
		// Applications update the clipboard shortly after the key press.
		time.Sleep(250 * time.Millisecond)
		text, err := s.remoteClipboard()
		if err != nil {
			return "", err
		}
		if text == "" {
			return "", nil
		}
		if err = local.write(text); err != nil {
			return "", err
		}
		return "已复制到本机剪贴板", nil
	case "paste":
		// Send this computer's text first, then paste on the remote one.
		chord, err := hostKey(s.platform, ev.Key, ev.Mods)
		if err != nil {
			return "", err
		}
		if sync && s.clipboard {
			text, err := local.read()
			if err != nil {
				return "", err
			}
			if text != "" {
				if err = s.setRemoteClipboard(text); err != nil {
					return "", err
				}
			}
		}
		return "", s.gesture("manualKey", single{chord}, true)
	case "pullClipboard":
		text, err := s.remoteClipboard()
		if err != nil {
			return "", err
		}
		if err = local.write(text); err != nil {
			return "", err
		}
		return "已取回远程剪贴板", nil
	case "pushClipboard":
		text, err := local.read()
		if err != nil {
			return "", err
		}
		if err = s.setRemoteClipboard(text); err != nil {
			return "", err
		}
		return "已发送本机剪贴板", nil
	}
	return "", errInvalidInput
}
