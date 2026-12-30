package main

import (
	"errors"
	"os"
	"runtime"
	"testing"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
)

// Verify the OS shell verb and the real Control Panel host on an ephemeral
// GitHub desktop only. Never install from a local developer test run.
func testShellInstall(t *testing.T, saver string) {
	t.Helper()
	if os.Getenv("GITHUB_ACTIONS") != "true" || os.Getenv("RUNNER_ENVIRONMENT") != "github-hosted" {
		t.Fatal("shell integration requires a disposable GitHub-hosted runner")
	}
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	setDisplayScaling()
	if err := windows.CoInitializeEx(0, windows.COINIT_APARTMENTTHREADED); err != nil && err != windows.Errno(1) {
		t.Fatal(err)
	}
	defer windows.CoUninitialize()
	key, err := registry.OpenKey(registry.CURRENT_USER, "Control Panel\\Desktop", registry.QUERY_VALUE|registry.SET_VALUE)
	if err != nil {
		t.Fatal(err)
	}
	defer key.Close()
	for _, name := range []string{"SCRNSAVE.EXE", "ScreenSaveActive", "ScreenSaveTimeOut", "ScreenSaverIsSecure"} {
		old, kind, err := key.GetStringValue(name)
		missing := errors.Is(err, registry.ErrNotExist)
		if !missing && (err != nil || kind != registry.SZ) {
			t.Fatalf("read %s: %v type=%d", name, err, kind)
		}
		defer func() {
			if missing {
				if err := key.DeleteValue(name); err != nil && !errors.Is(err, registry.ErrNotExist) {
					t.Error(err)
				}
			} else if err := key.SetStringValue(name, old); err != nil {
				t.Error(err)
			}
		}()
	}

	expected, err := os.Stat(saver)
	if err != nil {
		t.Fatal(err)
	}
	verb, _ := windows.UTF16PtrFromString("install")
	file, _ := windows.UTF16PtrFromString(saver)
	if err := windows.ShellExecute(0, verb, file, nil, nil, windows.SW_SHOWNORMAL); err != nil {
		t.Fatalf("shell Install verb: %v", err)
	}
	// Match the preview by its exact executable path, not a window title or
	// an arbitrary active dialog. Never interact with an unrelated window.
	var dialog, child uintptr
	var matches, candidates int
	findPreview := windows.NewCallback(func(hwnd, unused uintptr) uintptr {
		var class [64]uint16
		if _, err := windows.GetClassName(windows.HWND(hwnd), &class[0], int32(len(class))); err != nil || windows.UTF16ToString(class[:]) != "MatrixV1NativeHost" {
			return 1
		}
		candidates++
		var pid uint32
		hostUser32.NewProc("GetWindowThreadProcessId").Call(hwnd, uintptr(unsafe.Pointer(&pid)))
		proc, err := windows.OpenProcess(windows.PROCESS_QUERY_LIMITED_INFORMATION, false, pid)
		if err != nil {
			return 1
		}
		defer windows.CloseHandle(proc)
		var path [1024]uint16
		n := uint32(len(path))
		if windows.QueryFullProcessImageName(proc, 0, &path[0], &n) == nil {
			// The shell can expand short aliases such as RUNNER~1.
			actual, err := os.Stat(windows.UTF16ToString(path[:]))
			if err != nil || !os.SameFile(expected, actual) {
				return 1
			}
			matches++
			visible, _, _ := hostUser32.NewProc("IsWindowVisible").Call(hwnd)
			if visible != 0 {
				child = hwnd
				return 0
			}
		}
		return 1
	})
	findPanel := windows.NewCallback(func(hwnd, unused uintptr) uintptr {
		windows.EnumChildWindows(windows.HWND(hwnd), findPreview, nil)
		if child != 0 {
			dialog = hwnd
			return 0
		}
		return 1
	})
	deadline := time.Now().Add(20 * time.Second)
	for time.Now().Before(deadline) && dialog == 0 {
		pumpDesktop()
		_ = windows.EnumWindows(findPanel, nil)
	}
	if dialog == 0 {
		t.Fatalf("Install did not open a visible Control Panel preview, candidates=%d, matching=%d", candidates, matches)
	}
	hostPostMessage.Call(dialog, hostWMClose, 0, 0)
	for time.Now().Before(deadline.Add(5 * time.Second)) {
		ok, _, _ := hostIsWindow.Call(child)
		if ok == 0 {
			t.Log("Shell Install opened and closed the packaged Control Panel preview")
			return
		}
		pumpDesktop()
	}
	t.Fatal("Control Panel preview did not close")
}
