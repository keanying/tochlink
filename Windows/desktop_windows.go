package main

import (
	"bytes"
	"context"
	_ "embed"
	"encoding/json"
	"errors"
	"fmt"
	"golang.org/x/sys/windows"
	"image"
	"image/jpeg"
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
	"unicode"
	"unicode/utf16"
	"unsafe"
)

var user = syscall.NewLazyDLL("user32.dll")
var gdi = syscall.NewLazyDLL("gdi32.dll")
var metric = user.NewProc("GetSystemMetrics")
var foreground = user.NewProc("GetForegroundWindow")
var sendInput = user.NewProc("SendInput")

type winDesktop struct {
	dragMu         sync.Mutex
	dragTimer      *time.Timer
	dragGeneration uint64
	field          uintptr
	title          string
	captureSlot    chan struct{}
}

func platformDesktop() desktop {
	if dpi := user.NewProc("SetProcessDpiAwarenessContext"); dpi.Find() == nil {
		dpi.Call(^uintptr(3))
	} else {
		user.NewProc("SetProcessDPIAware").Call()
	}
	return &winDesktop{captureSlot: make(chan struct{}, 1)}
}

func geometry() screenContext {
	w, _, _ := metric.Call(0)
	h, _, _ := metric.Call(1)
	win, _, _ := foreground.Call()
	return screenContext{width: int(w), height: int(h), window: win, at: time.Now()}
}

type rect struct{ left, top, right, bottom int32 }

func titleOf(hwnd uintptr) string {
	buffer := make([]uint16, 512)
	user.NewProc("GetWindowTextW").Call(hwnd, uintptr(unsafe.Pointer(&buffer[0])), uintptr(len(buffer)))
	return syscall.UTF16ToString(buffer)
}
func windowID(hwnd uintptr) string {
	var pid uint32
	user.NewProc("GetWindowThreadProcessId").Call(hwnd, uintptr(unsafe.Pointer(&pid)))
	return fmt.Sprintf("%d/%x", pid, hwnd)
}
func windowGeometry(hwnd uintptr, id string) (screenContext, error) {
	var r rect
	ok, _, _ := user.NewProc("GetWindowRect").Call(hwnd, uintptr(unsafe.Pointer(&r)))
	visible, _, _ := user.NewProc("IsWindowVisible").Call(hwnd)
	minimized, _, _ := user.NewProc("IsIconic").Call(hwnd)
	if ok == 0 || visible == 0 || minimized != 0 || windowID(hwnd) != id || r.right <= r.left || r.bottom <= r.top {
		return screenContext{}, errors.New("目标窗口已关闭或最小化。请恢复窗口或重新选择。")
	}
	return screenContext{width: int(r.right - r.left), height: int(r.bottom - r.top), left: int(r.left), top: int(r.top), window: hwnd, pinned: id, title: titleOf(hwnd), at: time.Now()}, nil
}

func windowPath(hwnd uintptr) string {
	var pid uint32
	user.NewProc("GetWindowThreadProcessId").Call(hwnd, uintptr(unsafe.Pointer(&pid)))
	kernel := syscall.NewLazyDLL("kernel32.dll")
	handle, _, _ := kernel.NewProc("OpenProcess").Call(0x1000, 0, uintptr(pid))
	if handle == 0 {
		return ""
	}
	defer kernel.NewProc("CloseHandle").Call(handle)
	var buf [1024]uint16
	size := uint32(len(buf))
	ok, _, _ := kernel.NewProc("QueryFullProcessImageNameW").Call(handle, 0, uintptr(unsafe.Pointer(&buf[0])), uintptr(unsafe.Pointer(&size)))
	if ok == 0 {
		return ""
	}
	return syscall.UTF16ToString(buf[:size])
}

type catalog struct {
	entries []windowTarget
	icons   map[string][]byte
}

func describeWindow(hwnd uintptr) catalogWindow {
	visible, _, _ := user.NewProc("IsWindowVisible").Call(hwnd)
	if visible == 0 {
		return catalogWindow{}
	}
	minimized, _, _ := user.NewProc("IsIconic").Call(hwnd)
	var r rect
	ok, _, _ := user.NewProc("GetWindowRect").Call(hwnd, uintptr(unsafe.Pointer(&r)))
	w := catalogWindow{visible: true, minimized: minimized != 0, bounds: ok != 0 && r.right > r.left && r.bottom > r.top, title: titleOf(hwnd)}
	if strings.TrimSpace(w.title) == "" {
		var class [256]uint16
		user.NewProc("GetClassNameW").Call(hwnd, uintptr(unsafe.Pointer(&class[0])), uintptr(len(class)))
		w.class = syscall.UTF16ToString(class[:])
		w.large = r.right-r.left >= 240 && r.bottom-r.top >= 120
		owner, _, _ := user.NewProc("GetWindow").Call(hwnd, 4) // GW_OWNER
		w.owned = owner != 0
		style, _, _ := user.NewProc("GetWindowLongW").Call(hwnd, 0xfffffff0)
		extended, _, _ := user.NewProc("GetWindowLongW").Call(hwnd, 0xffffffec)
		w.style, w.extended = uint32(style), uint32(extended)
	}
	return w
}

var enumerate = syscall.NewCallback(func(hwnd, param uintptr) uintptr {
	list := (*catalog)(unsafe.Pointer(param))
	w := describeWindow(hwnd)
	if !w.selectable() {
		return 1
	}
	id := windowID(hwnd)
	path := windowPath(hwnd)
	name := "Windows"
	if path != "" {
		base := filepath.Base(path)
		name = strings.TrimSuffix(base, filepath.Ext(base))
		if _, ok := list.icons[path]; !ok {
			list.icons[path] = executableIcon(path)
		}
	}
	title := strings.TrimSpace(w.title)
	watch := ""
	if title == "" {
		if path == "" {
			return 1
		}
		title = name
	} else {
		title = w.title
		watch = watchKey(id, name, title)
	}
	outside := false
	list.entries = append(list.entries, windowTarget{Minimized: w.minimized, WatchHandle: watch, OutsideCurrentSpace: &outside, ID: id, Title: title, App: name, Icon: list.icons[path]})
	return 1
})

