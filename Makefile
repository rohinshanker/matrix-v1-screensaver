FLAGS = -fobjc-arc -O2 -Wall -Wextra -Werror -mmacosx-version-min=12.0
FRAMEWORKS = -framework ScreenSaver -framework Cocoa -framework WebKit
SAVER = build/Matrix v1.saver
BIN = $(SAVER)/Contents/MacOS/MatrixV1
CHECK = build/check
INSTALLED = $(HOME)/Library/Screen Savers/Matrix v1.saver
# The slice the native checks and the measurement run: arm64, or x86_64
# through Rosetta.
ARCH ?= $(shell uname -m)
# Glyph size, glow and speed for `make measure`.
LOOK ?= 34 100 100

.PHONY: build verify check test thumbnail measure install
build:
	rm -rf "build/Matrix v1.saver"
	mkdir -p "$(SAVER)/Contents/MacOS" "$(SAVER)/Contents/Resources"
	cp Info.plist "$(SAVER)/Contents/"
	cp page/index.html page/matrix.css page/matrix.js thumbnail.tiff "$(SAVER)/Contents/Resources/"
	xcrun clang $(FLAGS) -arch arm64 -arch x86_64 -bundle src/MatrixV1View.m $(FRAMEWORKS) -o "$(BIN)"
	codesign --force --sign - --timestamp=none "$(SAVER)"
	$(MAKE) verify

verify:
	plutil -lint "$(SAVER)/Contents/Info.plist"
	lipo "$(BIN)" -verify_arch arm64
	lipo "$(BIN)" -verify_arch x86_64
	codesign --verify --strict --all-architectures --verbose=2 "$(SAVER)"

# The offscreen host that loads the built bundle.
check:
	mkdir -p build
	xcrun clang $(FLAGS) -arch arm64 -arch x86_64 -Isrc tests/CheckSaver.m $(FRAMEWORKS) -o $(CHECK)

test: build check
	node --test tests/matrix.test.js
	python3 -B tests/test_measure.py
	arch -$(ARCH) $(CHECK) "$(CURDIR)/$(SAVER)"

# Redraw thumbnail.tiff from the built saver, then rebuild to include it.
thumbnail: check
	arch -$(ARCH) $(CHECK) "$(CURDIR)/$(SAVER)" thumbnail "$(CURDIR)/build/thumbnail.png"
	sips -z 116 180 -s format tiff -s dpiWidth 144 -s dpiHeight 144 build/thumbnail.png \
	  --out thumbnail.tiff

# Keep the exact signed bundle being measured. Do not rebuild it here.
measure: check
	python3 -B tests/measure.py $(ARCH) $(CHECK) "$(CURDIR)/$(SAVER)" $(LOOK)

# Close System Settings first: it holds the old bundle open.
install: verify
	@if [ -e "$(INSTALLED)" ] && pgrep -xq "System Settings"; then \
	  echo "Close System Settings before replacing the installed saver"; exit 1; fi
	rm -rf "$(HOME)/Library/Screen Savers/Matrix v1.saver"
	ditto "$(SAVER)" "$(INSTALLED)"
	codesign --verify --strict --all-architectures "$(INSTALLED)"
	diff -qr "$(SAVER)" "$(INSTALLED)"
