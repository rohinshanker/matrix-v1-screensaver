package main

import (
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"reflect"
	"runtime"
	"strconv"
	"strings"
	"testing"
)

func TestParseCommand(t *testing.T) {
	for _, tc := range []struct {
		args []string
		want Command
	}{
		{nil, Command{Mode: Configure}},
		{[]string{"/c"}, Command{Mode: Configure}},
		{[]string{"-C"}, Command{Mode: Configure}},
		{[]string{"/c:0"}, Command{Mode: Configure}},
		{[]string{"/S"}, Command{Mode: Show}},
		{[]string{" -s "}, Command{Mode: Show}},
		{[]string{"/p", "12345"}, Command{Mode: Preview, Parent: 12345}},
		{[]string{"/P:12345"}, Command{Mode: Preview, Parent: 12345}},
		{[]string{"-p", "00123"}, Command{Mode: Preview, Parent: 123}},
		{[]string{"/c:123"}, Command{Mode: Configure, Parent: 123}},
		{[]string{"-C", " 123 "}, Command{Mode: Configure, Parent: 123}},
		{[]string{"/p:0xABC"}, Command{Mode: Preview, Parent: 0xabc}},
	} {
		t.Run(strings.Join(tc.args, "_"), func(t *testing.T) {
			got, err := parseCommand(tc.args)
			if err != nil || got != tc.want {
				t.Fatalf("parseCommand(%q) = %+v, %v; want %+v", tc.args, got, err, tc.want)
			}
		})
	}
	for _, args := range [][]string{
		{""}, {"/"}, {"s"}, {"--s"}, {"/x"}, {"/p"}, {"/p:"}, {"/c:"},
		{"/p", ""}, {"/p", "0"}, {"/p:0x0"}, {"/p:-1"}, {"/p:+1"},
		{"/p:0x"}, {"/p:no"}, {"/c:no"}, {"/p:1:2"}, {"/p:12", "13"},
		{"/s:1"}, {"/s", "1"}, {"/s", "1", "2"}, {"/p:18446744073709551616"},
	} {
		if _, err := parseCommand(args); err == nil {
			t.Errorf("parseCommand(%q) accepted invalid input", args)
		}
	}
	if strconv.IntSize == 64 {
		for _, handle := range []string{"4294967296", "18446744073709551615", "0xffffffffffffffff"} {
			got, err := parseCommand([]string{"/p", handle})
			if err != nil || uint64(got.Parent) < 1<<32 {
				t.Errorf("64-bit handle %q truncated: %+v, %v", handle, got, err)
			}
		}
	} else if _, err := parseCommand([]string{"/p:4294967296"}); err == nil {
		t.Error("32-bit host accepted overflowing handle")
	}
}

func TestSettingsDefaultsAndRoundTrip(t *testing.T) {
	want := Settings{Size: 8, Glow: 100, Speed: 100, Mirror: true,
		Scripts: []string{"latin", "digits", "katakana", "cyrillic", "greek", "kanji", "hangul", "devanagari", "hebrew"},
		Colours: []string{"green"}}
	got := defaultSettings()
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("defaults = %+v, want %+v", got, want)
	}
	got.Scripts[0], got.Colours[0] = "modified", "modified"
	if !reflect.DeepEqual(defaultSettings(), want) {
		t.Fatal("defaults share mutable slices")
	}
	for _, input := range []Settings{want, {Size: 56, Glow: 150, Speed: 300,
		SameColour: true, Scripts: append([]string(nil), scriptIDs...), Colours: append([]string(nil), colourIDs...)},
		{Size: 8, Glow: 0, Speed: 25, Scripts: []string{"latin"}, Colours: []string{"violet"}}} {
		data, err := json.Marshal(input)
		if err != nil {
			t.Fatal(err)
		}
		got, err := decodeSettings(data)
		if err != nil || !reflect.DeepEqual(got, input) {
			t.Fatalf("round trip = %+v, %v; want %+v", got, err, input)
		}
	}
	got, err := decodeSettings([]byte(`{}`))
	if err != nil || !reflect.DeepEqual(got, want) {
		t.Fatalf("empty object = %+v, %v", got, err)
	}
	got, err = decodeSettings([]byte(`{"scripts":["hebrew","latin","latin"],"colours":["violet","green","green"],"mirror":false}`))
	if err != nil || !reflect.DeepEqual(got.Scripts, []string{"latin", "hebrew"}) ||
		!reflect.DeepEqual(got.Colours, []string{"green", "violet"}) || got.Mirror {
		t.Fatalf("canonical selections = %+v, %v", got, err)
	}
}