func (*winDesktop) windows() []windowTarget {
	list := catalog{entries: []windowTarget{}, icons: make(map[string][]byte)}
	user.NewProc("EnumWindows").Call(enumerate, uintptr(unsafe.Pointer(&list)))
	var screens []windowTarget
	for _, m := range monitors() {
		if !m.primary {
			screens = append(screens, m.target())
		}
	}
	return append(screens, list.entries...)
}
func activatePinned(sc screenContext, retry bool) bool {
	return confirmForeground(sc.window, func() uintptr { h, _, _ := foreground.Call(); return h }, func() bool {
		fresh, err := windowGeometry(sc.window, sc.pinned)
		enabled, _, _ := user.NewProc("IsWindowEnabled").Call(sc.window)
		return err == nil && enabled != 0 && fresh.title == sc.title && fresh.width == sc.width && fresh.height == sc.height
	}, func() { user.NewProc("SetForegroundWindow").Call(sc.window) }, func() { time.Sleep(25 * time.Millisecond) }, retry)
}
func (d *winDesktop) reveal(id string) error {
	_, raw, ok := strings.Cut(id, "/")
	v, err := strconv.ParseUint(raw, 16, 64)
	if !ok || err != nil {
		return errors.New("窗口标识无效。")
	}
	hwnd := uintptr(v)
	w := describeWindow(hwnd)
	if !w.selectable() || windowID(hwnd) != id {
		return errors.New("目标窗口不可用，请刷新窗口列表。")
	}
	if w.minimized {
		// SW_RESTORE only on an explicit selection. Never restore on a poll.
		sent, _, _ := user.NewProc("ShowWindowAsync").Call(hwnd, 9)
		if sent == 0 {
			return errors.New("无法恢复窗口，请在电脑上还原后重试。")
		}
		deadline := time.Now().Add(900 * time.Millisecond)
		for time.Now().Before(deadline) {
			if windowID(hwnd) != id {
				return errors.New("目标窗口已关闭，请刷新窗口列表。")
			}
			if _, err := windowGeometry(hwnd, id); err == nil {
				break
			}
			time.Sleep(20 * time.Millisecond)
		}
	}
	sc, err := windowGeometry(hwnd, id)
	if err != nil {
		return err
	}
	if top, _, _ := foreground.Call(); top != hwnd {
		activatePinned(sc, true)
	}
	// Windows can deny foreground activation. The isolated window can still be
	// previewed; clicks and typing independently verify their destination.
	return nil
}
func (d *winDesktop) captureWindow(id string) ([]byte, screenContext, string, error) {
	wakeDisplayForView()
	if isDisplay(id) {
		return captureDisplay(id)
	}
	_, raw, ok := strings.Cut(id, "/")
	handle, err := strconv.ParseUint(raw, 16, 64)
	if !ok || err != nil {
		return nil, screenContext{}, "", errors.New("无效窗口")
	}
	ctx, err := windowGeometry(uintptr(handle), id)
	if err != nil {
		return nil, ctx, "", err
	}
	return d.captureBounded(ctx, 0, 0, true)
}

func (d *winDesktop) captureBounded(ctx screenContext, rawW, rawH int, cursor bool) ([]byte, screenContext, string, error) {
	// An unresponsive third-party window may block PrintWindow. Bound workers and
	// release the host request loop even if that application never responds.
	select {
	case d.captureSlot <- struct{}{}:
	default:
		return nil, ctx, "", errors.New("窗口暂未响应，可选择整屏视图。")
	}
	type result struct {
		data  []byte
		frame screenContext
		title string
		err   error
	}
	ch := make(chan result, 1)
	go func() {
		data, frame, title, err := capturePixelsSized(ctx, rawW, rawH, cursor)
		<-d.captureSlot
		ch <- result{data, frame, title, err}
	}()
	select {
	case v := <-ch:
		return v.data, v.frame, v.title, v.err
	case <-time.After(1800 * time.Millisecond):
		return nil, ctx, "", errors.New("窗口绘制超时，可选择整屏视图。")
	}
}
func (d *winDesktop) capture() ([]byte, screenContext, string, error) {
	wakeDisplayForView()
	return captureDisplay(mainDisplay)
}

type bitmapHeader struct {
	Size                   uint32
	Width, Height          int32
	Planes, BitCount       uint16
	Compression, SizeImage uint32
	XPels, YPels           int32
	Used, Important        uint32
}

// Only deliver pixels from the ordinary interactive desktop. A failed GDI
// allocation on that desktop is a frame failure, not evidence of a UAC prompt.
func captureDesktopAccess() error {
	desk, _, e := user.NewProc("OpenInputDesktop").Call(0, 0, 1) // DESKTOP_READOBJECTS
	if desk == 0 {
		if e == syscall.Errno(5) {
			return errors.New("无法读取 Windows 桌面，请解锁电脑并退出安全桌面。")
		}
		return errors.New("无法确认当前 Windows 桌面，已暂停捕获。")
	}
	defer user.NewProc("CloseDesktop").Call(desk)
	var name [256]uint16
	var size uint32
	ok, _, _ := user.NewProc("GetUserObjectInformationW").Call(desk, 2, uintptr(unsafe.Pointer(&name[0])), uintptr(len(name)*2), uintptr(unsafe.Pointer(&size)))
	if ok == 0 {
		return errors.New("无法确认当前 Windows 桌面，已暂停捕获。")
	}
	if !strings.EqualFold(syscall.UTF16ToString(name[:]), "Default") {
		return errors.New("当前不是默认交互桌面，已暂停捕获。")
	}
	return nil
}

func capturePixels(ctx screenContext) ([]byte, screenContext, string, error) {
	return capturePixelsSized(ctx, 0, 0, true)
}

