//go:build windows

package main

import (
	"errors"
	"fmt"
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	hostUser32            = windows.NewLazySystemDLL("user32.dll")
	hostKernel32          = windows.NewLazySystemDLL("kernel32.dll")
	hostCreateWindow      = hostUser32.NewProc("CreateWindowExW")
	hostDefWindowProc     = hostUser32.NewProc("DefWindowProcW")
	hostRegisterClass     = hostUser32.NewProc("RegisterClassExW")
	hostUnregisterClass   = hostUser32.NewProc("UnregisterClassW")
	hostDestroyWindow     = hostUser32.NewProc("DestroyWindow")
	hostPostMessage       = hostUser32.NewProc("PostMessageW")
	hostPostQuitMessage   = hostUser32.NewProc("PostQuitMessage")
	hostGetMessage        = hostUser32.NewProc("GetMessageW")
	hostTranslateMessage  = hostUser32.NewProc("TranslateMessage")
	hostDispatchMessage   = hostUser32.NewProc("DispatchMessageW")
	hostShowWindow        = hostUser32.NewProc("ShowWindow")
	hostSetWindowPos      = hostUser32.NewProc("SetWindowPos")
	hostGetClientRect     = hostUser32.NewProc("GetClientRect")
	hostIsWindow          = hostUser32.NewProc("IsWindow")
	hostSetTimer          = hostUser32.NewProc("SetTimer")
	hostKillTimer         = hostUser32.NewProc("KillTimer")
	hostEnumMonitors      = hostUser32.NewProc("EnumDisplayMonitors")
	hostGetMonitorInfo    = hostUser32.NewProc("GetMonitorInfoW")
	hostMonitorFromWindow = hostUser32.NewProc("MonitorFromWindow")
	hostGetLastInputInfo  = hostUser32.NewProc("GetLastInputInfo")
	hostShowCursor        = hostUser32.NewProc("ShowCursor")
	hostSetCursor         = hostUser32.NewProc("SetCursor")
	hostProcessDPI        = hostUser32.NewProc("SetProcessDpiAwarenessContext")
	hostThreadDPI         = hostUser32.NewProc("SetThreadDpiAwarenessContext")
	hostFindWindow        = hostUser32.NewProc("FindWindowW")
	hostForeground        = hostUser32.NewProc("SetForegroundWindow")
	hostIsIconic          = hostUser32.NewProc("IsIconic")
	hostUpdateWindow      = hostUser32.NewProc("UpdateWindow")
	hostGetDPI            = hostUser32.NewProc("GetDpiForWindow")
	hostAdjustRectDPI     = hostUser32.NewProc("AdjustWindowRectExForDpi")
	hostAdjustRect        = hostUser32.NewProc("AdjustWindowRectEx")
	hostGetModule         = hostKernel32.NewProc("GetModuleHandleW")
	hostWndCallback       = windows.NewCallback(hostWindowProc)
	hostMonitorCallback   = windows.NewCallback(hostEnumerateMonitor)
	hostActive            *nativeHost
)

const (
	hostWMClose            = 0x0010
	hostWMDestroy          = 0x0002
	hostWMSize             = 0x0005
	hostWMSetCursor        = 0x0020
	hostWMTimer            = 0x0113
	hostWMDPIChanged       = 0x02e0
	hostWMDisplayChange    = 0x007e
	hostWMSysCommand       = 0x0112
	hostWMActivateApp      = 0x001c
	hostWSChild            = 0x40000000
	hostWSPopup            = 0x80000000
	hostWSOverlappedWindow = 0x00cf0000
	hostWSClipChildren     = 0x02000000
	hostWSClipSiblings     = 0x04000000
	hostSWPNoActivate      = 0x0010
	hostSWPNoZOrder        = 0x0004
)

type hostWindowClass struct {
	Size, Style                        uint32
	Proc                               uintptr
	ClassExtra, WindowExtra            int32
	Instance, Icon, Cursor, Background uintptr
	MenuName, ClassName                *uint16
	SmallIcon                          uintptr
}

type hostMessage struct {
	Window         uintptr
	Message        uint32
	WParam, LParam uintptr
	Time           uint32
	X, Y           int32
	Private        uint32
}

type hostMonitorInfo struct {
	Size          uint32
	Monitor, Work hostRect
	Flags         uint32
}

type hostWindow struct {
	previewBounds hostRect
	view          *browserView
	closed        bool
}

type nativeHost struct {
	command            Command
	windows            map[uintptr]*hostWindow
	monitors           []hostRect
	creating, stopping bool
	inputTime          uint32
	inputValid         bool
	failure            error
}