func TestDecodeInvalidSettings(t *testing.T) {
	for _, data := range []string{
		``, `null`, `[]`, `true`, `1`, `"x"`, `{`, `{]`, `{"size"`, `{"size":`, `{"\uZZZZ":8}`,
		`{"size":8`, `{"size":8,`, `{"size":8} {}`, `{} rubbish`,
		`{"unknown":1}`, `{"Size":8}`, `{"size":8,"size":9}`, `{"size":null}`,
		`{"size":7}`, `{"size":57}`, `{"size":8.5}`, `{"size":"8"}`, `{"size":true}`,
		`{"glow":-5}`, `{"glow":155}`, `{"glow":3}`, `{"speed":0}`, `{"speed":325}`, `{"speed":30}`,
		`{"scripts":[]}`, `{"scripts":null}`, `{"scripts":["unknown"]}`, `{"scripts":[1]}`,
		`{"scripts":[null]}`, `{"colours":[]}`, `{"colours":["#00ff00"]}`,
		`{"mirror":0}`, `{"sameColour":"true"}`, `{"sameColour":null}`,
	} {
		t.Run(data, func(t *testing.T) {
			if _, err := decodeSettings([]byte(data)); err == nil {
				t.Errorf("accepted %q", data)
			}
		})
	}
}

func writeTestFile(t *testing.T, path string, data []byte) {
	t.Helper()
	if err := os.WriteFile(path, data, 0600); err != nil {
		t.Fatal(err)
	}
}

func TestSettingsFiles(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "nested", "settings.json")
	settings, err := loadSettingsFile(path)
	if err != nil || !reflect.DeepEqual(settings, defaultSettings()) {
		t.Fatalf("absent settings = %+v, %v", settings, err)
	}
	for _, size := range []int{8, 56} {
		settings.Size = size
		if err := saveSettingsFile(path, settings); err != nil {
			t.Fatal(err)
		}
		got, err := loadSettingsFile(path)
		if err != nil || !reflect.DeepEqual(got, settings) {
			t.Fatalf("saved settings = %+v, %v", got, err)
		}
	}
	files, err := os.ReadDir(filepath.Dir(path))
	if err != nil || len(files) != 1 || files[0].Name() != "settings.json" {
		t.Fatalf("temporary files leaked: %v, %v", files, err)
	}
	before, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	settings.Size = 0
	if err := saveSettingsFile(path, settings); err == nil {
		t.Fatal("saved invalid settings")
	}
	after, err := os.ReadFile(path)
	if err != nil || string(before) != string(after) {
		t.Fatal("invalid save damaged previous file")
	}
	writeTestFile(t, path, []byte(`{"size":`))
	if _, err := loadSettingsFile(path); err == nil {
		t.Fatal("corrupt file silently defaulted")
	}
	writeTestFile(t, path, []byte(strings.Repeat(" ", maxSettingsBytes+1)))
	if _, err := loadSettingsFile(path); err == nil {
		t.Fatal("accepted oversized settings")
	}
	if _, err := loadSettingsFile(dir); err == nil {
		t.Fatal("read directory as settings")
	}
	blocker := filepath.Join(dir, "file")
	writeTestFile(t, blocker, nil)
	if _, err := loadSettingsFile("\x00"); err == nil {
		t.Fatal("ignored open error")
	}
	if err := saveSettingsFile(filepath.Join(blocker, "settings.json"), defaultSettings()); err == nil {
		t.Fatal("ignored mkdir error")
	}
	if err := saveSettingsFile(dir, defaultSettings()); err == nil {
		t.Fatal("replaced directory with settings file")
	}
}

func TestUserSettingsPath(t *testing.T) {
	// Isolate all preference writes to the test process's temporary profile.
	dir := t.TempDir()
	switch runtime.GOOS {
	case "windows":
		t.Setenv("AppData", dir)
	case "darwin":
		t.Setenv("HOME", dir)
	default:
		t.Setenv("XDG_CONFIG_HOME", dir)
		t.Setenv("HOME", dir)
	}
	base, err := os.UserConfigDir()
	if err != nil {
		t.Fatal(err)
	}
	path, err := settingsPath()
	if err != nil || path != filepath.Join(base, "Matrix v1", "settings.json") {
		t.Fatalf("settings path = %q, %v", path, err)
	}
	if err := saveSettings(defaultSettings()); err != nil {
		t.Fatal(err)
	}
	if got, err := loadSettings(); err != nil || !reflect.DeepEqual(got, defaultSettings()) {
		t.Fatalf("loadSettings = %+v, %v", got, err)
	}
	if runtime.GOOS == "windows" {
		t.Setenv("AppData", "")
	} else {
		t.Setenv("HOME", "")
		t.Setenv("XDG_CONFIG_HOME", "")
	}
	if _, err := loadSettings(); err == nil {
		t.Fatal("ignored unavailable user config directory")
	}
	if err := saveSettings(defaultSettings()); err == nil {
		t.Fatal("saved without user config directory")
	}
}