func capturePixelsSized(ctx screenContext, rawW, rawH int, cursor bool) ([]byte, screenContext, string, error) {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	if err := captureDesktopAccess(); err != nil {
		return nil, ctx, "", err
	}
	fail := errors.New("正在刷新画面。")
	if ctx.width <= 0 || ctx.height <= 0 {
		return nil, ctx, "", fail
	}
	scale := math.Min(1, 1800/math.Max(float64(ctx.width), float64(ctx.height)))
	w, h := int(float64(ctx.width)*scale), int(float64(ctx.height)*scale)
	if rawW > 0 {
		if ctx.pinned == "" || rawH <= 0 || rawW > 4096 || rawH > 4096 || !windowAllowsProbe(ctx.window) || windowID(ctx.window) != ctx.pinned {
			return nil, ctx, "", fail
		}
		w, h = rawW, rawH
	}
	if w < 1 || h < 1 {
		return nil, ctx, "", fail
	}
	dc, _, _ := user.NewProc("GetDC").Call(0)
	if dc == 0 {
		return nil, ctx, "", fail
	}
	defer user.NewProc("ReleaseDC").Call(0, dc)
	source := dc
	if ctx.pinned != "" {
		if int64(ctx.width)*int64(ctx.height) > 32_000_000 {
			return nil, ctx, "", errors.New("窗口尺寸过大。")
		}
		buffer, _, _ := gdi.NewProc("CreateCompatibleDC").Call(dc)
		if buffer == 0 {
			return nil, ctx, "", fail
		}
		defer gdi.NewProc("DeleteDC").Call(buffer)
		full, _, _ := gdi.NewProc("CreateCompatibleBitmap").Call(dc, uintptr(ctx.width), uintptr(ctx.height))
		if full == 0 {
			return nil, ctx, "", fail
		}
		defer gdi.NewProc("DeleteObject").Call(full)
		prev, _, _ := gdi.NewProc("SelectObject").Call(buffer, full)
		if prev == 0 || prev == ^uintptr(0) {
			return nil, ctx, "", fail
		}
		defer gdi.NewProc("SelectObject").Call(buffer, prev)
		ok, _, _ := user.NewProc("PrintWindow").Call(ctx.window, buffer, 2)
		if ok == 0 {
			return nil, ctx, "", errors.New("此窗口无法单独捕获，请选择整屏视图。")
		}
		source = buffer
	}
	mem, _, _ := gdi.NewProc("CreateCompatibleDC").Call(dc)
	if mem == 0 {
		return nil, ctx, "", fail
	}
	defer gdi.NewProc("DeleteDC").Call(mem)
	// Draw directly into a top-down 32-bit DIB. The JPEG encoder owns a copy
	// before the bitmap is released. No second driver readback is required.
	header := bitmapHeader{Size: 40, Width: int32(w), Height: -int32(h), Planes: 1, BitCount: 32}
	var pixels unsafe.Pointer
	bmp, _, _ := gdi.NewProc("CreateDIBSection").Call(dc, uintptr(unsafe.Pointer(&header)), 0, uintptr(unsafe.Pointer(&pixels)), 0, 0)
	if bmp == 0 {
		return nil, ctx, "", fail
	}
	defer gdi.NewProc("DeleteObject").Call(bmp)
	if pixels == nil {
		return nil, ctx, "", fail
	}
	old, _, _ := gdi.NewProc("SelectObject").Call(mem, bmp)
	if old == 0 || old == ^uintptr(0) {
		return nil, ctx, "", fail
	}
	defer gdi.NewProc("SelectObject").Call(mem, old)
	gdi.NewProc("SetStretchBltMode").Call(mem, 4)
	var sx, sy uintptr
	rop := uintptr(0x00cc0020) // SRCCOPY; the isolated window source is a memory DC
	if ctx.pinned == "" {
		sx, sy = uintptr(ctx.left), uintptr(ctx.top)
		rop |= 0x40000000
	}
	ok, _, _ := gdi.NewProc("StretchBlt").Call(mem, 0, 0, uintptr(w), uintptr(h), source, sx, sy, uintptr(ctx.width), uintptr(ctx.height), rop)
	if ok == 0 {
		return nil, ctx, "", fail
	}
	if cursor {
		drawCapturedCursor(mem, ctx, w, h)
	}
	if flushed, _, _ := gdi.NewProc("GdiFlush").Call(); flushed == 0 {
		return nil, ctx, "", fail
	}
	if rawW > 0 {
		fresh, err := windowGeometry(ctx.window, ctx.pinned)
		if err != nil || fresh.width != ctx.width || fresh.height != ctx.height || !windowAllowsProbe(ctx.window) || captureDesktopAccess() != nil {
			return nil, ctx, "", fail
		}
		return bytes.Clone(unsafe.Slice((*byte)(pixels), 4*w*h)), ctx, ctx.title, nil
	}
	img := image.NewRGBA(image.Rect(0, 0, w, h))
	copy(img.Pix, unsafe.Slice((*byte)(pixels), len(img.Pix)))
	for i := 0; i < len(img.Pix); i += 4 {
		img.Pix[i], img.Pix[i+2] = img.Pix[i+2], img.Pix[i]
		img.Pix[i+3] = 255
	}
	var out bytes.Buffer
	if err := jpeg.Encode(&out, img, &jpeg.Options{Quality: 65}); err != nil {
		return nil, ctx, "", err
	}
	if out.Len() > 1400000 {
		return nil, ctx, "", errors.New("画面过大，请降低分辨率。")
	}
	if ctx.displayID != "" {
		fresh, err := displayGeometry(ctx.displayID)
		if err != nil || fresh.monitor != ctx.monitor {
			return nil, ctx, "", errors.New("显示器已变化，请刷新画面。")
		}
	} else if ctx.pinned != "" {
		fresh, err := windowGeometry(ctx.window, ctx.pinned)
		if err != nil || fresh.width != ctx.width || fresh.height != ctx.height {
			return nil, ctx, "", errors.New("窗口发生变化，请等待下一帧。")
		}
	}
	if err := captureDesktopAccess(); err != nil {
		return nil, ctx, "", err
	}
	return out.Bytes(), ctx, titleOf(ctx.window), nil
}

