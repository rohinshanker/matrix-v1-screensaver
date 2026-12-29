//go:build windows

package main

import (
	"testing"
	"unsafe"
)

// Both supported architectures use Win64 structure layouts. Compile-time
// assertions catch ABI mistakes even during a cross-compilation on macOS.
var (
	_ [80 - unsafe.Sizeof(hostWindowClass{})]byte
	_ [unsafe.Sizeof(hostWindowClass{}) - 80]byte
	_ [48 - unsafe.Sizeof(hostMessage{})]byte
	_ [unsafe.Sizeof(hostMessage{}) - 48]byte
	_ [40 - unsafe.Sizeof(hostMonitorInfo{})]byte
	_ [unsafe.Sizeof(hostMonitorInfo{}) - 40]byte
)

func TestHostWindowsABILayout(t *testing.T) {
	if unsafe.Offsetof(hostWindowClass{}.Instance) != 24 || unsafe.Offsetof(hostWindowClass{}.ClassName) != 64 {
		t.Fatal("WNDCLASSEXW field layout does not match Win64")
	}
	if unsafe.Offsetof(hostMessage{}.WParam) != 16 || unsafe.Offsetof(hostMessage{}.X) != 36 {
		t.Fatal("MSG field layout does not match Win64")
	}
	if unsafe.Offsetof(hostMonitorInfo{}.Monitor) != 4 || unsafe.Offsetof(hostMonitorInfo{}.Flags) != 36 {
		t.Fatal("MONITORINFO field layout does not match Win64")
	}
}
