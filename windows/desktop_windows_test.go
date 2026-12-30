package main

import (
	"archive/zip"
	"context"
	"debug/pe"
	"errors"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"testing"
	"time"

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