// Draw only the visible system cursor. Window mode must not show a cursor
// belonging to an overlapping application.
func drawCapturedCursor(dc uintptr, ctx screenContext, w, h int) {
	var c struct {
		Size, Flags uint32
		Handle      uintptr
		X, Y        int32
	}
	c.Size = uint32(unsafe.Sizeof(c))
	ok, _, _ := user.NewProc("GetCursorInfo").Call(uintptr(unsafe.Pointer(&c)))
	if ok == 0 || c.Flags != 1 || c.Handle == 0 {
		return
	}
	x, y := int(c.X)-ctx.left, int(c.Y)-ctx.top
	if x < 0 || y < 0 || x >= ctx.width || y >= ctx.height {
		return
	}
	if ctx.pinned != "" {
		hit, _, _ := user.NewProc("WindowFromPoint").Call(uintptr(uint32(c.X)) | uintptr(uint32(c.Y))<<32)
		root, _, _ := user.NewProc("GetAncestor").Call(hit, 2)
		if root != ctx.window {
			return
		}
	}
	var i struct {
		Icon, HotX, HotY uint32
		Mask, Color      uintptr
	}
	ok, _, _ = user.NewProc("GetIconInfo").Call(c.Handle, uintptr(unsafe.Pointer(&i)))
	if ok == 0 {
		return
	}
	if i.Mask != 0 {
		defer gdi.NewProc("DeleteObject").Call(i.Mask)
	}
	if i.Color != 0 {
		defer gdi.NewProc("DeleteObject").Call(i.Color)
	}
	bitmap := i.Color
	if bitmap == 0 {
		bitmap = i.Mask
	}
	var b struct {
		Type, Width, Height, Stride int32
		Planes, Bits                uint16
		Pixels                      uintptr
	}
	ok, _, _ = gdi.NewProc("GetObjectW").Call(bitmap, unsafe.Sizeof(b), uintptr(unsafe.Pointer(&b)))
	if ok == 0 {
		return
	}
	if i.Color == 0 {
		b.Height /= 2
	}
	if b.Width <= 0 || b.Height <= 0 {
		return
	}
	user.NewProc("DrawIconEx").Call(dc, uintptr((x-int(i.HotX))*w/ctx.width), uintptr((y-int(i.HotY))*h/ctx.height), c.Handle, uintptr(max(1, int(b.Width)*w/ctx.width)), uintptr(max(1, int(b.Height)*h/ctx.height)), 0, 0, 3)
}

// Native INPUT is 40 bytes on both supported Windows architectures (amd64, arm64).
type inputRecord struct {
	Kind uint32
	Pad  uint32
	Body [32]byte
}

func keyRecord(code uint16, unicode bool, up bool) inputRecord {
	r := inputRecord{Kind: 1}
	if unicode {
		*(*uint16)(unsafe.Pointer(&r.Body[2])) = code
		r.Body[4] = 4
	} else {
		*(*uint16)(unsafe.Pointer(&r.Body[0])) = code
		switch code {
		case 35, 36, 46, 91:
			r.Body[4] |= 1
		} // KEYEVENTF_EXTENDEDKEY
	}
	if up {
		r.Body[4] |= 2
	}
	return r
}
func mouseRecord(flags, data uint32) inputRecord {
	r := inputRecord{}
	*(*uint32)(unsafe.Pointer(&r.Body[8])) = data
	*(*uint32)(unsafe.Pointer(&r.Body[12])) = flags
	return r
}
func send(records []inputRecord) error {
	if len(records) == 0 {
		return nil
	}
	n, _, _ := sendInput.Call(uintptr(len(records)), uintptr(unsafe.Pointer(&records[0])), unsafe.Sizeof(records[0]))
	if int(n) != len(records) {
		return errors.New("系统未接受全部输入，请检查窗口权限及当前文字。")
	}
	return nil
}

//go:embed focus.ps1
var focusScript string

//go:embed antigravity_focus.ps1
var antigravityFocusScript string

func runAutomation(hwnd uintptr, script string, env ...string) error {
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	command := exec.CommandContext(ctx, filepath.Join(os.Getenv("SystemRoot"), "System32", "WindowsPowerShell", "v1.0", "powershell.exe"), "-NoProfile", "-NonInteractive", "-Command", script)
	command.SysProcAttr = &syscall.SysProcAttr{HideWindow: true}
	command.Env = append(append(os.Environ(), fmt.Sprintf("PULSELINK_WINDOW=%d", hwnd)), env...)
	return command.Run()
}

func focusEditable(hwnd uintptr, mode voiceFocus) error {
	if mode == focusAgent {
		if err := runAutomation(hwnd, antigravityFocusScript); err != nil {
			var failed *exec.ExitError
			if errors.As(err, &failed) && failed.ExitCode() == 4 {
				return errors.New("当前焦点在其他输入框，请点选 Antigravity 对话框后重试。")
			}
			return errors.New("未能确认 Antigravity 当前对话的消息框，请打开对话并点选消息框。")
		}
		return nil
	}
	if err := runAutomation(hwnd, focusScript); err != nil {
		return errors.New("Windows 没有识别到唯一的可编辑位置，请点选一次目标输入框。")
	}
	return nil
}
func focusedChild(hwnd uintptr) uintptr {
	thread, _, _ := user.NewProc("GetWindowThreadProcessId").Call(hwnd, 0)
	var info struct {
		Size, Flags                               uint32
		Active, Focus, Capture, Menu, Move, Caret uintptr
		Bounds                                    rect
	}
	info.Size = uint32(unsafe.Sizeof(info))
	ok, _, _ := user.NewProc("GetGUIThreadInfo").Call(thread, uintptr(unsafe.Pointer(&info)))
	if ok == 0 || info.Active != hwnd {
		return 0
	}
	return info.Focus
}
func (d *winDesktop) releasePeerInput() {
	d.dragMu.Lock()
	defer d.dragMu.Unlock()
	d.releaseDragLocked()
}

func (d *winDesktop) releaseDragLocked() {
	if d.dragTimer != nil {
		d.dragTimer.Stop()
		d.dragTimer = nil
		d.dragGeneration++
		send([]inputRecord{mouseRecord(4, 0)})
	}
}