type failingTempFile struct {
	writeErr, syncErr, closeErr error
	short, closed               bool
}

func (file *failingTempFile) Write(data []byte) (int, error) {
	if file.short {
		return 0, nil
	}
	return len(data), file.writeErr
}
func (file *failingTempFile) Sync() error  { return file.syncErr }
func (file *failingTempFile) Close() error { file.closed = true; return file.closeErr }
func (file *failingTempFile) Name() string { return "test.tmp" }

func TestAtomicWriteFailures(t *testing.T) {
	wantErr := errors.New("simulated filesystem failure")
	for _, file := range []*failingTempFile{
		{writeErr: wantErr}, {syncErr: wantErr}, {closeErr: wantErr}, {short: true},
	} {
		err := flushSettings(file, []byte("test"))
		if err == nil || !file.closed {
			t.Fatalf("flush = %v, closed %v", err, file.closed)
		}
		if file.short && !errors.Is(err, io.ErrShortWrite) {
			t.Fatalf("short write = %v", err)
		}
	}
	path := filepath.Join(t.TempDir(), "settings.json")
	writeTestFile(t, path, []byte("old"))
	createFail := func(string, string) (*os.File, error) { return nil, wantErr }
	if err := writeSettingsAtomically(path, nil, createFail, os.Rename, os.Remove); !errors.Is(err, wantErr) {
		t.Fatalf("create failure = %v", err)
	}
	closedCreate := func(dir string, pattern string) (*os.File, error) {
		file, err := os.CreateTemp(dir, pattern)
		if err == nil {
			file.Close()
		}
		return file, err
	}
	if err := writeSettingsAtomically(path, []byte("new"), closedCreate, os.Rename, os.Remove); err == nil {
		t.Fatal("ignored temporary write failure")
	}
	badRename := func(string, string) error { return wantErr }
	if err := writeSettingsAtomically(path, []byte("new"), os.CreateTemp, badRename, os.Remove); !errors.Is(err, wantErr) {
		t.Fatalf("rename failure = %v", err)
	}
	files, err := os.ReadDir(filepath.Dir(path))
	if err != nil || len(files) != 1 {
		t.Fatalf("failed save leaked temporary files: %v, %v", files, err)
	}
	data, err := os.ReadFile(path)
	if err != nil || string(data) != "old" {
		t.Fatal("failed save damaged old settings")
	}
}

func TestDisplayColours(t *testing.T) {
	settings := defaultSettings()
	settings.Colours = append([]string(nil), colourIDs...)
	before := append([]string(nil), settings.Colours...)
	for _, count := range []int{-1, 0, 1, 2, 5, 6, 17, 102} {
		for attempt := 0; attempt < 20; attempt++ {
			got := displayColours(settings, count)
			if count <= 0 {
				if got != nil {
					t.Fatal("nonpositive display count allocated colours")
				}
				continue
			}
			if len(got) != count {
				t.Fatalf("got %d colours, want %d", len(got), count)
			}
			counts := make(map[string]int)
			for i, hex := range got {
				known := false
				for _, expected := range colourHexes {
					known = known || hex == expected
				}
				if !known {
					t.Fatalf("unknown hex %q", hex)
				}
				counts[hex]++
				if i%len(colourIDs) == len(colourIDs)-1 {
					for _, n := range counts {
						if n != (i+1)/len(colourIDs) {
							t.Fatal("colour repeated before round complete")
						}
					}
					if len(counts) != len(colourIDs) {
						t.Fatal("round omitted colour")
					}
				}
			}
			for _, hex := range colourHexes {
				if n := len(colourIDs); counts[hex] < count/n || counts[hex] > (count+n-1)/n {
					t.Fatal("unbalanced colours")
				}
			}
		}
	}
	if !reflect.DeepEqual(settings.Colours, before) {
		t.Fatal("selection mutated caller's colours")
	}
	settings.SameColour = true
	for i := 0; i < 20; i++ {
		got := displayColours(settings, 17)
		for _, hex := range got {
			if hex != got[0] {
				t.Fatal("sameColour produced different colours")
			}
		}
	}
	settings.SameColour = false
	for _, invalid := range [][]string{nil, {}, {"unknown"}} {
		settings.Colours = invalid
		for _, hex := range displayColours(settings, 3) {
			if hex != "#00ff00" {
				t.Fatal("invalid settings did not use green fallback")
			}
		}
	}
	settings.Colours = []string{"violet", "violet", "ice"}
	for _, hex := range displayColours(settings, 12) {
		if hex != "#b06cff" && hex != "#59c8ff" {
			t.Fatal("unselected colour used")
		}
	}
}
