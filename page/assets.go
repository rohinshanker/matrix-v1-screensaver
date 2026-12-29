// Package page embeds the same offline renderer used by the macOS saver.
package page

import _ "embed"

//go:embed matrix.js
var Script string

//go:embed matrix.css
var Style string
