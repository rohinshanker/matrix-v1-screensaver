// Matrix v1 runs as a Windows screen saver. Keep all windows and WebView2
// controllers on one COM single-threaded apartment for the process lifetime.
package main

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"unsafe"

	"github.com/wailsapp/go-webview2/pkg/edge"
	"github.com/wailsapp/go-webview2/webviewloader"
	"golang.org/x/sys/windows"
)

func main() {
	runtime.LockOSThread()
	cmd, err := parseCommand(os.Args[1:])
	if err != nil {
		os.Exit(2)
	}
	if err := run(cmd); err != nil {
		if cmd.Mode == Configure {
			alert(err.Error())
		}
		os.Exit(1)
	}
}

func alert(message string) {
	title, _ := windows.UTF16PtrFromString("Matrix v1")
	text, _ := windows.UTF16PtrFromString(message)
	windows.MessageBox(0, text, title, windows.MB_OK|windows.MB_ICONERROR)
}

func run(cmd Command) error {
	setDisplayScaling()
	if err := windows.CoInitializeEx(0, windows.COINIT_APARTMENTTHREADED); err != nil && err != windows.Errno(1) {
		return fmt.Errorf("initialize Windows COM: %w", err)
	}
	defer windows.CoUninitialize()
	version, err := webviewloader.GetAvailableCoreWebView2BrowserVersionString("")
	if err != nil || version == "" {
		return errors.New("Matrix v1 needs the Microsoft Edge WebView2 Runtime. Install or repair the Evergreen Runtime from Microsoft and try again.")
	}
	settings, err := loadSettings()
	if err != nil {
		if cmd.Mode == Configure {
			alert("Could not load settings. Using defaults.\n\n" + err.Error())
		}
		settings = defaultSettings()
	}
	return runHost(cmd, settings)
}

type browserView struct {
	web *edge.Chromium
}

func newView(hwnd uintptr, mode Mode, settings Settings, colour string, closeWindow func()) (*browserView, error) {
	html, err := document(mode, settings, colour)
	if err != nil {
		return nil, err
	}
	dir, err := os.UserCacheDir()
	if err != nil {
		return nil, err
	}
	web := edge.NewChromium()
	web.SetGlobalPermission(edge.CoreWebView2PermissionStateDeny)
	web.DataPath = filepath.Join(dir, "Matrix v1", "WebView2")
	// Embed runs a nested message loop. An environment-creation failure never
	// reaches its success condition, so terminate this saver process on error.
	web.SetErrorCallback(func(err error) {
		if mode == Configure {
			alert("Could not run WebView2.\n\n" + err.Error())
		}
		os.Exit(1)
	})
	web.ProcessFailedCallback = func(_ *edge.ICoreWebView2, args *edge.ICoreWebView2ProcessFailedEventArgs) {
		kind, err := args.GetProcessFailedKind()
		if err != nil || kind <= edge.COREWEBVIEW2_PROCESS_FAILED_KIND_RENDER_PROCESS_UNRESPONSIVE {
			closeWindow()
		}
	}
	if mode == Configure {
		web.MessageCallback = func(message string, _ *edge.ICoreWebView2, args *edge.ICoreWebView2WebMessageReceivedEventArgs) {
			source, err := args.GetSource()
			if err != nil || source != "about:blank" {
				return
			}
			if err := settingsAction(mode, source, message, saveSettings); err != nil {
				web.Eval("document.getElementById('status').textContent='Could not save settings.'")
				return
			}
			closeWindow()
		}
		web.NavigationCompletedCallback = func(_ *edge.ICoreWebView2, _ *edge.ICoreWebView2NavigationCompletedEventArgs) {
			web.Focus()
		}
	}
	if !web.Embed(hwnd) {
		return nil, errors.New("could not start WebView2")
	}
	view := &browserView{web}
	if err := view.configure(mode); err != nil {
		view.close()
		return nil, err
	}
	web.NavigateToString(html)
	return view, nil
}

func (v *browserView) configure(mode Mode) error {
	web := v.web
	settings, err := web.GetSettings()
	if err != nil {
		return err
	}
	defer settings.Release()
	for _, disable := range []func(bool) error{
		settings.PutAreDefaultContextMenusEnabled, settings.PutAreDevToolsEnabled,
		settings.PutAreHostObjectsAllowed, settings.PutIsStatusBarEnabled,
		settings.PutIsZoomControlEnabled, settings.PutAreDefaultScriptDialogsEnabled,
	} {
		if err := disable(false); err != nil {
			return err
		}
	}
	if err := settings.PutIsWebMessageEnabled(mode == Configure); err != nil {
		return err
	}
	if extra := settings.GetICoreWebView2Settings3(); extra != nil {
		// The pinned binding's setter passes a pointer instead of a BOOL.
		p := uintptr(unsafe.Pointer(extra))
		hr, _, _ := extra.Vtbl.PutAreBrowserAcceleratorKeysEnabled.Call(p, 0)
		extra.Vtbl.Release.Call(p)
		if int32(hr) < 0 {
			return windows.Errno(hr)
		}
	}
	if err := web.AllowExternalDrag(false); err != nil && !errors.Is(err, edge.UnsupportedCapabilityError) {
		return err
	}
	if mode != Configure {
		web.SetBackgroundColour(0, 0, 0, 255)
	}
	// The binding uses raw-pixel bounds. Restore automatic monitor scaling
	// so WebView2 also updates CSS pixels as the window moves between screens.
	if c := web.GetController().GetICoreWebView2Controller3(); c != nil {
		err := c.PutShouldDetectMonitorScaleChanges(true)
		c.Vtbl.Release.Call(uintptr(unsafe.Pointer(c)))
		if err != nil {
			return err
		}
	}
	return web.Show()
}

func (v *browserView) resize() {
	if v.web != nil {
		// Resize uses the correct RECT calling convention for each target.
		v.web.Resize()
	}
}

func (v *browserView) close() {
	if v.web == nil {
		return
	}
	web := v.web
	v.web = nil
	web.ShuttingDown()
	controller := web.GetController()
	// The binding exposes Close on the Controller3 vtable.
	if c := controller.GetICoreWebView2Controller3(); c != nil {
		c.Vtbl.Close.Call(uintptr(unsafe.Pointer(c)))
		c.Vtbl.Release.Call(uintptr(unsafe.Pointer(c)))
	}
	controller.Release()
	runtime.KeepAlive(web)
}