// Set the process default before WebView2 creates any windows. If an existing
// policy has already set it, request per-monitor scaling on the UI thread.
func setDisplayScaling() {
	const perMonitorV2 = ^uintptr(3)
	if hostProcessDPI.Find() == nil {
		if ok, _, _ := hostProcessDPI.Call(perMonitorV2); ok != 0 {
			return
		}
	}
	if hostThreadDPI.Find() == nil {
		hostThreadDPI.Call(perMonitorV2)
	}
}

// runHost must run on the locked, COM-initialized UI thread.
func runHost(cmd Command, settings Settings) error {
	if hostActive != nil {
		return errors.New("native host already running")
	}
	if cmd.Mode != Configure && cmd.Mode != Preview && cmd.Mode != Show {
		return errors.New("invalid window mode")
	}
	if cmd.Parent != 0 {
		valid, _, _ := hostIsWindow.Call(cmd.Parent)
		if valid == 0 {
			return errors.New("parent window no longer exists")
		}
	} else if cmd.Mode == Preview {
		return errors.New("preview requires a parent window")
	}
	// Reuse the dialog without disabling a window owned by another process.
	name := "MatrixV1NativeHost"
	if cmd.Mode == Configure {
		name = "MatrixV1ScreenSaverSettings"
	}
	className, _ := windows.UTF16PtrFromString(name)
	if cmd.Mode == Configure {
		existing, _, _ := hostFindWindow.Call(uintptr(unsafe.Pointer(className)), 0)
		if existing != 0 {
			if minimized, _, _ := hostIsIconic.Call(existing); minimized != 0 {
				hostShowWindow.Call(existing, 9) // SW_RESTORE
			}
			hostForeground.Call(existing)
			return nil
		}
	}
	h := &nativeHost{command: cmd, windows: make(map[uintptr]*hostWindow), creating: true}
	hostActive = h
	defer func() { hostActive = nil }()
	instance, _, err := hostGetModule.Call(0)
	if instance == 0 {
		return hostCallError("GetModuleHandleW", err)
	}
	wc := hostWindowClass{Size: uint32(unsafe.Sizeof(hostWindowClass{})), Proc: hostWndCallback, Instance: instance, ClassName: className}
	// BLACK_BRUSH keeps the host black while its browser initializes.
	brush, _, _ := windows.NewLazySystemDLL("gdi32.dll").NewProc("GetStockObject").Call(4)
	wc.Background = brush
	atom, _, err := hostRegisterClass.Call(uintptr(unsafe.Pointer(&wc)))
	if atom == 0 {
		return hostCallError("RegisterClassExW", err)
	}
	defer hostUnregisterClass.Call(uintptr(unsafe.Pointer(className)), instance)
	defer h.destroyAll()
	if cmd.Mode == Show {
		ok, _, callErr := hostEnumMonitors.Call(0, 0, hostMonitorCallback, 0)
		if ok == 0 || len(h.monitors) == 0 {
			return hostCallError("EnumDisplayMonitors", callErr)
		}
		h.inputTime, h.inputValid = hostLastInput()
		if !h.inputValid {
			return errors.New("GetLastInputInfo failed")
		}
		cursorCalls := 0
		for {
			value, _, _ := hostShowCursor.Call(0)
			cursorCalls++
			if int32(value) < 0 {
				break
			}
		}
		defer func() {
			for ; cursorCalls > 0; cursorCalls-- {
				hostShowCursor.Call(1)
			}
		}()
	} else if cmd.Mode == Preview {
		var rect hostRect
		ok, _, callErr := hostGetClientRect.Call(cmd.Parent, uintptr(unsafe.Pointer(&rect)))
		if ok == 0 {
			return hostCallError("GetClientRect", callErr)
		}
		h.monitors = []hostRect{rect}
	} else {
		rect, rectErr := hostConfigurationRect(cmd.Parent)
		if rectErr != nil {
			return rectErr
		}
		h.monitors = []hostRect{rect}
	}
	// Create and paint all black windows before the first slow WebView2
	// initialization. Preserve monitor order for assigning the palette.
	handles := make([]uintptr, 0, len(h.monitors))
	for i, rect := range h.monitors {
		if h.stopping {
			break
		}
		style := uint32(hostWSClipChildren | hostWSClipSiblings)
		extended := uintptr(0)
		parent := cmd.Parent
		switch cmd.Mode {
		case Configure:
			style |= hostWSOverlappedWindow
		case Preview:
			style |= hostWSChild
		case Show:
			style |= hostWSPopup
			extended = 0x88 // WS_EX_TOPMOST | WS_EX_TOOLWINDOW
			parent = 0
		}
		title, _ := windows.UTF16PtrFromString("Matrix v1 — Screen Saver Settings")
		hwnd, _, callErr := hostCreateWindow.Call(extended, uintptr(unsafe.Pointer(className)), uintptr(unsafe.Pointer(title)), uintptr(style), uintptr(rect.Left), uintptr(rect.Top), uintptr(rect.width()), uintptr(rect.height()), parent, 0, instance, 0)
		if hwnd == 0 {
			return hostCallError("CreateWindowExW", callErr)
		}
		w := &hostWindow{previewBounds: rect}
		h.windows[hwnd] = w
		// A timer catches activity even when a WebView child owns keyboard focus.
		if cmd.Mode != Configure && i == 0 {
			timer, _, timerErr := hostSetTimer.Call(hwnd, 1, 100, 0)
			if timer == 0 {
				return hostCallError("SetTimer", timerErr)
			}
		}
		handles = append(handles, hwnd)
		if cmd.Mode == Show {
			hostShowWindow.Call(hwnd, 5) // SW_SHOW
			hostUpdateWindow.Call(hwnd)
		}
	}
	colours := displayColours(settings, len(handles))
	for i, hwnd := range handles {
		w := h.windows[hwnd]
		if h.stopping || w == nil {
			break
		}
		view, viewErr := newView(hwnd, cmd.Mode, settings, colours[i], func() {
			if !w.closed && hostActive == h {
				hostPostMessage.Call(hwnd, hostWMClose, 0, 0)
			}
		})
		// newView may pump WM_CLOSE/WM_DESTROY before returning its view.
		if w.closed || h.stopping {
			if view != nil {
				view.close()
			}
			break
		}
		if viewErr != nil {
			if view != nil {
				view.close()
			}
			return viewErr
		}
		if view == nil {
			return errors.New("newView returned no browser")
		}
		w.view = view
		w.view.resize()
		if w.closed || h.stopping {
			break
		}
		switch cmd.Mode {
		case Preview:
			hostShowWindow.Call(hwnd, 4) // SW_SHOWNOACTIVATE
		case Configure:
			hostShowWindow.Call(hwnd, 5) // SW_SHOW
		}
	}
	h.creating = false
	if h.stopping {
		return h.failure
	}
	var msg hostMessage
	for {
		result, _, callErr := hostGetMessage.Call(uintptr(unsafe.Pointer(&msg)), 0, 0, 0)
		if int32(result) == -1 {
			return hostCallError("GetMessageW", callErr)
		}
		if result == 0 {
			return h.failure
		}
		hostTranslateMessage.Call(uintptr(unsafe.Pointer(&msg)))
		hostDispatchMessage.Call(uintptr(unsafe.Pointer(&msg)))
	}
}

