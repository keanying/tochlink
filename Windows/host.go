package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"strconv"
	"sync"
	"time"
)

type object = map[string]any
type screenContext struct {
	displayID     string
	monitor       monitor
	width, height int
	window        uintptr
	at            time.Time
	pinned        string
	left, top     int
	title         string
}
type windowTarget struct {
	Minimized           bool   `json:"minimized,omitempty"`
	WatchHandle         string `json:"watchHandle,omitempty"`
	OutsideCurrentSpace *bool  `json:"outsideCurrentSpace,omitempty"`
	Icon                []byte `json:"icon,omitempty"`
	ID                  string `json:"id"`
	App                 string `json:"app"`
	Title               string `json:"title"`
}
type desktop interface {
	windows() []windowTarget
	captureWindow(string) ([]byte, screenContext, string, error)
	capture() ([]byte, screenContext, string, error)
	control(map[string]json.RawMessage, screenContext) error
}
type host struct {
	signalMu    sync.Mutex
	signals     map[string]float64
	privacy     privacySession
	pathMu      sync.Mutex
	videoPath   string
	videoSeen   time.Time
	attachments map[string]*receivedAttachment
	sync.Mutex
	capturing            bool
	paused               bool
	instance, name       string
	desktop              desktop
	frames               map[string]screenContext
	receipts             map[string]object
	order                []string
	focusID, focusWindow string
}

