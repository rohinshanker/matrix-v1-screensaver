package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math/rand"
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

type Mode int

const (
	Configure Mode = iota
	Preview
	Show
)

type Command struct {
	Mode   Mode
	Parent uintptr
}

// parseCommand accepts screen saver arguments without the executable name.
// Invalid preview handles must never fall through to a full-screen showing.
func parseCommand(args []string) (Command, error) {
	if len(args) == 0 {
		return Command{Mode: Configure}, nil
	}
	if len(args) > 2 {
		return Command{}, errors.New("too many screen saver arguments")
	}
	flag := strings.ToLower(strings.TrimSpace(args[0]))
	if len(flag) < 2 || (flag[0] != '/' && flag[0] != '-') {
		return Command{}, errors.New("expected /s, /p or /c")
	}
	flag = flag[1:]
	name, handle, colon := strings.Cut(flag, ":")
	if len(args) == 2 {
		if colon {
			return Command{}, errors.New("handle supplied twice")
		}
		handle = strings.TrimSpace(args[1])
	}
	var mode Mode
	switch name {
	case "s":
		if colon || len(args) != 1 {
			return Command{}, errors.New("/s does not accept a handle")
		}
		return Command{Mode: Show}, nil
	case "p":
		mode = Preview
	case "c":
		mode = Configure
		if !colon && len(args) == 1 {
			return Command{Mode: mode}, nil
		}
	default:
		return Command{}, fmt.Errorf("unknown screen saver switch %q", name)
	}
	// Decimal is the Windows convention. Accept explicit hexadecimal too,
	// without interpreting a decimal handle with leading zeroes as octal.
	base := 10
	if strings.HasPrefix(strings.ToLower(handle), "0x") {
		base, handle = 16, handle[2:]
	}
	if handle == "" || strings.HasPrefix(handle, "+") || strings.HasPrefix(handle, "-") {
		return Command{}, errors.New("missing or invalid window handle")
	}
	n, err := strconv.ParseUint(handle, base, strconv.IntSize)
	if err != nil || (n == 0 && mode == Preview) {
		return Command{}, errors.New("window handle must be a pointer-sized unsigned integer (nonzero for preview)")
	}
	return Command{Mode: mode, Parent: uintptr(n)}, nil
}

type Settings struct {
	Size       int      `json:"size"`
	Glow       int      `json:"glow"`
	Speed      int      `json:"speed"`
	Mirror     bool     `json:"mirror"`
	SameColour bool     `json:"sameColour"`
	Scripts    []string `json:"scripts"`
	Colours    []string `json:"colours"`
}

var scriptIDs = []string{"latin", "digits", "katakana", "cyrillic", "greek", "kanji", "hangul", "devanagari", "hebrew"}
var colourIDs = []string{"green", "amber", "ice", "crimson", "violet", "pink"}
var colourHexes = []string{"#00ff00", "#ffb000", "#59c8ff", "#ff3030", "#b06cff", "#ff4fa3"}

func defaultSettings() Settings {
	return Settings{
		Size: 8, Glow: 100, Speed: 100, Mirror: true,
		Scripts: append([]string(nil), scriptIDs...), Colours: []string{"green"},
	}
}

// decodeSettings applies defaults for omitted fields, but rejects malformed,
// unknown or invalid fields instead of silently saving a damaged preference.
func decodeSettings(data []byte) (Settings, error) {
	settings := defaultSettings()
	decoder := json.NewDecoder(bytes.NewReader(data))
	token, err := decoder.Token()
	if err != nil || token != json.Delim('{') {
		return Settings{}, errors.New("settings must be a JSON object")
	}
	fields := map[string]any{
		"size": &settings.Size, "glow": &settings.Glow, "speed": &settings.Speed,
		"mirror": &settings.Mirror, "sameColour": &settings.SameColour,
		"scripts": &settings.Scripts, "colours": &settings.Colours,
	}
	seen := make(map[string]bool)
	for decoder.More() {
		keyToken, err := decoder.Token()
		if err != nil {
			return Settings{}, err
		}
		key, ok := keyToken.(string)
		if !ok || fields[key] == nil || seen[key] {
			return Settings{}, fmt.Errorf("unknown or repeated settings field %q", keyToken)
		}
		seen[key] = true
		var raw json.RawMessage
		if err := decoder.Decode(&raw); err != nil {
			return Settings{}, err
		}
		if bytes.Equal(raw, []byte("null")) {
			return Settings{}, fmt.Errorf("settings field %q cannot be null", key)
		}
		// Decode supplied lists into fresh storage. In particular, JSON null
		// elements must not retain values from the default list's backing array.
		switch key {
		case "scripts":
			settings.Scripts = nil
		case "colours":
			settings.Colours = nil
		}
		if err := json.Unmarshal(raw, fields[key]); err != nil {
			return Settings{}, fmt.Errorf("settings field %q: %w", key, err)
		}
	}
	if _, err := decoder.Token(); err != nil {
		return Settings{}, err
	}
	if _, err := decoder.Token(); err != io.EOF {
		return Settings{}, errors.New("unexpected content after settings object")
	}
	return validateSettings(settings)
}