func hostCallError(name string, err error) error {
	if err == nil || err == windows.ERROR_SUCCESS {
		return fmt.Errorf("%s failed", name)
	}
	return fmt.Errorf("%s: %w", name, err)
}

func hostEnumerateMonitor(monitor, dc uintptr, rect *hostRect, data uintptr) uintptr {
	if hostActive != nil && rect != nil {
		hostActive.monitors = append(hostActive.monitors, *rect)
	}
	return 1
}

func hostConfigurationRect(owner uintptr) (hostRect, error) {
	monitor, _, _ := hostMonitorFromWindow.Call(owner, 1)
	info := hostMonitorInfo{Size: uint32(unsafe.Sizeof(hostMonitorInfo{}))}
	ok, _, err := hostGetMonitorInfo.Call(monitor, uintptr(unsafe.Pointer(&info)))
	if ok == 0 {
		return hostRect{}, hostCallError("GetMonitorInfoW", err)
	}
	dpi := uint32(96)
	if owner != 0 && hostGetDPI.Find() == nil {
		value, _, _ := hostGetDPI.Call(owner)
		if value != 0 {
			dpi = uint32(value)
		}
	}
	// Query the monitor DPI when no owner exists (including a high-DPI primary).
	if owner == 0 {
		getDPI := windows.NewLazySystemDLL("shcore.dll").NewProc("GetDpiForMonitor")
		if getDPI.Find() == nil {
			var x, y uint32
			result, _, _ := getDPI.Call(monitor, 0, uintptr(unsafe.Pointer(&x)), uintptr(unsafe.Pointer(&y)))
			if result == 0 && x != 0 {
				dpi = x
			}
		}
	}
	rect := hostRect{Right: hostScale(590, dpi), Bottom: hostScale(660, dpi)}
	if hostAdjustRectDPI.Find() == nil {
		ok, _, err = hostAdjustRectDPI.Call(uintptr(unsafe.Pointer(&rect)), hostWSOverlappedWindow, 0, 0, uintptr(dpi))
	} else {
		ok, _, err = hostAdjustRect.Call(uintptr(unsafe.Pointer(&rect)), hostWSOverlappedWindow, 0, 0)
	}
	if ok == 0 {
		return hostRect{}, hostCallError("AdjustWindowRectEx", err)
	}
	return hostCenteredRect(info.Work, rect.width(), rect.height()), nil
}

