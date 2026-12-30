package main

import (
	"archive/zip"
	"context"
	"debug/pe"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

// Test the actual archive headed for distribution. Deliberately require both
// the opt-in flag and a named package before interacting with a test desktop.
func TestPackagedSaver(t *testing.T) {
	archive := os.Getenv("MATRIX_WINDOWS_ZIP")
	if os.Getenv("MATRIX_WINDOWS_SMOKE") != "1" || archive == "" {
		t.Skip("requires a packaged saver and a disposable Windows desktop")
	}
	architectures := map[string]uint16{"X64": pe.IMAGE_FILE_MACHINE_AMD64, "ARM64": pe.IMAGE_FILE_MACHINE_ARM64}
	expect := architectures[os.Getenv("MATRIX_WINDOWS_HOST")]
	target := map[string]uint16{"amd64": pe.IMAGE_FILE_MACHINE_AMD64, "arm64": pe.IMAGE_FILE_MACHINE_ARM64}[runtime.GOARCH]
	if architectures[strings.ToUpper(os.Getenv("MATRIX_WINDOWS_TARGET"))] != target || target == 0 {
		t.Fatalf("expected %q test binary, got %s", os.Getenv("MATRIX_WINDOWS_TARGET"), runtime.GOARCH)
	}
	var emulated, native uint16
	if err := windows.IsWow64Process2(windows.CurrentProcess(), &emulated, &native); err != nil || expect == 0 || native != expect || target == 0 {
		t.Fatalf("unexpected Windows architecture: native=%#x emulated=%#x want=%#x error=%v", native, emulated, expect, err)
	}
	t.Logf("Native OS %#x, test process %s, emulation query %#x", native, runtime.GOARCH, emulated)
	saver := unpackSaver(t, archive, target)
	// A bad preview handle must never leave a running full-screen process.
	for _, arg := range []string{"/p", "/p:0", "/p:no", "/s:1"} {
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		err := exec.CommandContext(ctx, saver, arg).Run()
		cancel()
		var failure *exec.ExitError
		if !errors.As(err, &failure) || failure.ExitCode() != 2 {
			t.Fatalf("%s: want usage error 2, got %v", arg, err)
		}
	}
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	setDisplayScaling()
	t.Setenv("AppData", t.TempDir())
	t.Setenv("LocalAppData", testWebCache(t))
	prefs := defaultSettings()
	prefs.Colours = []string{"crimson"}
	if err := saveSettings(prefs); err != nil {
		t.Fatal(err)
	}
	var session uint32
	if err := windows.ProcessIdToSessionId(uint32(os.Getpid()), &session); err != nil {
		t.Fatal(err)
	}
	t.Logf("Desktop session %d", session)
	checkDesktop(t, saver)
	if os.Getenv("MATRIX_WINDOWS_INSTALL") == "1" {
		t.Run("installation", func(t *testing.T) { testShellInstall(t, saver) })
	}
}

func unpackSaver(t *testing.T, archive string, machine uint16) string {
	t.Helper()
	z, err := zip.OpenReader(archive)
	if err != nil {
		t.Fatal(err)
	}
	defer z.Close()
	file, err := z.Open("Matrix v1.scr")
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	data, err := io.ReadAll(io.LimitReader(file, 32<<20))
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(t.TempDir(), "Matrix v1.scr")
	if err := os.WriteFile(path, data, 0700); err != nil {
		t.Fatal(err)
	}
	exe, err := pe.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer exe.Close()
	if exe.Machine != machine {
		t.Fatalf("unexpected executable %#x, want %#x", exe.Machine, machine)
	}
	return path
}

// The test owns the preview parent. Its UI thread must continue dispatching
// messages while the other process creates, resizes and destroys its child.
func pumpDesktop() {
	var msg hostMessage
	peek := hostUser32.NewProc("PeekMessageW")
	for {
		ok, _, _ := peek.Call(uintptr(unsafe.Pointer(&msg)), 0, 0, 0, 1)
		if ok == 0 {
			break
		}
		hostTranslateMessage.Call(uintptr(unsafe.Pointer(&msg)))
		hostDispatchMessage.Call(uintptr(unsafe.Pointer(&msg)))
	}
	time.Sleep(30 * time.Millisecond)
}

type runningSaver struct {
	cmd  *exec.Cmd
	done chan struct{}
}

func launchSaver(t *testing.T, path string, args ...string) *runningSaver {
	t.Helper()
	s := &runningSaver{exec.Command(path, args...), make(chan struct{})}
	if err := s.cmd.Start(); err != nil {
		t.Fatal(err)
	}
	go func() { _ = s.cmd.Wait(); close(s.done) }()
	t.Cleanup(func() {
		select {
		case <-s.done:
			return
		default:
		}
		_ = s.cmd.Process.Kill()
		<-s.done
	})
	return s
}

func (s *runningSaver) wait(t *testing.T, what string, ready func() bool) {
	t.Helper()
	deadline := time.Now().Add(15 * time.Second)
	for time.Now().Before(deadline) {
		select {
		case <-s.done:
			t.Fatalf("%v exited before %s: %v", s.cmd.Args[1:], what, s.cmd.ProcessState)
		default:
		}
		if ready() {
			return
		}
		pumpDesktop()
	}
	t.Fatalf("%v timed out waiting for %s", s.cmd.Args[1:], what)
}

func (s *runningSaver) exited(t *testing.T) {
	t.Helper()
	deadline := time.Now().Add(20 * time.Second)
	for time.Now().Before(deadline) {
		select {
		case <-s.done:
			if !s.cmd.ProcessState.Success() {
				t.Fatalf("%v: %v", s.cmd.Args[1:], s.cmd.ProcessState)
			}
			return
		default:
			pumpDesktop()
		}
	}
	t.Fatalf("%v did not exit", s.cmd.Args[1:])
}

func (s *runningSaver) window(t *testing.T, parent uintptr, name string) uintptr {
	t.Helper()
	class, _ := windows.UTF16PtrFromString(name)
	var hwnd uintptr
	find := hostUser32.NewProc("FindWindowExW")
	s.wait(t, "visible "+name, func() bool {
		hwnd, _, _ = find.Call(parent, 0, uintptr(unsafe.Pointer(class)), 0)
		if hwnd == 0 {
			return false
		}
		var pid uint32
		hostUser32.NewProc("GetWindowThreadProcessId").Call(hwnd, uintptr(unsafe.Pointer(&pid)))
		visible, _, _ := hostUser32.NewProc("IsWindowVisible").Call(hwnd)
		return pid == uint32(s.cmd.Process.Pid) && visible != 0
	})
	return hwnd
}

func checkDesktop(t *testing.T, saver string) {
	config := launchSaver(t, saver, "/c:0")
	hwnd := config.window(t, 0, "MatrixV1ScreenSaverSettings")
	second := launchSaver(t, saver, "/c")
	second.exited(t)
	hostPostMessage.Call(hwnd, hostWMClose, 0, 0)
	config.exited(t)
	t.Log("Configure and duplicate launch passed")

	t.Run("preview", func(t *testing.T) {
		runtime.LockOSThread()
		defer runtime.UnlockOSThread()
		setDisplayScaling()
		class, _ := windows.UTF16PtrFromString("STATIC")
		parent, _, err := hostCreateWindow.Call(8, uintptr(unsafe.Pointer(class)), 0, hostWSPopup|hostWSClipChildren, 140, 160, 240, 150, 0, 0, 0, 0)
		if parent == 0 {
			t.Fatal(err)
		}
		defer func() {
			if parent != 0 {
				hostDestroyWindow.Call(parent)
			}
		}()
		hostShowWindow.Call(parent, 5)
		hostForeground.Call(parent)
		hostUpdateWindow.Call(parent)
		preview := launchSaver(t, saver, "/p", fmt.Sprint(parent))
		child := preview.window(t, parent, "MatrixV1NativeHost")
		preview.motion(t, child)
		hostSetWindowPos.Call(parent, 0, 35, 35, 320, 180, hostSWPNoZOrder)
		preview.wait(t, "preview resize", func() bool {
			var rect hostRect
			hostGetClientRect.Call(child, uintptr(unsafe.Pointer(&rect)))
			return rect.width() == 320 && rect.height() == 180
		})
		hostDestroyWindow.Call(parent)
		parent = 0
		preview.exited(t)
		t.Log("Embedded preview animation, resize and parent teardown passed")
	})

	for _, event := range []string{"keyboard", "mouse"} {
		t.Run(event, func(t *testing.T) {
			runtime.LockOSThread()
			defer runtime.UnlockOSThread()
			setDisplayScaling()
			show := launchSaver(t, saver, "/s")
			window := show.window(t, 0, "MatrixV1NativeHost")
			var bounds hostRect
			var monitor hostMonitorInfo
			monitor.Size = uint32(unsafe.Sizeof(monitor))
			screen, _, _ := hostMonitorFromWindow.Call(window, 0)
			hostGetMonitorInfo.Call(screen, uintptr(unsafe.Pointer(&monitor)))
			hostUser32.NewProc("GetWindowRect").Call(window, uintptr(unsafe.Pointer(&bounds)))
			if bounds != monitor.Monitor || bounds.width() <= 0 {
				t.Fatalf("show bounds %+v, monitor %+v", bounds, monitor.Monitor)
			}
			hostForeground.Call(window)
			show.motion(t, window)
			// Never send simulated input to another application.
			active, _, _ := hostUser32.NewProc("GetForegroundWindow").Call()
			if active != window {
				var class [128]uint16
				_, classErr := windows.GetClassName(windows.HWND(active), &class[0], int32(len(class)))
				var pid uint32
				hostUser32.NewProc("GetWindowThreadProcessId").Call(active, uintptr(unsafe.Pointer(&pid)))
				var path [1024]uint16
				if os.Getenv("RUNNER_ENVIRONMENT") == "github-hosted" {
					if proc, err := windows.OpenProcess(windows.PROCESS_QUERY_LIMITED_INFORMATION, false, pid); err == nil {
						n := uint32(len(path))
						windows.QueryFullProcessImageName(proc, 0, &path[0], &n)
						windows.CloseHandle(proc)
					}
				}
				t.Fatalf("saver lost foreground before %s test: foreground=%#x class=%q, process=%q class error=%v", event, active, windows.UTF16ToString(class[:]), filepath.Base(windows.UTF16ToString(path[:])), classErr)
			}
			sendDesktopInput(t, event)
			show.exited(t)
			t.Logf("Full-screen animation and %s dismissal passed", event)
		})
	}
}

// Win64 INPUT has an 8-byte header and a union of up to 32 bytes. The first
// member of KEYBDINPUT is a WORD. The first member of MOUSEINPUT is a LONG.
func sendDesktopInput(t *testing.T, event string) {
	type input struct {
		Kind, Pad uint32
		Data      [8]uint32
	}
	events := []input{{Kind: 1, Data: [8]uint32{0x1b}}, {Kind: 1, Data: [8]uint32{0x1b, 2}}}
	if event == "mouse" {
		events = []input{{Data: [8]uint32{20, 10, 0, 1}}}
	}
	sent, _, err := hostUser32.NewProc("SendInput").Call(uintptr(len(events)), uintptr(unsafe.Pointer(&events[0])), unsafe.Sizeof(events[0]))
	if sent != uintptr(len(events)) {
		t.Fatalf("SendInput %s: %v", event, err)
	}
}

// Compare only a small sample inside the visible saver. Keep no screenshots.
// Looking for changing crimson pixels rejects black startup frames, window
// borders, and an uncovered desktop during WebView2 initialization.
func (s *runningSaver) motion(t *testing.T, hwnd uintptr) {
	t.Helper()
	var previous []uint32
	var next time.Time
	attempt := 0
	s.wait(t, "two moving crimson rain frames", func() bool {
		if time.Now().Before(next) {
			return false
		}
		next = time.Now().Add(200 * time.Millisecond)
		attempt++
		frame := sampleRain(t, hwnd, attempt > 6)
		count, delta := 0, 0
		for i, pixel := range frame {
			r, g, b := int(pixel>>16&255), int(pixel>>8&255), int(pixel&255)
			if r > g+25 && r > b+25 && b-g < 12 && g-b < 12 {
				count++
				if previous != nil && pixel != previous[i] {
					delta++
				}
			}
		}
		if attempt == 10 || attempt == 45 {
			nonblack := 0
			for _, v := range frame {
				if v&0xffffff != 0 {
					nonblack++
				}
			}
			active, _, _ := hostUser32.NewProc("GetForegroundWindow").Call()
			root, _, _ := hostUser32.NewProc("GetAncestor").Call(hwnd, 2)
			var class [100]uint16
			windows.GetClassName(windows.HWND(active), &class[0], int32(len(class)))
			t.Logf("Sample %d: nonblack=%d crimson=%d changed=%d foreground=%t, class=%s", attempt, nonblack, count, delta, active == root, windows.UTF16ToString(class[:]))
		}
		if count < 20 {
			return false
		}
		previous = frame
		return delta >= 10
	})
}

func sampleRain(t *testing.T, hwnd uintptr, printWindow bool) []uint32 {
	t.Helper()
	const w, h = 160, 100
	var bounds hostRect
	ok, _, err := hostUser32.NewProc("GetWindowRect").Call(hwnd, uintptr(unsafe.Pointer(&bounds)))
	if ok == 0 || bounds.width() < w || bounds.height() < h {
		t.Fatalf("cannot sample window %+v: %v", bounds, err)
	}
	x, y := bounds.Left+(bounds.width()-w)/2, bounds.Top+(bounds.height()-h)/2
	gdi := windows.NewLazySystemDLL("gdi32.dll")
	screen, _, err := hostUser32.NewProc("GetDC").Call(0)
	if screen == 0 {
		t.Fatal(err)
	}
	defer hostUser32.NewProc("ReleaseDC").Call(0, screen)
	dc, _, err := gdi.NewProc("CreateCompatibleDC").Call(screen)
	if dc == 0 {
		t.Fatal(err)
	}
	defer gdi.NewProc("DeleteDC").Call(dc)
	bmp, _, err := gdi.NewProc("CreateCompatibleBitmap").Call(screen, w, h)
	if bmp == 0 {
		t.Fatal(err)
	}
	defer gdi.NewProc("DeleteObject").Call(bmp)
	selectObject := gdi.NewProc("SelectObject")
	old, _, err := selectObject.Call(dc, bmp)
	if old == 0 {
		t.Fatal(err)
	}
	if printWindow {
		// Ask the compositor for this window when a hosted desktop is occluded.
		gdi.NewProc("SetViewportOrgEx").Call(dc, uintptr(bounds.Left-x), uintptr(bounds.Top-y), 0)
		ok, _, err = hostUser32.NewProc("PrintWindow").Call(hwnd, dc, 2) // PW_RENDERFULLCONTENT
	} else {
		ok, _, err = gdi.NewProc("BitBlt").Call(dc, 0, 0, w, h, screen, uintptr(x), uintptr(y), 0x40cc0020)
	}
	selectObject.Call(dc, old)
	if ok == 0 {
		t.Fatalf("copy rain pixels: %v", err)
	}
	// BITMAPINFOHEADER: BI_RGB, one plane, 32-bit BGRX.
	header := [11]uint32{40, w, h, 1 | 32<<16}
	pixels := make([]uint32, w*h)
	rows, _, err := gdi.NewProc("GetDIBits").Call(dc, bmp, 0, h, uintptr(unsafe.Pointer(&pixels[0])), uintptr(unsafe.Pointer(&header[0])), 0)
	if rows != h {
		t.Fatalf("read %d vertical pixels: %v", rows, err)
	}
	return pixels
}