func (d *winDesktop) renewDragLocked() {
	if d.dragTimer != nil {
		d.dragTimer.Stop()
	}
	d.dragGeneration++
	generation := d.dragGeneration
	d.dragTimer = time.AfterFunc(3*time.Second, func() {
		d.dragMu.Lock()
		defer d.dragMu.Unlock()
		if generation == d.dragGeneration {
			d.releaseDragLocked()
		}
	})
}

func (d *winDesktop) control(gesture map[string]json.RawMessage, ctx screenContext) error {
	if ctx.displayID != "" {
		fresh, err := displayGeometry(ctx.displayID)
		if err != nil || fresh.monitor != ctx.monitor {
			d.dragMu.Lock()
			d.releaseDragLocked()
			d.dragMu.Unlock()
			return errors.New("显示器已变化，请刷新画面。")
		}
	}
	if raw, ok := gesture["padRelative"]; ok && len(gesture) == 1 {
		var v struct {
			Kind string   `json:"_0"`
			X    *float64 `json:"_1"`
			Y    *float64 `json:"_2"`
		}
		if json.Unmarshal(raw, &v) != nil || v.X == nil || v.Y == nil || math.Abs(*v.X) > 2048 || math.Abs(*v.Y) > 2048 {
			return errors.New("无效触摸板输入。")
		}
		if v.Kind == "dragUp" || v.Kind == "dragDown" || v.Kind == "dragMove" {
			d.dragMu.Lock()
			defer d.dragMu.Unlock()
			if v.Kind == "dragUp" {
				d.releaseDragLocked()
				return nil
			}
		}
		bounds := ctx
		if ctx.pinned != "" {
			fresh, err := windowGeometry(ctx.window, ctx.pinned)
			if err != nil || fresh.width != ctx.width || fresh.height != ctx.height || fresh.title != ctx.title {
				return errors.New("窗口已变化，请刷新画面。")
			}
			bounds = fresh
		}
		var point struct{ X, Y int32 }
		if ok, _, _ := user.NewProc("GetCursorPos").Call(uintptr(unsafe.Pointer(&point))); ok == 0 {
			return errors.New("无法读取鼠标位置。")
		}
		x := float64(int(point.X)-bounds.left) / float64(max(1, bounds.width-1))
		y := float64(int(point.Y)-bounds.top) / float64(max(1, bounds.height-1))
		endX, endY := max(0., min(1., x+*v.X)), max(0., min(1., y+*v.Y))
		if v.Kind != "move" && (x < 0 || x > 1 || y < 0 || y > 1) {
			return errors.New("请先将指针移入目标窗口。")
		}
		if v.Kind == "dragDown" {
			if ctx.pinned != "" {
				hit, _, _ := user.NewProc("WindowFromPoint").Call(uintptr(uint64(uint32(point.X)) | uint64(uint32(point.Y))<<32))
				root, _, _ := user.NewProc("GetAncestor").Call(hit, 2)
				if root != ctx.window {
					return errors.New("目标位置被遮挡。")
				}
			}
			d.releaseDragLocked()
			if err := send([]inputRecord{mouseRecord(2, 0)}); err != nil {
				return err
			}
			d.renewDragLocked()
			return nil
		}
		if v.Kind == "dragMove" {
			if d.dragTimer == nil {
				return nil
			}
			if *v.X != 0 || *v.Y != 0 {
				xx := bounds.left + int(math.Round(endX*float64(bounds.width-1)))
				yy := bounds.top + int(math.Round(endY*float64(bounds.height-1)))
				if ok, _, _ := user.NewProc("SetCursorPos").Call(uintptr(xx), uintptr(yy)); ok == 0 {
					d.releaseDragLocked()
					return errors.New("无法拖动指针。")
				}
			}
			d.renewDragLocked()
			return nil
		}
		// A relative move already has live, validated bounds. Do not serialize
		// it back to JSON or repeat the window/monitor lookup for every sample.
		if v.Kind == "move" {
			px, py := relativePoint(bounds, endX, endY)
			if ok, _, _ := user.NewProc("SetCursorPos").Call(uintptr(px), uintptr(py)); ok == 0 {
				return errors.New("无法移动指针。")
			}
			return nil
		}
		args := map[string]any{"_0": x, "_1": y}
		name := v.Kind
		switch name {
		case "secondary":
			name = "secondaryClick"
		case "wheel":
			name = "padWheel"
			args["_2"], args["_3"] = int(*v.X), int(*v.Y)
		case "double":
			name = "padDouble"
		case "drag":
			name = "padDrag"
			args["_2"], args["_3"] = endX, endY
		case "click":
		default:
			return errors.New("无效手势。")
		}
		data, err := json.Marshal(args)
		if err != nil {
			return err
		}
		return d.control(map[string]json.RawMessage{name: data}, ctx)
	}
	if raw, ok := gesture["pointerMove"]; ok && len(gesture) == 1 && ctx.pinned != "" {
		fresh, err := windowGeometry(ctx.window, ctx.pinned)
		if err != nil || fresh.width != ctx.width || fresh.height != ctx.height || fresh.title != ctx.title {
			return nil
		}
		x, y, _, err := coordinates(raw, fresh, 0)
		if err != nil {
			return err
		}
		if ok, _, _ := user.NewProc("SetCursorPos").Call(uintptr(x+fresh.left), uintptr(y+fresh.top)); ok == 0 {
			return errors.New("无法移动指针。")
		}
		return nil
	}
	current := ctx
	if ctx.pinned != "" {
		if enabled, _, _ := user.NewProc("IsWindowEnabled").Call(ctx.window); enabled == 0 && windowID(ctx.window) == ctx.pinned {
			return errors.New("请在主屏幕查看并操作弹窗。")
		}
		if top, _, _ := foreground.Call(); top != ctx.window {
			if !activatePinned(ctx, gesture["type"] != nil || gesture["autoType"] != nil) {
				return errors.New("Windows 未允许置前此窗口，请从整屏视图点选它。")
			}
		}
		fresh, err := windowGeometry(ctx.window, ctx.pinned)
		if err != nil {
			return err
		}
		if top, _, _ := foreground.Call(); top != ctx.window {
			return errors.New("Windows 未允许置前此窗口，请从整屏视图点选它。")
		}
		current = fresh
		ctx.left, ctx.top = fresh.left, fresh.top
	} else if ctx.displayID != "" {
		current.window, _, _ = foreground.Call()
	} else {
		current = geometry()
	}
	if current.width != ctx.width || current.height != ctx.height || (ctx.pinned != "" && current.title != ctx.title) {
		return errors.New("显示器已变化，请重新点按。")
	}
	if len(gesture) != 1 {
		return errors.New("无效手势。")
	}
	for name, raw := range gesture {
		switch name {
		case "padDouble", "secondaryClick", "padWheel", "pointerMove", "click", "scroll", "scrollPixels":
			maxDelta := 10
			if name == "padWheel" {
				maxDelta = 2048
			}
			if name == "scrollPixels" {
				maxDelta = 12000
			}
			x, y, delta, err := coordinates(raw, ctx, maxDelta)
			if err != nil {
				return err
			}
			x, y = x+ctx.left, y+ctx.top
			if ctx.pinned != "" && name != "scroll" && name != "scrollPixels" {
				packed := uintptr(uint64(uint32(x)) | uint64(uint32(y))<<32)
				hit, _, _ := user.NewProc("WindowFromPoint").Call(packed)
				root, _, _ := user.NewProc("GetAncestor").Call(hit, 2)
				if root != ctx.window {
					if name == "pointerMove" {
						return nil
					}
					return errors.New("目标位置被遮挡，请重新确认窗口。")
				}
			}
			if name == "scroll" || name == "scrollPixels" {
				// WM_MOUSEWHEEL carries its own screen location. Do not move the
				// desktop pointer when the viewer swipes a different region.
				packed := uintptr(uint64(uint32(x)) | uint64(uint32(y))<<32)
				hit, _, _ := user.NewProc("WindowFromPoint").Call(packed)
				if hit == 0 {
					return errors.New("未找到可滚动的窗口。")
				}
				if ctx.pinned != "" {
					root, _, _ := user.NewProc("GetAncestor").Call(hit, 2)
					if root != ctx.window {
						return errors.New("目标位置被遮挡，请重新确认窗口。")
					}
				}
				units := delta * 120
				if name == "scrollPixels" {
					units = delta * ctx.height / 4000
				}
				pos := uintptr(uint16(x)) | uintptr(uint16(y))<<16
				for units != 0 {
					step := min(32767, max(-32767, units))
					ok, _, _ := user.NewProc("PostMessageW").Call(hit, 0x020A, uintptr(uint16(step))<<16, pos)
					if ok == 0 {
						return errors.New("此窗口未接受滚动操作。")
					}
					units -= step
				}
				return nil
			}
			ok, _, _ := user.NewProc("SetCursorPos").Call(uintptr(x), uintptr(y))
			if ok == 0 {
				return errors.New("无法移动指针。")
			}
			if name == "pointerMove" {
				return nil
			}
			if name == "padDouble" {
				return send([]inputRecord{mouseRecord(2, 0), mouseRecord(4, 0), mouseRecord(2, 0), mouseRecord(4, 0)})
			}
			if name == "secondaryClick" {
				return send([]inputRecord{mouseRecord(8, 0), mouseRecord(16, 0)})
			}
			if name == "padWheel" {
				var extra struct {
					Y int `json:"_3"`
				}
				if json.Unmarshal(raw, &extra) != nil || extra.Y < -2048 || extra.Y > 2048 {
					return errors.New("滚动参数无效。")
				}
				var events []inputRecord
				if extra.Y != 0 {
					events = append(events, mouseRecord(0x800, uint32(int32(extra.Y*3))))
				}
				if delta != 0 {
					events = append(events, mouseRecord(0x1000, uint32(int32(-delta*3))))
				}
				if len(events) == 0 {
					return nil
				}
				return send(events)
			}
			if name == "click" {
				err := send([]inputRecord{mouseRecord(2, 0), mouseRecord(4, 0)})
				if err == nil && ctx.pinned != "" {
					time.Sleep(80 * time.Millisecond)
					d.field, d.title = focusedChild(ctx.window), titleOf(ctx.window)
				}
				return err
			}
			return errors.New("无效手势。")
		case "padDrag":
			var args map[string]float64
			if json.Unmarshal(raw, &args) != nil || len(args) != 4 {
				return errors.New("拖动位置无效。")
			}
			for _, key := range []string{"_0", "_1", "_2", "_3"} {
				if n, ok := args[key]; !ok || n < 0 || n > 1 {
					return errors.New("拖动位置无效。")
				}
			}
			move := func(x, y float64) error {
				xx, yy := ctx.left+int(math.Round(x*float64(ctx.width-1))), ctx.top+int(math.Round(y*float64(ctx.height-1)))
				if ctx.pinned != "" {
					hit, _, _ := user.NewProc("WindowFromPoint").Call(uintptr(uint64(uint32(xx)) | uint64(uint32(yy))<<32))
					root, _, _ := user.NewProc("GetAncestor").Call(hit, 2)
					if root != ctx.window {
						return errors.New("目标位置被遮挡。")
					}
				}
				if ok, _, _ := user.NewProc("SetCursorPos").Call(uintptr(xx), uintptr(yy)); ok == 0 {
					return errors.New("无法移动指针。")
				}
				return nil
			}
			if err := move(args["_0"], args["_1"]); err != nil {
				return err
			}
			if err := send([]inputRecord{mouseRecord(2, 0)}); err != nil {
				return err
			}
			defer send([]inputRecord{mouseRecord(4, 0)})
			for i := 1; i <= 8; i++ {
				t := float64(i) / 8
				time.Sleep(8 * time.Millisecond)
				if err := move(args["_0"]+(args["_2"]-args["_0"])*t, args["_1"]+(args["_3"]-args["_1"])*t); err != nil {
					return err
				}
			}
			return nil
		case "manualKey", "manualText":
			if geometry().window != ctx.window {
				return errors.New("前台窗口已切换。")
			}
			var p struct {
				Value string `json:"_0"`
			}
			if json.Unmarshal(raw, &p) != nil || len(p.Value) == 0 || len(p.Value) > 4096 {
				return errors.New("无效输入。")
			}
			if name == "manualKey" {
				if p.Value == "inputSource" {
					return send([]inputRecord{keyRecord(91, false, false), keyRecord(32, false, false), keyRecord(32, false, true), keyRecord(91, false, true)})
				}
				parts := strings.Split(p.Value, "|")
				code := map[string]uint16{"a": 65, "b": 66, "c": 67, "d": 68, "e": 69, "f": 70, "g": 71, "h": 72, "i": 73, "j": 74, "k": 75, "l": 76, "m": 77, "n": 78, "o": 79, "p": 80, "q": 81, "r": 82, "s": 83, "t": 84, "u": 85, "v": 86, "w": 87, "x": 88, "y": 89, "z": 90, "1": 49, "2": 50, "3": 51, "4": 52, "5": 53, "6": 54, "7": 55, "8": 56, "9": 57, "0": 48, "-": 189, "=": 187, "[": 219, "]": 221, "\\": 220, ";": 186, "'": 222, ",": 188, ".": 190, "/": 191, "`": 192, "F1": 112, "F2": 113, "F3": 114, "F4": 115, "F5": 116, "F6": 117, "F7": 118, "F8": 119, "F9": 120, "F10": 121, "F11": 122, "F12": 123, "←": 37, "→": 39, "↑": 38, "↓": 40, "⌫": 8, "↩": 13, "Home": 36, "End": 35, "Del": 46, "PgUp": 33, "PgDn": 34, "Ins": 45, "Esc": 27, "Tab": 9, "space": 32}[parts[len(parts)-1]]
				if code == 0 {
					return errors.New("无效按键。")
				}
				var mods []uint16
				var records []inputRecord
				for _, part := range parts[:len(parts)-1] {
					v := map[string]uint16{"Win": 91, "⌘": 17, "⌃": 17, "⌥": 18, "⇧": 16}[part]
					if v == 0 {
						return errors.New("无效按键。")
					}
					mods = append(mods, v)
					records = append(records, keyRecord(v, false, false))
				}
				records = append(records, keyRecord(code, false, false), keyRecord(code, false, true))
				for i := len(mods) - 1; i >= 0; i-- {
					records = append(records, keyRecord(mods[i], false, true))
				}
				return send(records)
			}
			var records []inputRecord
			for _, c := range p.Value {
				if unicode.IsControl(c) {
					return errors.New("无效输入。")
				}
			}
			for _, u := range utf16.Encode([]rune(p.Value)) {
				records = append(records, keyRecord(u, true, false), keyRecord(u, true, true))
			}
			return send(records)
		case "type", "autoType":
			var p struct {
				Text  string `json:"_0"`
				Enter bool   `json:"_1"`
			}
			if json.Unmarshal(raw, &p) != nil || len(p.Text) == 0 || len(p.Text) > 12000 {
				return errors.New("文字长度无效。")
			}
			if ctx.window == 0 || current.window != ctx.window {
				return errors.New("前台窗口已变化，请确认后再发送。")
			}
			var app string
			if ctx.pinned != "" {
				base := filepath.Base(windowPath(ctx.window))
				app = strings.TrimSuffix(base, filepath.Ext(base))
			}
			mode, err := planVoiceFocus(ctx, app, name == "autoType", d.title)
			if err != nil {
				return err
			}
			if mode != keepFocus {
				if err := focusEditable(ctx.window, mode); err != nil {
					return err
				}
				field := focusedChild(ctx.window)
				if field == 0 || geometry().window != ctx.window || (ctx.pinned != "" && (windowID(ctx.window) != ctx.pinned || titleOf(ctx.window) != ctx.title)) {
					return errors.New("窗口焦点已变化，请再次确认。")
				}
				var class [128]uint16
				user.NewProc("GetClassNameW").Call(field, uintptr(unsafe.Pointer(&class[0])), 128)
				name := strings.ToLower(syscall.UTF16ToString(class[:]))
				style, _, _ := user.NewProc("GetWindowLongW").Call(field, uintptr(uint32(0xfffffff0)))
				if (name == "edit" || strings.HasPrefix(name, "richedit")) && style&(0x20|0x800) != 0 {
					return errors.New("此输入框只读或用于密码。")
				}
				d.field, d.title = field, ctx.title
			}
			units := utf16.Encode([]rune(p.Text))
			records := make([]inputRecord, 0, len(units)*2+2)
			for _, u := range units {
				records = append(records, keyRecord(u, true, false), keyRecord(u, true, true))
			}
			if p.Enter {
				records = append(records, keyRecord(13, false, false), keyRecord(13, false, true))
			}
			if ctx.pinned != "" && (d.field == 0 || focusedChild(ctx.window) != d.field || windowID(ctx.window) != ctx.pinned || titleOf(ctx.window) != d.title || d.title != ctx.title) {
				return errors.New("窗口内容或输入焦点已变化，请从手机重新点选输入框。")
			}
			if top, _, _ := foreground.Call(); top != ctx.window {
				return errors.New("前台窗口已变化，请确认后再发送。")
			}
			return send(records)
		}
	}
	return errors.New("不支持的输入。")
}

