package main

import (
	_ "embed"
	"encoding/json"
	"errors"
	"html/template"
	"strings"

	"github.com/rohinshanker/matrix-v1-screensaver/page"
)

//go:embed settings.html
var settingsHTML string

var options = template.Must(template.New("settings").Parse(settingsHTML))

// Both WebView2 documents are self-contained. Only the compiled-in renderer
// is inserted as code. The settings and the inner preview are passed as data.
var rain = `<!DOCTYPE html><html lang="en"><meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'">
<title>Matrix v1</title><style>` + page.Style + `body{cursor:none}</style>
<canvas id="matrix" role="img" aria-label="Digital rain"></canvas>
<script>window.matrixSettings=__SETTINGS__;
` + page.Script + `</script></html>`

func document(mode Mode, settings Settings, colour string) (string, error) {
	if mode == Configure {
		var buf strings.Builder
		err := options.Execute(&buf, struct {
			Initial, Defaults Settings
			Rain              string
			ColourIDs, Hexes  []string
		}{settings, defaultSettings(), rain, colourIDs, colourHexes})
		return buf.String(), err
	}
	// The payload contains only JSON primitives and string slices.
	data, _ := json.Marshal(struct {
		Settings
		Colour  string `json:"colour"`
		Preview bool   `json:"preview"`
	}{settings, colour, mode == Preview})
	return strings.Replace(rain, "__SETTINGS__", string(data), 1), nil
}

// Only the top-level, locally generated settings document can save changes.
// The saver and preview never accept commands from their embedded pages.
func settingsAction(mode Mode, origin, message string, save func(Settings) error) error {
	if mode != Configure || origin != "about:blank" {
		return errors.New("unexpected settings source")
	}
	if message == "cancel" {
		return nil
	}
	raw, ok := strings.CutPrefix(message, "save:")
	if !ok || len(raw) > 4096 {
		return errors.New("invalid settings request")
	}
	settings, err := decodeSettings([]byte(raw))
	if err != nil {
		return err
	}
	return save(settings)
}
