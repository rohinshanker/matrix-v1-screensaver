package main

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"github.com/rohinshanker/matrix-v1-screensaver/page"
)

func TestDocuments(t *testing.T) {
	settings := defaultSettings()
	for _, test := range []struct {
		mode Mode
		name string
	}{
		{Configure, "settings"}, {Preview, "preview"}, {Show, "show"},
	} {
		t.Run(test.name, func(t *testing.T) {
			html, err := document(test.mode, settings, "#59c8ff")
			if err != nil {
				t.Fatal(err)
			}
			if len(html) > 1<<20 || strings.Contains(html, "ZgotmplZ") || !strings.Contains(html, "default-src 'none'") {
				t.Fatal("invalid or oversized WebView2 document")
			}
			if test.mode == Configure {
				if !strings.Contains(html, `"sameColour":false`) || !strings.Contains(html, `"katakana"`) || strings.Count(html, "</script>") != 1 {
					t.Fatal("invalid initial values or unescaped inner markup")
				}
			} else {
				if !strings.Contains(html, page.Script) || !strings.Contains(html, page.Style) {
					t.Fatal("renderer differs from bundled assets")
				}
				_, tail, found := strings.Cut(html, "window.matrixSettings=")
				raw, _, _ := strings.Cut(tail, ";")
				var got struct {
					Settings
					Colour  string
					Preview bool
				}
				if !found || json.Unmarshal([]byte(raw), &got) != nil || got.Colour != "#59c8ff" || got.Preview != (test.mode == Preview) || !reflect.DeepEqual(got.Settings, settings) {
					t.Fatalf("settings lost: %s", raw)
				}
			}
			// Optional exports let Playwright exercise the exact generated pages.
			if dir := os.Getenv("MATRIX_WINDOWS_HTML"); dir != "" {
				if err := os.WriteFile(filepath.Join(dir, test.name+".html"), []byte(html), 0600); err != nil {
					t.Fatal(err)
				}
			}
		})
	}
}

func TestSettingsAction(t *testing.T) {
	var stored []Settings
	rejected := errors.New("save failed")
	save := func(s Settings) error {
		if s.Size == 55 {
			return rejected
		}
		stored = append(stored, s)
		return nil
	}
	for _, test := range []struct {
		mode        Mode
		origin, msg string
	}{
		{Show, "about:blank", "save:{}"},
		{Preview, "about:blank", "save:{}"},
		{Configure, "https://example.com", "save:{}"},
		{Configure, "about:blank", "wrong"},
		{Configure, "about:blank", "save:{"},
		{Configure, "about:blank", "save:" + strings.Repeat(" ", 4097) + "{}"},
	} {
		if settingsAction(test.mode, test.origin, test.msg, save) == nil {
			t.Fatalf("accepted invalid message %q", test.msg)
		}
	}
	if err := settingsAction(Configure, "about:blank", "cancel", save); err != nil {
		t.Fatal(err)
	}
	if err := settingsAction(Configure, "about:blank", `save:{"size":55}`, save); !errors.Is(err, rejected) {
		t.Fatal(err)
	}
	if err := settingsAction(Configure, "about:blank", `save:{"size":42,"mirror":false,"sameColour":true,"colours":["ice"],"scripts":["hebrew"]}`, save); err != nil {
		t.Fatal(err)
	}
	want := Settings{Size: 42, Glow: 100, Speed: 100, SameColour: true, Colours: []string{"ice"}, Scripts: []string{"hebrew"}}
	if len(stored) != 1 || !reflect.DeepEqual(stored[0], want) {
		t.Fatalf("saved %+v", stored)
	}
}