func (d *winDesktop) attachmentDownloads() (string, error) {
	return windows.KnownFolderPath(windows.FOLDERID_Downloads, 0)
}
func (d *winDesktop) showAttachment(file string) error {
	if _, err := os.Stat(file); err != nil {
		return err
	}
	// Ask Explorer itself to reveal the file in its containing folder.
	var explorerPID uint32
	shell, _, _ := user.NewProc("GetShellWindow").Call()
	if shell != 0 {
		user.NewProc("GetWindowThreadProcessId").Call(shell, uintptr(unsafe.Pointer(&explorerPID)))
		if explorerPID != 0 {
			user.NewProc("AllowSetForegroundWindow").Call(uintptr(explorerPID))
		}
	}
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	ole := syscall.NewLazyDLL("ole32.dll")
	hr, _, _ := ole.NewProc("CoInitializeEx").Call(0, 2)
	if int32(hr) >= 0 {
		defer ole.NewProc("CoUninitialize").Call()
	}
	path, err := windows.UTF16PtrFromString(file)
	if err != nil {
		return err
	}
	shell32 := syscall.NewLazyDLL("shell32.dll")
	var pidl uintptr
	hr, _, _ = shell32.NewProc("SHParseDisplayName").Call(uintptr(unsafe.Pointer(path)), 0, uintptr(unsafe.Pointer(&pidl)), 0, 0)
	if int32(hr) < 0 || pidl == 0 {
		return errors.New("无法定位文件。")
	}
	defer ole.NewProc("CoTaskMemFree").Call(pidl)
	hr, _, _ = shell32.NewProc("SHOpenFolderAndSelectItems").Call(pidl, 0, 0, 0)
	if int32(hr) < 0 {
		return errors.New("无法打开文件所在位置。")
	}
	return nil
}
func (d *winDesktop) attachmentChip(file, window, title string) bool {
	return d.attachmentControl(file, window, title, false)
}
func (d *winDesktop) attachmentControl(file, window, title string, remove bool) bool {
	_, raw, ok := strings.Cut(window, "/")
	id, err := strconv.ParseUint(raw, 16, 64)
	if !ok || err != nil {
		return false
	}
	hwnd := uintptr(id)
	if top, _, _ := foreground.Call(); top != hwnd {
		return false
	}
	if ctx, err := windowGeometry(hwnd, window); err != nil || title != "" && ctx.title != title {
		return false
	}
	script := strings.Split(focusScript, "$focus =")[0] + `
    $node=$ae::FocusedElement
    if (!(Inside $node) -or !(Writable $node)) {exit 1}
    for ($i=0;$i -lt 3;$i++) {
      $node=$walker.GetParent($node)
      if (!$node -or $node.Equals($root) -or $node.Current.ControlType -eq [System.Windows.Automation.ControlType]::Document) {break}
      $condition=New-Object System.Windows.Automation.PropertyCondition($ae::ControlTypeProperty,[System.Windows.Automation.ControlType]::Button)
      foreach ($button in $node.FindAll([System.Windows.Automation.TreeScope]::Descendants,$condition)) {
        $text=$button.Current.Name+' '+$button.Current.HelpText
        if ($env:SHARKODE_DETACH -eq "true") {
          $n=$env:SHARKODE_FILENAME
          if (@("Remove $n","Remove attachment $n","移除$n","移除 $n","删除附件 $n") -contains $button.Current.Name -and (Inside $ae::FocusedElement)) {
            $button.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke();exit 0
          }
          continue
        }
        if ($text.Contains($env:SHARKODE_FILENAME) -and $text -match 'remove|attachment|移除|附件') {exit 0}
      }
    }
    exit 1
    `
	return runAutomation(hwnd, script, "SHARKODE_FILENAME="+filepath.Base(file), "SHARKODE_DETACH="+strconv.FormatBool(remove)) == nil
}
func (d *winDesktop) pasteAttachment(file, window, title string, allowed func() bool) string {
	_, raw, ok := strings.Cut(window, "/")
	id, err := strconv.ParseUint(raw, 16, 64)
	if !ok || err != nil {
		return "savedOnly"
	}
	hwnd := uintptr(id)
	if ctx, err := windowGeometry(hwnd, window); err != nil || title != "" && ctx.title != title {
		return "savedOnly"
	}
	if active, _, _ := foreground.Call(); active != hwnd {
		return "savedOnly"
	}
	// Verify a focused composer in this exact window before changing the clipboard.
	script := strings.Split(focusScript, "$focus =")[0] + `
 $f=$ae::FocusedElement
 if (!(Inside $f) -or !(Writable $f)) {
   $cond=New-Object System.Windows.Automation.PropertyCondition($ae::ControlTypeProperty,[System.Windows.Automation.ControlType]::Edit)
   $fields=@($root.FindAll([System.Windows.Automation.TreeScope]::Descendants,$cond) | Where-Object {(Writable $_) -and (Composer $_)})
   if ($fields.Count -ne 1) {exit 1}
   $f=$fields[0];$f.SetFocus()
   if (!$f.Equals($ae::FocusedElement)) {exit 1}
 }
 Add-Type -AssemblyName System.Windows.Forms
 $files=New-Object System.Collections.Specialized.StringCollection
 [void]$files.Add($env:SHARKODE_ATTACHMENT)
 [System.Windows.Forms.Clipboard]::SetFileDropList($files)
 if (!$f.Equals($ae::FocusedElement)) {exit 1}
 `
	alreadyPresent := d.attachmentChip(file, window, title)
	if runAutomation(hwnd, script, "SHARKODE_ATTACHMENT="+file) != nil {
		return "savedOnly"
	}
	if active, _, _ := foreground.Call(); active != hwnd {
		return "savedOnly"
	}
	if !allowed() || title != "" && titleOf(hwnd) != title {
		return "savedOnly"
	}
	if send([]inputRecord{keyRecord(0x11, false, false), keyRecord(0x56, false, false), keyRecord(0x56, false, true), keyRecord(0x11, false, true)}) != nil {
		return "savedOnly"
	}
	if alreadyPresent {
		return "inspectOnly"
	}
	return "inspect"
}

func (d *winDesktop) copyAttachment(file string) bool {
	return runAutomation(0, `Add-Type -AssemblyName System.Windows.Forms
 $ErrorActionPreference='Stop'
 $files=New-Object System.Collections.Specialized.StringCollection
 [void]$files.Add($env:SHARKODE_ATTACHMENT)
 [System.Windows.Forms.Clipboard]::SetFileDropList($files)`, "SHARKODE_ATTACHMENT="+file) == nil
}
