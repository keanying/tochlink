package main

import (
	"crypto/sha256"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"unsafe"

	webview "github.com/jchv/go-webview2"
	"github.com/jchv/go-webview2/webviewloader"
	"golang.org/x/sys/windows"
)

func showStartupError(err error) {
	title, _ := windows.UTF16PtrFromString("Sharkode")
	message, _ := windows.UTF16PtrFromString(err.Error())
	user.NewProc("MessageBoxW").Call(0, uintptr(unsafe.Pointer(message)), uintptr(unsafe.Pointer(title)), 0x10)
}

// Keep one foreground window per interactive Windows session. No browser fallback.
func prepareDesktopWindow() (func(), error) {
	return prepareWindow(`Local\Sharkode.DesktopWindow`, "Sharkode")
}

// The controller has its own window and mutex, so it can run beside the host.
func prepareViewerWindow() (func(), error) {
	return prepareWindow(`Local\Sharkode.ViewerWindow`, viewerTitle)
}

const viewerTitle = "Sharkode 远程控制"

func prepareWindow(mutex, title string) (func(), error) {
	h, e := windows.CreateMutex(nil, false, windows.StringToUTF16Ptr(mutex))
	if errors.Is(e, windows.ERROR_ALREADY_EXISTS) {
		if h != 0 {
			windows.CloseHandle(h)
		}
		name, _ := windows.UTF16PtrFromString(title)
		class, _ := windows.UTF16PtrFromString("webview")
		w, _, _ := user.NewProc("FindWindowW").Call(uintptr(unsafe.Pointer(class)), uintptr(unsafe.Pointer(name)))
		if w != 0 {
			user.NewProc("ShowWindow").Call(w, 9)
			user.NewProc("SetForegroundWindow").Call(w)
		}
		return nil, nil
	}
	if e != nil {
		return nil, e
	}
	release := func() { windows.CloseHandle(h) }
	// Prevent discovery of DLLs via the working directory. Only the trusted system
	// directory and already-loaded modules are searched; the SDK loader is embedded.
	if e := windows.SetDefaultDllDirectories(windows.LOAD_LIBRARY_SEARCH_SYSTEM32); e != nil {
		release()
		return nil, e
	}
	// Prefer the pinned Microsoft SDK loader shipped next to the executable.
	// A missing sidecar (e.g. EXE launched directly from ZIP) can use the embedded copy.
	exe, e := os.Executable()
	if e != nil {
		release()
		return nil, e
	}
	loader := filepath.Join(filepath.Dir(exe), "WebView2Loader.dll")
	if raw, err := os.ReadFile(loader); err == nil {
		expected := map[string]string{"amd64": "c4674acf95f0800793a4a6d61132adf5dfa694c218e482d86093494c4e84100a", "arm64": "255cad81b768fb29e68d7b1605ec64e4daeed8ad0f8e8a4547e1304e8aec505d"}[runtime.GOARCH]
		if !strings.EqualFold(fmt.Sprintf("%x", sha256.Sum256(raw)), expected) {
			release()
			return nil, errors.New("WebView2Loader.dll 与当前 Sharkode 版本不匹配。请将官网下载的完整压缩包解压到新文件夹。")
		}
		if _, err = windows.LoadLibraryEx(loader, 0, windows.LOAD_LIBRARY_SEARCH_SYSTEM32); err != nil {
			release()
			return nil, fmt.Errorf("无法加载桌面窗口组件：%w", err)
		}
	} else if !os.IsNotExist(err) {
		release()
		return nil, err
	}
	v, e := webviewloader.GetInstalledVersion()
	if e != nil || v == "" {
		release()
		return nil, errors.New("无法启动 Sharkode 的桌面界面。请安装或修复 Microsoft Edge WebView2 Runtime 后重新打开 Sharkode。安装步骤见压缩包内的使用说明。\n\nInstall or repair Microsoft Edge WebView2 Runtime, then reopen Sharkode.")
	}
	return release, nil
}

func runDesktopWindow(panel string) error {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	local, _ := os.UserCacheDir()
	roaming, _ := os.UserConfigDir()
	storage, err := desktopCache(local, roaming)
	if err != nil {
		return err
	}
	// WebView2 is embedded in this process's HWND. All navigation stays
	// inside the window; no ShellExecute, external tab or native RPC bindings.
	w := webview.NewWithOptions(webview.WebViewOptions{AutoFocus: true, DataPath: storage, WindowOptions: webview.WindowOptions{Title: "Sharkode", Width: 540, Height: 700, IconId: 1, Center: true}})
	if w == nil {
		return errors.New("无法创建 Sharkode 窗口。请修复 Microsoft Edge WebView2 Runtime 后重试。")
	}
	defer w.Destroy()
	if err := installTray(uintptr(w.Window())); err != nil {
		return err
	}
	go func() {
		<-updateExit
		w.Dispatch(w.Terminate)
	}()
	w.Navigate(panel)
	if updated {
		cleanupUpdate()
	}
	w.Run()
	return nil
}

// runViewerWindow hosts the controller page. Its WebView2 profile is kept
// apart from the host panel's.
func runViewerWindow(page string) error {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	local, _ := os.UserCacheDir()
	roaming, _ := os.UserConfigDir()
	storage, err := desktopCache(local, roaming)
	if err != nil {
		return err
	}
	storage = filepath.Join(storage, "Viewer")
	if err = os.MkdirAll(storage, 0700); err != nil {
		return err
	}
	w := webview.NewWithOptions(webview.WebViewOptions{AutoFocus: true, DataPath: storage, WindowOptions: webview.WindowOptions{Title: viewerTitle, Width: 1280, Height: 800, IconId: 1, Center: true}})
	if w == nil {
		return errors.New("无法创建远程控制窗口。请修复 Microsoft Edge WebView2 Runtime 后重试。")
	}
	defer w.Destroy()
	w.Navigate(page)
	w.Run()
	return nil
}

func packagedForUpdates() bool {
	var length uint32
	code, _, _ := windows.NewLazySystemDLL("kernel32.dll").NewProc("GetCurrentPackageFullName").Call(uintptr(unsafe.Pointer(&length)), 0)
	return code == uintptr(windows.ERROR_INSUFFICIENT_BUFFER) && length > 0
}