func validateSettings(settings Settings) (Settings, error) {
	for _, value := range []struct {
		name               string
		n, low, high, step int
	}{
		{"size", settings.Size, 8, 56, 1},
		{"glow", settings.Glow, 0, 150, 5},
		{"speed", settings.Speed, 25, 300, 25},
	} {
		if value.n < value.low || value.n > value.high || value.n%value.step != 0 {
			return Settings{}, fmt.Errorf("%s must be between %d and %d in steps of %d", value.name, value.low, value.high, value.step)
		}
	}
	var err error
	settings.Scripts, err = canonicalSelection(settings.Scripts, scriptIDs)
	if err != nil {
		return Settings{}, fmt.Errorf("scripts: %w", err)
	}
	settings.Colours, err = canonicalSelection(settings.Colours, colourIDs)
	if err != nil {
		return Settings{}, fmt.Errorf("colours: %w", err)
	}
	return settings, nil
}

func canonicalSelection(selected []string, allowed []string) ([]string, error) {
	if len(selected) == 0 {
		return nil, errors.New("choose at least one entry")
	}
	set := make(map[string]bool)
	for _, id := range selected {
		set[id] = true
	}
	var result []string
	for _, id := range allowed {
		if set[id] {
			result = append(result, id)
			delete(set, id)
		}
	}
	if len(set) != 0 {
		return nil, errors.New("selection contains an unknown ID")
	}
	return result, nil
}

func settingsPath() (string, error) {
	dir, err := os.UserConfigDir()
	if err != nil {
		return "", fmt.Errorf("locate user settings: %w", err)
	}
	return filepath.Join(dir, "Matrix v1", "settings.json"), nil
}

func loadSettings() (Settings, error) {
	path, err := settingsPath()
	if err != nil {
		return Settings{}, err
	}
	return loadSettingsFile(path)
}

const maxSettingsBytes = 64 * 1024

func loadSettingsFile(path string) (Settings, error) {
	file, err := os.Open(path)
	if errors.Is(err, os.ErrNotExist) {
		return defaultSettings(), nil
	}
	if err != nil {
		return Settings{}, fmt.Errorf("open settings: %w", err)
	}
	defer file.Close()
	data, err := io.ReadAll(io.LimitReader(file, maxSettingsBytes+1))
	if err != nil {
		return Settings{}, fmt.Errorf("read settings: %w", err)
	}
	if len(data) > maxSettingsBytes {
		return Settings{}, errors.New("settings file exceeds 64 KiB")
	}
	settings, err := decodeSettings(data)
	if err != nil {
		return Settings{}, fmt.Errorf("decode settings: %w", err)
	}
	return settings, nil
}

func saveSettings(settings Settings) error {
	path, err := settingsPath()
	if err != nil {
		return err
	}
	return saveSettingsFile(path, settings)
}

func saveSettingsFile(path string, settings Settings) error {
	settings, err := validateSettings(settings)
	if err != nil {
		return err
	}
	// Settings contains only concrete JSON primitive types, so encoding cannot fail.
	data, _ := json.MarshalIndent(settings, "", "  ")
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		return fmt.Errorf("create settings directory: %w", err)
	}
	return writeSettingsAtomically(path, append(data, '\n'), os.CreateTemp, os.Rename, os.Remove)
}

type settingsTempFile interface {
	io.Writer
	Sync() error
	Close() error
	Name() string
}

// Keep the temporary file beside its destination, flush and close it before
// replacement, and remove it on every failed save. The old file stays intact.
func writeSettingsAtomically(path string, data []byte,
	create func(string, string) (*os.File, error), rename func(string, string) error,
	remove func(string) error) error {
	file, err := create(filepath.Dir(path), ".settings-*.tmp")
	if err != nil {
		return fmt.Errorf("create temporary settings: %w", err)
	}
	defer remove(file.Name())
	if err := flushSettings(file, data); err != nil {
		return err
	}
	if err := rename(file.Name(), path); err != nil {
		return fmt.Errorf("replace settings: %w", err)
	}
	return nil
}

func flushSettings(file settingsTempFile, data []byte) error {
	n, err := file.Write(data)
	if err == nil && n != len(data) {
		err = io.ErrShortWrite
	}
	if err == nil {
		err = file.Sync()
	}
	closeErr := file.Close()
	if err != nil {
		return fmt.Errorf("write settings: %w", err)
	}
	if closeErr != nil {
		return fmt.Errorf("close settings: %w", closeErr)
	}
	return nil
}

// displayColours chooses without replacement in each round, so display counts
// per selected colour differ by at most one, even with more screens than colours.
func displayColours(settings Settings, count int) []string {
	if count <= 0 {
		return nil
	}
	choices, err := canonicalSelection(settings.Colours, colourIDs)
	if err != nil {
		choices = defaultSettings().Colours
	}
	hexes := make([]string, len(choices))
	for i, id := range choices {
		for j, known := range colourIDs {
			if id == known {
				hexes[i] = colourHexes[j]
			}
		}
	}
	result := make([]string, count)
	if settings.SameColour {
		colour := hexes[rand.Intn(len(hexes))]
		for i := range result {
			result[i] = colour
		}
		return result
	}
	for i := range result {
		if i%len(hexes) == 0 {
			rand.Shuffle(len(hexes), func(a, b int) { hexes[a], hexes[b] = hexes[b], hexes[a] })
		}
		result[i] = hexes[i%len(hexes)]
	}
	return result
}