func hostLastInput() (uint32, bool) {
	info := struct{ Size, Time uint32 }{Size: 8}
	ok, _, _ := hostGetLastInputInfo.Call(uintptr(unsafe.Pointer(&info)))
	return info.Time, ok != 0
}

func (h *nativeHost) requestClose() {
	if h.stopping {
		return
	}
	h.stopping = true
	for hwnd, w := range h.windows {
		if !w.closed {
			hostPostMessage.Call(hwnd, hostWMClose, 0, 0)
		}
	}
}

func (h *nativeHost) destroyAll() {
	h.creating = true // Cleanup must not leave WM_QUIT queued for another message loop.
	h.stopping = true
	for hwnd := range h.windows {
		hostDestroyWindow.Call(hwnd)
	}
}

func hostWindowProc(hwnd uintptr, message uint32, wParam, lParam uintptr) uintptr {
	h := hostActive
	if h == nil {
		value, _, _ := hostDefWindowProc.Call(hwnd, uintptr(message), wParam, lParam)
		return value
	}
	w := h.windows[hwnd]
	if w == nil {
		value, _, _ := hostDefWindowProc.Call(hwnd, uintptr(message), wParam, lParam)
		return value
	}
	switch message {
	case hostWMClose:
		// WebView2 pumps messages while creating its controller. Leave the
		// parent alive until Embed returns, then let runHost unwind.
		if h.creating {
			h.stopping = true
			return 0
		}
		hostDestroyWindow.Call(hwnd)
		return 0
	case hostWMDestroy:
		w.closed = true
		view := w.view
		w.view = nil
		delete(h.windows, hwnd)
		hostKillTimer.Call(hwnd, 1)
		h.requestClose()
		if view != nil {
			view.close()
		}
		if !h.creating && len(h.windows) == 0 {
			hostPostQuitMessage.Call(0)
		}
		return 0
	case hostWMSize:
		if w.view != nil && !w.closed {
			w.view.resize()
		}
		return 0
	case hostWMSetCursor:
		if h.command.Mode == Show {
			hostSetCursor.Call(0)
			return 1
		}
	case hostWMTimer:
		if wParam != 1 {
			break
		}
		if h.command.Mode == Show {
			current, ok := hostLastInput()
			if !ok {
				h.failure = errors.New("GetLastInputInfo failed")
				h.requestClose()
			} else if h.inputValid && hostInputChanged(h.inputTime, current) {
				h.requestClose()
			}
		} else if h.command.Mode == Preview {
			valid, _, _ := hostIsWindow.Call(h.command.Parent)
			var rect hostRect
			ok, _, _ := hostGetClientRect.Call(h.command.Parent, uintptr(unsafe.Pointer(&rect)))
			if valid == 0 || ok == 0 {
				h.requestClose()
			} else if rect != w.previewBounds {
				if moved, _, _ := hostSetWindowPos.Call(hwnd, 0, 0, 0, uintptr(rect.width()), uintptr(rect.height()), hostSWPNoActivate|hostSWPNoZOrder); moved != 0 {
					w.previewBounds = rect
				}
			}
		}
		return 0
	case hostWMDPIChanged:
		if h.command.Mode == Show && !h.creating {
			h.requestClose()
		}
		if h.command.Mode == Configure && lParam != 0 {
			// LPARAM is a borrowed RECT only for this message. Copy it while
			// handling the callback, without converting integers to Go pointers.
			var r hostRect
			hostKernel32.NewProc("RtlMoveMemory").Call(uintptr(unsafe.Pointer(&r)), lParam, unsafe.Sizeof(r))
			hostSetWindowPos.Call(hwnd, 0, uintptr(r.Left), uintptr(r.Top), uintptr(r.width()), uintptr(r.height()), hostSWPNoActivate|hostSWPNoZOrder)
		}
		return 0
	case hostWMDisplayChange:
		if h.command.Mode == Show {
			h.requestClose()
			return 0
		}
	case hostWMSysCommand:
		if h.command.Mode == Show && wParam&0xfff0 == 0xf140 {
			return 0
		}
	case hostWMActivateApp:
		if h.command.Mode == Show && wParam == 0 && !h.creating {
			h.requestClose()
		}
	}
	value, _, _ := hostDefWindowProc.Call(hwnd, uintptr(message), wParam, lParam)
	return value
}
