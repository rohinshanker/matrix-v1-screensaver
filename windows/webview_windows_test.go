package main

import (
	"os"
	"runtime"
	"testing"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

// Exercise the real WebView2 message bridge on a Windows desktop. The test
// uses a private profile, never installs the saver and never sends OS input.
func TestWebView2Settings(t *testing.T) {
	if os.Getenv("MATRIX_WINDOWS_SMOKE") != "1" {
		t.Skip("requires a Windows desktop with the WebView2 Runtime")
	}
	t.Setenv("AppData", t.TempDir())
	t.Setenv("LocalAppData", t.TempDir())
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	if err := windows.CoInitializeEx(0, windows.COINIT_APARTMENTTHREADED); err != nil && err != windows.Errno(1) {
		t.Fatal(err)
	}
	defer windows.CoUninitialize()

	class, _ := windows.UTF16PtrFromString("STATIC")
	hwnd, _, err := hostCreateWindow.Call(0, uintptr(unsafe.Pointer(class)), 0, hostWSPopup,
		0, 0, 590, 660, 0, 0, 0, 0)
	if hwnd == 0 {
		t.Fatal(err)
	}
	defer hostDestroyWindow.Call(hwnd)
	closed := false
	view, err := newView(hwnd, Configure, defaultSettings(), "#00ff00", func() { closed = true })
	if err != nil {
		t.Fatal(err)
	}
	defer view.close()
	view.resize()
	// The window stays hidden. Do not move focus to it on navigation.
	view.web.NavigationCompletedCallback = nil
	timer, _, err := hostSetTimer.Call(hwnd, 1, 100, 0)
	if timer == 0 {
		t.Fatal(err)
	}
	defer hostKillTimer.Call(hwnd, timer)
	deadline := time.Now().Add(15 * time.Second)
	for !closed && time.Now().Before(deadline) {
		var message hostMessage
		result, _, err := hostGetMessage.Call(uintptr(unsafe.Pointer(&message)), 0, 0, 0)
		if int32(result) <= 0 {
			t.Fatalf("unexpected end of message loop: %v", err)
		}
		if message.Window == hwnd && message.Message == hostWMTimer && message.WParam == timer {
			view.web.Eval(`(() => {
				const rain = document.getElementById("rain")?.contentWindow;
				if (!rain?.matrixGrid?.rows || window.submitted) return;
				window.submitted = true;
				document.getElementById("size").value = 37;
				document.getElementById("ok").click();
			})()`)
		}
		hostTranslateMessage.Call(uintptr(unsafe.Pointer(&message)))
		hostDispatchMessage.Call(uintptr(unsafe.Pointer(&message)))
	}
	got, err := loadSettings()
	if !closed || err != nil || got.Size != 37 {
		t.Fatalf("WebView2 save failed: close=%v settings=%+v error=%v", closed, got, err)
	}
}