func newHost(d desktop) *host {
	name, _ := os.Hostname()
	return &host{privacy: privacySession{exitKey: readPrivacyExitKey()}, instance: uuid(), name: name, desktop: d, frames: map[string]screenContext{}, receipts: map[string]object{}}
}
func reject(s string) object { return object{"rejected": object{"_0": s}} }
func (h *host) state(frame object) object {
	s := object{"supportsAttachments": true, "hostPlatform": "windows", "supportsWindowsKeys": true, "instance": h.instance, "computer": h.name, "inputEnabled": true, "supportsPeer": true, "trickleV1": true, "supportsPointerPad": true, "supportsManualInput": true, "supportsLiveDrag": true, "supportsRelativePad": true, "relayRelativePad": true, "supportsFluidScroll": true}
	if n, e := strconv.Atoi(releaseBuild); e == nil {
		s["desktopBuild"] = n
	}
	if d, ok := h.desktop.(videoDesktop); ok && d.videoReady() {
		s["mediaPush"] = true
		s["switchesVideoWindow"] = true
		s["supportsVideo"] = true
		s["supportsLivePreview"] = true
		s["displayVideo"] = true
	}
	if _, ok := h.desktop.(clipboardDesktop); ok {
		s["supportsClipboard"] = true
	}
	if frame != nil {
		s["frame"] = frame
	}
	return object{"state": object{"_0": s}}
}
func (h *host) setAllowed(allowed bool) {
	h.Lock()
	defer h.Unlock()
	h.clearAttachments()
	h.endPrivacy(true)
	if allowed {
		h.privacy.allowed = sharingPreference("privacy-allowed")
	}
	h.paused = !allowed
	h.instance = uuid()
	h.frames = map[string]screenContext{}
	h.receipts = map[string]object{}
	h.order = nil
	h.focusID, h.focusWindow = "", ""
}
func (h *host) handle(req map[string]json.RawMessage) object {
	h.Lock()
	defer h.Unlock()
	return h.process(req)
}
func (h *host) process(req map[string]json.RawMessage) object {
	if h.paused {
		return reject("远程连接已暂停。")
	}
	switch {
	case req["privacyScreen"] != nil:
		return h.privacyRequest(req["privacyScreen"])
	case req["attachment"] != nil:
		return h.attachment(req["attachment"], nil)
	case req["status"] != nil:
		return h.state(nil)
	case req["clipboard"] != nil:
		return h.clipboardRequest(req["clipboard"])
	case req["windows"] != nil:
		state := h.privacyState()
		info := state["state"].(object)["_0"].(object)
		info["windows"] = h.desktop.windows()
		return state
	case req["revealWindow"] != nil:
		var p struct {
			ID string `json:"_0"`
		}
		d, ok := h.desktop.(interface{ reveal(string) error })
		if !ok || json.Unmarshal(req["revealWindow"], &p) != nil {
			return reject("窗口标识无效。")
		}
		if err := d.reveal(p.ID); err != nil {
			return reject(err.Error())
		}
		return h.state(nil)
	case req["screen"] != nil || req["window"] != nil:
		var targetID struct {
			ID string `json:"_0"`
		}
		if raw := req["window"]; raw != nil && (json.Unmarshal(raw, &targetID) != nil || targetID.ID == "") {
			return reject("窗口标识无效。")
		}
		if h.capturing {
			return reject("正在刷新画面。")
		}
		epoch := h.instance
		h.capturing = true
		// Capture uses only per-frame buffers. Leave input and revocation responsive
		// during PrintWindow, scaling and JPEG compression.
		jpg, ctx, target, err := func() ([]byte, screenContext, string, error) {
			h.Unlock()
			defer h.Lock()
			if targetID.ID != "" {
				return h.desktop.captureWindow(targetID.ID)
			}
			return h.desktop.capture()
		}()
		h.capturing = false
		if epoch != h.instance || h.paused {
			return reject("共享已结束。")
		}
		if err != nil {
			return reject(err.Error())
		}
		for k, v := range h.frames {
			if time.Since(v.at) > 6*time.Second {
				delete(h.frames, k)
			}
		}
		id := uuid()
		h.frames[id] = ctx
		return h.state(object{"id": id, "jpeg": jpg, "target": target})
	case req["control"] != nil:
		var body struct {
			Value struct {
				ID, Instance, Frame, Focus string
				Gesture                    map[string]json.RawMessage
			} `json:"_0"`
		}
		if err := json.Unmarshal(req["control"], &body); err != nil {
			return reject("输入请求无效。")
		}
		a := body.Value
		if len(a.ID) != 36 || !equalID(a.Instance, h.instance) {
			return reject("共享已变更，请重新配对。")
		}
		if r, ok := h.receipts[a.ID]; ok {
			return r
		}
		var ctx screenContext
		for id, v := range h.frames {
			if equalID(id, a.Frame) {
				ctx = v
				break
			}
		}
		if ctx.at.IsZero() || time.Since(ctx.at) > 6*time.Second {
			return reject("画面已过期，请重新确认位置。")
		}
		if ctx.pinned != "" && a.Gesture["type"] != nil && a.Focus != "" && (h.focusWindow != ctx.pinned || h.focusID == "" || !equalID(h.focusID, a.Focus)) {
			return reject("请先在手机画面上点选输入框。")
		}
		if ctx.pinned != "" && a.Gesture["type"] != nil && a.Focus == "" {
			a.Gesture["autoType"] = a.Gesture["type"]
			delete(a.Gesture, "type")
		}
		var relative struct {
			Kind string `json:"_0"`
		}
		if raw := a.Gesture["padRelative"]; raw != nil {
			_ = json.Unmarshal(raw, &relative)
		}
		primaryClick := a.Gesture["click"] != nil || relative.Kind == "click"
		if primaryClick {
			h.focusID, h.focusWindow = "", ""
		}
		var r object
		if err := h.desktop.control(a.Gesture, ctx); err != nil {
			r = reject(err.Error())
		} else {
			if primaryClick {
				h.focusID, h.focusWindow = a.ID, ctx.pinned
			}
			r = h.state(nil)
		}
		h.receipts[a.ID] = r
		h.order = append(h.order, a.ID)
		if len(h.order) > 512 {
			delete(h.receipts, h.order[0])
			h.order = h.order[1:]
		}
		return r
	default:
		return reject("请更新手机和电脑端后重新配对。")
	}
}
func equalID(a, b string) bool { return bytes.EqualFold([]byte(a), []byte(b)) }

// Match coordinates() rounding before translating into virtual desktop space.
func relativePoint(bounds screenContext, x, y float64) (int, int) {
	return bounds.left + int(x*float64(bounds.width-1)), bounds.top + int(y*float64(bounds.height-1))
}

func coordinates(raw json.RawMessage, ctx screenContext, maxDelta int) (int, int, int, error) {
	var p struct {
		X     *float64 `json:"_0"`
		Y     *float64 `json:"_1"`
		Delta int      `json:"_2"`
	}
	if json.Unmarshal(raw, &p) != nil || p.X == nil || p.Y == nil || *p.X < 0 || *p.X > 1 || *p.Y < 0 || *p.Y > 1 || p.Delta < -maxDelta || p.Delta > maxDelta {
		return 0, 0, 0, fmt.Errorf("位置或滚动距离无效。")
	}
	return int(*p.X * float64(ctx.width-1)), int(*p.Y * float64(ctx.height-1)), p.Delta, nil
}
