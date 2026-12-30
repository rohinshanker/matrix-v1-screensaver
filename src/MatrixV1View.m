// Native host for the Matrix v1 digital rain page, and its options sheet.
#import "MatrixV1View.h"

#import <WebKit/WebKit.h>
#import <os/log.h>
#import <unistd.h>

static NSString *const kModule = @"local.matrix-v1.screensaver";
static NSString *const kScreenUnlocked = @"com.apple.screenIsUnlocked";
static const NSTimeInterval kStartGrace = 4;
static const NSTimeInterval kInputCheckInterval = 2;
// The page moves every drop one row per frame: ten rows a second at 100%.
static const double kRowsPerSecond = 10;

static os_log_t Log(void) {
  static os_log_t log;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ log = os_log_create(kModule.UTF8String, "lifecycle"); });
  return log;
}

/// Every copy in this process. Held weakly, so the list never keeps one alive.
static NSHashTable<MatrixV1View *> *Copies(void) {
  static NSHashTable<MatrixV1View *> *copies;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ copies = [NSHashTable weakObjectsHashTable]; });
  return copies;
}

/// A stored number moved onto the nearest step inside [low, high].
static NSNumber *Stepped(id stored, NSNumber *fallback, double low, double high, double step) {
  double value = [stored isKindOfClass:NSNumber.class] ? [stored doubleValue] : NAN;
  if (isnan(value)) return fallback;
  return @((NSInteger)fmin(high, fmax(low, round(value / step) * step)));
}

/// Known names in canonical menu order, without duplicates.
static NSArray<NSString *> *KnownNames(id list, NSArray<NSString *> *names) {
  NSMutableArray<NSString *> *known = [NSMutableArray array];
  if ([list isKindOfClass:NSArray.class]) {
    for (NSString *name in names) if ([list containsObject:name]) [known addObject:name];
  }
  return known;
}

/// Whether two display numbers match. Nil is a copy that is on no display.
static BOOL SameDisplay(NSNumber *a, NSNumber *b) {
  return a == b || [a isEqual:b];
}

static NSColor *ColourFromHex(NSString *hex) {
  unsigned int rgb = 0;
  [[NSScanner scannerWithString:[hex substringFromIndex:1]] scanHexInt:&rgb];
  return [NSColor colorWithSRGBRed:((rgb >> 16) & 0xFF) / 255.0
                             green:((rgb >> 8) & 0xFF) / 255.0
                              blue:(rgb & 0xFF) / 255.0
                             alpha:1];
}

#pragma mark - Options sheet

/// The sheet behind the Options button in Screen Saver settings.
@interface MatrixV1Options : NSObject
- (instancetype)initWithDefaults:(NSUserDefaults *)defaults;
@property(nonatomic, readonly) NSWindow *window;
@end

@implementation MatrixV1Options {
  NSUserDefaults *_defaults;
  NSDictionary<NSString *, NSSlider *> *_sliders;
  NSDictionary<NSString *, NSTextField *> *_values;
  NSDictionary<NSString *, NSButton *> *_colours;
  NSDictionary<NSString *, NSButton *> *_characters;
  NSDictionary<NSString *, NSButton *> *_switches;  // the on/off settings, by key
}

- (instancetype)initWithDefaults:(NSUserDefaults *)defaults {
  self = [super init];
  if (self) {
    _defaults = defaults;
    [self build];
    [self show:[MatrixV1View matrixSettingsFromDefaults:defaults]];
  }
  return self;
}

static NSArray<NSString *> *Chosen(NSArray<NSString *> *names,
                                  NSDictionary<NSString *, NSButton *> *boxes) {
  NSMutableArray<NSString *> *chosen = [NSMutableArray array];
  for (NSString *name in names) {
    if (boxes[name].state == NSControlStateValueOn) [chosen addObject:name];
  }
  return chosen;
}

static void ShowChosen(NSDictionary<NSString *, NSButton *> *boxes, NSArray<NSString *> *names) {
  for (NSString *name in boxes) {
    boxes[name].state =
        [names containsObject:name] ? NSControlStateValueOn : NSControlStateValueOff;
  }
}

static NSTextField *Label(NSString *text) {
  return [NSTextField labelWithString:text];
}

- (NSButton *)buttonTitled:(NSString *)title action:(SEL)action key:(NSString *)key {
  NSButton *button = [NSButton buttonWithTitle:title target:self action:action];
  button.identifier = title;
  button.keyEquivalent = key;
  return button;
}

- (void)build {
  NSMutableArray<NSArray<NSView *> *> *rows = [NSMutableArray array];

  // Key, title, lowest, highest, step.
  NSArray<NSArray *> *ranges = @[
    @[MatrixV1GlyphSizeKey, @"Glyph size", @8, @56, @1],
    @[MatrixV1GlowKey, @"Glow", @0, @150, @5],
    @[MatrixV1SpeedKey, @"Speed", @25, @300, @25],
  ];
  NSMutableDictionary<NSString *, NSSlider *> *sliders = [NSMutableDictionary dictionary];
  NSMutableDictionary<NSString *, NSTextField *> *values = [NSMutableDictionary dictionary];
  for (NSArray *range in ranges) {
    NSString *key = range[0];
    NSSlider *slider = [NSSlider sliderWithValue:[range[2] doubleValue]
                                        minValue:[range[2] doubleValue]
                                        maxValue:[range[3] doubleValue]
                                          target:self
                                          action:@selector(sliderMoved:)];
    slider.identifier = key;
    slider.tag = [range[4] integerValue];
    slider.continuous = YES;
    [slider.widthAnchor constraintGreaterThanOrEqualToConstant:240].active = YES;
    NSTextField *value = Label(@"");
    value.identifier = [key stringByAppendingString:@"Value"];
    value.font = [NSFont monospacedDigitSystemFontOfSize:NSFont.systemFontSize
                                                  weight:NSFontWeightRegular];
    [value.widthAnchor constraintEqualToConstant:52].active = YES;
    sliders[key] = slider;
    values[key] = value;
    [rows addObject:@[Label([range[1] stringByAppendingString:@":"]), slider, value]];
  }
  _sliders = sliders;
  _values = values;

  NSMutableDictionary<NSString *, NSButton *> *colours = [NSMutableDictionary dictionary];
  NSStackView *list = [NSStackView stackViewWithViews:@[]];
  list.orientation = NSUserInterfaceLayoutOrientationVertical;
  list.alignment = NSLayoutAttributeLeading;
  list.spacing = 6;
  for (NSString *name in [MatrixV1View matrixColourNames]) {
    NSButton *box = [NSButton checkboxWithTitle:[MatrixV1View matrixTitleForColour:name]
                                         target:self
                                         action:@selector(selectionToggled:)];
    box.identifier = [@"Colour-" stringByAppendingString:name];
    NSView *swatch = [[NSView alloc] init];
    swatch.wantsLayer = YES;
    swatch.layer.backgroundColor = ColourFromHex([MatrixV1View matrixHexForColour:name]).CGColor;
    swatch.layer.cornerRadius = 3;
    [swatch.widthAnchor constraintEqualToConstant:28].active = YES;
    [swatch.heightAnchor constraintEqualToConstant:12].active = YES;
    [box.widthAnchor constraintEqualToConstant:92].active = YES;
    colours[name] = box;
    [list addArrangedSubview:[NSStackView stackViewWithViews:@[box, swatch]]];
  }
  _colours = colours;
  NSButton * (^toggle)(NSString *, NSString *) = ^(NSString *key, NSString *title) {
    NSButton *box = [NSButton checkboxWithTitle:title target:nil action:NULL];
    box.identifier = key;
    return box;
  };
  _switches = @{
    MatrixV1SameColourKey: toggle(MatrixV1SameColourKey, @"Same colour on each screen"),
    MatrixV1MirrorKey: toggle(MatrixV1MirrorKey, @"Mirror characters, as in the film"),
  };
  [list setCustomSpacing:12 afterView:list.arrangedSubviews.lastObject];
  [list addArrangedSubview:_switches[MatrixV1SameColourKey]];
  NSTextField *hint =
      Label(@"Otherwise each display picks one at random, a different one where it can.");
  hint.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
  hint.textColor = NSColor.secondaryLabelColor;
  [list addArrangedSubview:hint];
  [rows addObject:@[Label(@"Colours:"), list]];
  [rows addObject:@[[[NSView alloc] init], _switches[MatrixV1MirrorKey]]];

  NSArray<NSString *> *titles = @[
    @"Latin A–Z", @"Digits, symbols", @"Katakana", @"Cyrillic", @"Greek", @"Kanji",
    @"Hangul", @"Devanagari", @"Hebrew",
  ];
  NSArray<NSString *> *names = [MatrixV1View matrixCharacterNames];
  NSMutableDictionary<NSString *, NSButton *> *characters = [NSMutableDictionary dictionary];
  NSMutableArray<NSArray<NSView *> *> *characterRows = [NSMutableArray array];
  for (NSUInteger row = 0; row < 3; row++) {
    NSMutableArray<NSView *> *boxes = [NSMutableArray array];
    for (NSUInteger column = 0; column < 3; column++) {
      NSUInteger index = row * 3 + column;
      NSButton *box = [NSButton checkboxWithTitle:titles[index] target:self
                                          action:@selector(selectionToggled:)];
      box.identifier = [@"Characters-" stringByAppendingString:names[index]];
      characters[names[index]] = box;
      [boxes addObject:box];
    }
    [characterRows addObject:boxes];
  }
  _characters = characters;
  NSGridView *characterGrid = [NSGridView gridViewWithViews:characterRows];
  characterGrid.columnSpacing = 16;
  characterGrid.rowSpacing = 6;
  [rows addObject:@[Label(@"Characters:"), characterGrid]];

  NSGridView *grid = [NSGridView gridViewWithViews:rows];
  grid.rowSpacing = 12;
  grid.columnSpacing = 10;
  grid.yPlacement = NSGridCellPlacementCenter;
  [grid columnAtIndex:0].xPlacement = NSGridCellPlacementTrailing;
  for (NSInteger row = 3; row < 6; row++) {
    [grid mergeCellsInHorizontalRange:NSMakeRange(1, 2) verticalRange:NSMakeRange(row, 1)];
  }
  for (NSNumber *row in @[@3, @5]) {  // labels of the tick-box groups
    [grid cellAtColumnIndex:0 rowIndex:row.integerValue].yPlacement = NSGridCellPlacementTop;
  }

  NSStackView *buttons = [NSStackView stackViewWithViews:@[]];
  [buttons addView:[self buttonTitled:@"Defaults" action:@selector(restoreDefaults:) key:@""]
         inGravity:NSStackViewGravityLeading];
  [buttons addView:[self buttonTitled:@"Cancel" action:@selector(cancel:) key:@"\033"]
         inGravity:NSStackViewGravityTrailing];
  [buttons addView:[self buttonTitled:@"OK" action:@selector(ok:) key:@"\r"]
         inGravity:NSStackViewGravityTrailing];

  NSView *content = [[NSView alloc] init];
  for (NSView *view in @[grid, buttons]) {
    view.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:view];
    [view.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20].active = YES;
    [view.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20].active = YES;
  }
  [grid.topAnchor constraintEqualToAnchor:content.topAnchor constant:20].active = YES;
  [buttons.topAnchor constraintEqualToAnchor:grid.bottomAnchor constant:20].active = YES;
  [buttons.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-20].active = YES;

  _window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 420, 360)
                                        styleMask:NSWindowStyleMaskTitled
                                          backing:NSBackingStoreBuffered
                                            defer:YES];
  _window.title = @"Matrix v1 Options";
  _window.releasedWhenClosed = NO;
  _window.contentView = content;
  [_window setContentSize:content.fittingSize];
}

/// Puts `settings` on the controls without saving them.
- (void)show:(NSDictionary<NSString *, id> *)settings {
  for (NSString *key in _sliders) {
    _sliders[key].doubleValue = [settings[key] doubleValue];
    [self sliderMoved:_sliders[key]];
  }
  ShowChosen(_colours, settings[MatrixV1ColoursKey]);
  ShowChosen(_characters, settings[MatrixV1CharactersKey]);
  for (NSString *key in _switches) {
    _switches[key].state = [settings[key] boolValue] ? NSControlStateValueOn
                                                     : NSControlStateValueOff;
  }
}

/// Snaps a slider to its step and shows the value beside it.
- (void)sliderMoved:(NSSlider *)slider {
  NSInteger value = (NSInteger)(round(slider.doubleValue / slider.tag) * slider.tag);
  slider.integerValue = value;
  NSString *unit = [slider.identifier isEqual:MatrixV1GlyphSizeKey] ? @" pt" : @"%";
  _values[slider.identifier].stringValue = [NSString stringWithFormat:@"%ld%@", (long)value, unit];
}

/// Each selection must retain at least one ticked box.
- (void)selectionToggled:(NSButton *)box {
  NSDictionary<NSString *, NSButton *> *boxes =
      [_colours.allValues containsObject:box] ? _colours : _characters;
  for (NSButton *candidate in boxes.allValues) {
    if (candidate.state == NSControlStateValueOn) return;
  }
  box.state = NSControlStateValueOn;
}

- (void)restoreDefaults:(__unused id)sender {
  [self show:[MatrixV1View matrixDefaultSettings]];
}

- (void)cancel:(__unused id)sender {
  [self close];
}

- (void)ok:(__unused id)sender {
  for (NSString *key in _sliders) [_defaults setInteger:_sliders[key].integerValue forKey:key];
  for (NSString *key in _switches) {
    [_defaults setBool:_switches[key].state == NSControlStateValueOn forKey:key];
  }
  [_defaults setObject:Chosen([MatrixV1View matrixColourNames], _colours)
                forKey:MatrixV1ColoursKey];
  [_defaults setObject:Chosen([MatrixV1View matrixCharacterNames], _characters)
                forKey:MatrixV1CharactersKey];
  [_defaults synchronize];
  [NSNotificationCenter.defaultCenter postNotificationName:MatrixV1SettingsChanged object:nil];
  [self close];
}

- (void)close {
  NSWindow *parent = _window.sheetParent;
  if (parent) {
    [parent endSheet:_window];
  } else {
    [_window close];  // shown as a window of its own
  }
}

@end

#pragma mark - Saver view

@interface MatrixV1View () <WKNavigationDelegate>
@end

@implementation MatrixV1View {
  WKWebView *_webView;
  NSURL *_page;
  BOOL _framePending;
  NSTimeInterval _coveredSince;  // when another copy began covering this one, or 0
  NSTimeInterval _diagnosticAt;
  NSTimeInterval _inputBoundary;
  BOOL _sawInput;
  // What the running page was started with.
  NSDictionary<NSString *, id> *_settings;
  NSNumber *_display;
  MatrixV1Options *_options;
}

#pragma mark Settings and colours

+ (NSArray<NSString *> *)matrixCharacterNames {
  return @[@"latin", @"digits", @"katakana", @"cyrillic", @"greek", @"kanji",
           @"hangul", @"devanagari", @"hebrew"];
}

+ (NSArray<NSString *> *)matrixColourNames {
  return @[@"green", @"amber", @"ice", @"crimson", @"violet", @"pink"];
}

+ (NSString *)matrixTitleForColour:(NSString *)name {
  return @{
    @"green": @"Green", @"amber": @"Amber", @"ice": @"Ice blue", @"crimson": @"Crimson",
    @"violet": @"Violet", @"pink": @"Ultraviolet",
  }[name];
}

+ (NSString *)matrixHexForColour:(NSString *)name {
  return @{
    @"green": @"#00ff00", @"amber": @"#ffb000", @"ice": @"#59c8ff", @"crimson": @"#ff3030",
    @"violet": @"#b06cff", @"pink": @"#ff4fa3",
  }[name];
}

+ (NSDictionary<NSString *, id> *)matrixDefaultSettings {
  return @{
    MatrixV1GlyphSizeKey: @8, MatrixV1GlowKey: @100, MatrixV1SpeedKey: @100,
    MatrixV1CharactersKey: [self matrixCharacterNames],
    MatrixV1MirrorKey: @YES, MatrixV1ColoursKey: @[@"green"], MatrixV1SameColourKey: @NO,
  };
}

+ (NSDictionary<NSString *, id> *)matrixSettingsFromDefaults:(NSUserDefaults *)defaults {
  NSDictionary<NSString *, id> *fallback = [self matrixDefaultSettings];
  id (^stored)(NSString *) = ^(NSString *key) { return [defaults objectForKey:key]; };

  NSNumber * (^flag)(NSString *) = ^(NSString *key) {
    id value = stored(key);
    return @([([value isKindOfClass:NSNumber.class] ? value : fallback[key]) boolValue]);
  };
  NSArray<NSString *> *colours = KnownNames(stored(MatrixV1ColoursKey), [self matrixColourNames]);
  NSArray<NSString *> *characters =
      KnownNames(stored(MatrixV1CharactersKey), [self matrixCharacterNames]);
  return @{
    MatrixV1CharactersKey: characters.count ? characters : fallback[MatrixV1CharactersKey],
    MatrixV1GlyphSizeKey:
        Stepped(stored(MatrixV1GlyphSizeKey), fallback[MatrixV1GlyphSizeKey], 8, 56, 1),
    MatrixV1GlowKey: Stepped(stored(MatrixV1GlowKey), fallback[MatrixV1GlowKey], 0, 150, 5),
    MatrixV1SpeedKey: Stepped(stored(MatrixV1SpeedKey), fallback[MatrixV1SpeedKey], 25, 300, 25),
    MatrixV1MirrorKey: flag(MatrixV1MirrorKey),
    MatrixV1ColoursKey: colours.count ? colours : fallback[MatrixV1ColoursKey],
    MatrixV1SameColourKey: flag(MatrixV1SameColourKey),
  };
}

+ (NSString *)matrixColourFrom:(NSArray<NSString *> *)choices
                    forDisplay:(NSNumber *)display
                         taken:(NSDictionary<NSNumber *, NSString *> *)taken {
  NSString *current = display ? taken[display] : nil;
  if (current && [choices containsObject:current]) return current;
  NSCountedSet<NSString *> *used = [NSCountedSet setWithArray:taken.allValues];
  NSUInteger fewest = NSUIntegerMax;
  NSMutableArray<NSString *> *candidates = [NSMutableArray array];
  for (NSString *choice in choices) {
    NSUInteger uses = [used countForObject:choice];
    if (uses < fewest) {
      fewest = uses;
      [candidates removeAllObjects];
    }
    if (uses == fewest) [candidates addObject:choice];
  }
  return candidates[arc4random_uniform((uint32_t)candidates.count)];
}

- (NSUserDefaults *)matrixDefaults {
  return [ScreenSaverDefaults defaultsForModuleWithName:kModule];
}

+ (BOOL)matrixShouldDrawPreview:(BOOL)preview
                    hasDisplay:(BOOL)hasDisplay
                       visible:(BOOL)visible
                anotherVisible:(BOOL)anotherVisible
                secondsCovered:(NSTimeInterval)secondsCovered {
  return preview || !hasDisplay || visible || !anotherVisible || secondsCovered < 1;
}

- (BOOL)matrixIsVisible {
  return (self.window.occlusionState & NSWindowOcclusionStateVisible) != 0;
}

- (NSNumber *)matrixDisplayKey {
  return self.window.screen.deviceDescription[@"NSScreenNumber"];
}

/// The colours of the copies that are drawing on a display, by display. A
/// copy on no display holds no colour back: nothing shows what it draws.
+ (NSDictionary<NSNumber *, NSString *> *)matrixTakenColours {
  NSMutableDictionary<NSNumber *, NSString *> *taken = [NSMutableDictionary dictionary];
  for (MatrixV1View *copy in Copies()) {
    // Animating copies retain their colour while their page is suppressed.
    if (copy->_matrixColour && copy->_display) taken[copy->_display] = copy->_matrixColour;
  }
  return taken;
}

/// The colour every display shows when they share one. It is picked again
/// whenever no copy is showing a shared colour, so each showing of the saver
/// gets its own, and all the copies of one showing agree.
+ (NSString *)matrixSharedColourFrom:(NSArray<NSString *> *)choices {
  static uint32_t pick;
  BOOL showing = NO;
  for (MatrixV1View *copy in Copies()) {
    showing |= copy->_matrixColour && [copy->_settings[MatrixV1SameColourKey] boolValue];
  }
  if (!showing) pick = arc4random();
  return choices[pick % choices.count];
}

- (BOOL)hasConfigureSheet {
  return YES;
}

- (NSWindow *)configureSheet {
  _options = [[MatrixV1Options alloc] initWithDefaults:[self matrixDefaults]];
  return _options.window;
}

- (void)matrixSettingsChanged:(__unused NSNotification *)notification {
  if (self.isAnimating) [self startAnimation];
}

#pragma mark Lifecycle

- (instancetype)initWithFrame:(NSRect)frame isPreview:(BOOL)preview {
  self = [super initWithFrame:frame isPreview:preview];
  if (self) {
    _page = [[NSBundle bundleForClass:MatrixV1View.class] URLForResource:@"index"
                                                         withExtension:@"html"];
    if (!_page) return nil;
    [Copies() addObject:self];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(matrixSettingsChanged:)
                                               name:MatrixV1SettingsChanged
                                             object:nil];
  }
  return self;
}

- (void)startAnimation {
  // macOS starts copies on selection, sometimes long before a real
  // activation. A repeat start must forget activity from the previous run.
  _inputBoundary = NSProcessInfo.processInfo.systemUptime + kStartGrace;
  _sawInput = NO;
  NSDictionary<NSString *, id> *settings =
      [MatrixV1View matrixSettingsFromDefaults:[self matrixDefaults]];
  NSNumber *display = [self matrixDisplayKey];
  if (self.isAnimating) {
    // A running copy keeps its page, or its place without one, and so its
    // colour, unless something changed.
    if ([settings isEqual:_settings] && SameDisplay(display, _display)) return;
    [self stopAnimation];
  }
  _settings = settings;
  _display = display;
  NSArray<NSString *> *choices = settings[MatrixV1ColoursKey];
  BOOL shared = [settings[MatrixV1SameColourKey] boolValue];
  _matrixColour = shared ? [MatrixV1View matrixSharedColourFrom:choices]
                         : [MatrixV1View matrixColourFrom:choices
                                               forDisplay:display
                                                    taken:[MatrixV1View matrixTakenColours]];
  os_log(Log(),
         "%p start display=%{public}@ colour=%{public}@ shared=%d preview=%d visible=%d",
         self, display, _matrixColour, shared, self.isPreview, [self matrixIsVisible]);
  _coveredSince = 0;
  _diagnosticAt = NSProcessInfo.processInfo.systemUptime + 1;

  // macOS hosts the view in a window that WebKit considers occluded, which
  // throttles page timers. Drive the page from ScreenSaverView's timer.
  self.animationTimeInterval = 100 / (kRowsPerSecond * [settings[MatrixV1SpeedKey] doubleValue]);
  [super startAnimation];

  // The host can omit stopAnimation. A different saver can broadcast willstop
  // or didstop mid-animation, so use the login session's unlock as our fallback.
  if (!self.isPreview) {
    [NSDistributedNotificationCenter.defaultCenter
        addObserver:self
           selector:@selector(matrixScreenUnlocked:)
               name:kScreenUnlocked
             object:nil
        suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
  }

  [self matrixCreatePage];
}

- (void)matrixCreatePage {
  NSDictionary<NSString *, id> *settings = _settings;
  NSDictionary<NSString *, id> *look = @{
    @"scripts": settings[MatrixV1CharactersKey],
    @"size": settings[MatrixV1GlyphSizeKey],
    @"glow": settings[MatrixV1GlowKey],
    @"speed": settings[MatrixV1SpeedKey],
    @"mirror": settings[MatrixV1MirrorKey],
    @"colour": [MatrixV1View matrixHexForColour:_matrixColour],
    @"preview": @(self.isPreview),
  };
  NSData *json = [NSJSONSerialization dataWithJSONObject:look options:0 error:NULL];
  NSString *source = [NSString
      stringWithFormat:@"window.matrixNative = true; window.matrixSettings = %@;",
                       [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding]];

  WKWebViewConfiguration *config = [[WKWebViewConfiguration alloc] init];
  config.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
  if (@available(macOS 14.0, *)) {
    config.preferences.inactiveSchedulingPolicy = WKInactiveSchedulingPolicyNone;
  }
  WKUserScript *driver =
      [[WKUserScript alloc] initWithSource:source
                             injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                          forMainFrameOnly:YES];
  [config.userContentController addUserScript:driver];
  _webView = [[WKWebView alloc] initWithFrame:self.bounds configuration:config];
  _webView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
  _webView.underPageBackgroundColor = NSColor.blackColor;
  _webView.navigationDelegate = self;
  [self addSubview:_webView];
  [_webView loadFileURL:_page allowingReadAccessToURL:_page.URLByDeletingLastPathComponent];
}

// Only hardware event ages, never event contents. Ignore pointer motion,
// including the hot-corner gesture.
- (NSTimeInterval)matrixSecondsSinceInput {
  NSTimeInterval age = INFINITY;
  const CGEventType types[] = {kCGEventKeyDown, kCGEventLeftMouseDown, kCGEventScrollWheel};
  for (NSUInteger i = 0; i < sizeof(types) / sizeof(types[0]); ++i) {
    NSTimeInterval seconds =
        CGEventSourceSecondsSinceLastEventType(kCGEventSourceStateHIDSystemState, types[i]);
    if (seconds > 0 && seconds < age) age = seconds;
  }
  return age;
}

// Selection changes can leave a full-size page running on the desktop with
// no subsequent stop or unlock. Require fresh activity in two separate time
// windows. Neither occlusion nor a single input or notification is enough.
- (BOOL)matrixShouldReleaseAt:(NSTimeInterval)now {
  if (self.isPreview || now < _inputBoundary + kInputCheckInterval) return NO;
  NSTimeInterval age = [self matrixSecondsSinceInput];
  BOOL active = age > 0 && age < now - _inputBoundary;
  _inputBoundary = now;
  BOOL releasePage = active && _sawInput;
  _sawInput = active;
  return releasePage;
}

- (void)animateOneFrame {
  if (!self.isAnimating) return;
  NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
  if (_diagnosticAt && now >= _diagnosticAt) {
    NSWindow *window = self.window;
    os_log(Log(),
           "%p window occlusionState=%lu isOnActiveSpace=%d isVisible=%d level=%ld number=%ld",
           self, (unsigned long)window.occlusionState, window.isOnActiveSpace,
           window.isVisible, (long)window.level, (long)window.windowNumber);
    _diagnosticAt = 0;
  }
  if ([self matrixShouldReleaseAt:NSProcessInfo.processInfo.systemUptime]) {
    [self stopAnimation];
    return;
  }
  // A copy that reaches, changes or leaves a display picks its colour again.
  if (!SameDisplay(_display, [self matrixDisplayKey])) {
    [self startAnimation];
    return;
  }
  BOOL visible = [self matrixIsVisible];
  BOOL anotherVisible = NO;
  for (MatrixV1View *copy in Copies()) {
    // A preview is a small window, so seeing it says nothing about the display.
    if (copy != self && copy.isAnimating && !copy.isPreview &&
        SameDisplay(_display, [copy matrixDisplayKey]) && [copy matrixIsVisible]) {
      anotherVisible = YES;
      break;
    }
  }
  // The grace starts again whenever the cover lifts, so a flickering report
  // leaves the page alone instead of rebuilding it.
  if (visible || !anotherVisible) _coveredSince = 0;
  else if (!_coveredSince) _coveredSince = now;
  BOOL draw = [MatrixV1View matrixShouldDrawPreview:self.isPreview
                                      hasDisplay:_display != nil
                                         visible:visible
                                  anotherVisible:anotherVisible
                                  secondsCovered:_coveredSince ? now - _coveredSince : 0];
  if (draw != (_webView != nil)) {
    if (draw) [self matrixCreatePage];
    else [self matrixRemovePage];
    os_log(Log(), "%p drawing=%d visible=%d display=%{public}@", self, draw, visible, _display);
  }
  if (!_webView) return;
  // Only one frame may be in flight, even during slow loads or a restart.
  if (_webView.loading || _framePending) return;
  _framePending = YES;
  __weak MatrixV1View *weakSelf = self;
  __weak WKWebView *source = _webView;
  [_webView evaluateJavaScript:@"window.advanceMatrix?.()"
             completionHandler:^(id renderer, __unused NSError *error) {
    MatrixV1View *view = weakSelf;
    if (!view || view->_webView != source) return;
    view->_framePending = NO;
    // A tick returns the renderer's name only when it changed after page start.
    if ([renderer isKindOfClass:NSString.class]) {
      os_log(Log(), "%p renderer=%{public}@", (__bridge void *)view, renderer);
    }
  }];
}

// Logs the renderer each page start chose: "webgl2", "2d", or "none" for a
// page that cannot draw (yet) or did not start.
- (void)webView:(WKWebView *)webView didFinishNavigation:(__unused WKNavigation *)navigation {
  if (webView != _webView) return;
  const void *copy = (__bridge const void *)self;
  [webView evaluateJavaScript:@"window.matrixRenderer"
            completionHandler:^(id renderer, __unused NSError *error) {
    NSString *name = [renderer isKindOfClass:NSString.class] ? renderer : @"none";
    os_log(Log(), "%p renderer=%{public}@", copy, name);
  }];
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView {
  if (webView == _webView) {
    _framePending = NO;
    [webView loadFileURL:_page allowingReadAccessToURL:_page.URLByDeletingLastPathComponent];
  }
}

- (void)matrixScreenUnlocked:(NSNotification *)notification {
  if (self.isPreview) return;
  // loginwindow includes the console user's numeric ID as a string.
  NSString *user = [NSString stringWithFormat:@"%u", getuid()];
  if ([user isEqual:notification.object]) [self stopAnimation];
}

- (void)dealloc {
  [NSDistributedNotificationCenter.defaultCenter removeObserver:self
                                                          name:kScreenUnlocked
                                                        object:nil];
}

- (void)stopAnimation {
  if (!self.isAnimating) return;
  os_log(Log(), "%p stop", self);
  [NSDistributedNotificationCenter.defaultCenter removeObserver:self
                                                          name:kScreenUnlocked
                                                        object:nil];
  [self matrixRemovePage];
  _matrixColour = nil;
  [super stopAnimation];
}

- (void)matrixRemovePage {
  [_webView setNavigationDelegate:nil];
  [_webView stopLoading];
  [_webView removeFromSuperview];
  _webView = nil;
  _framePending = NO;
}

- (void)drawRect:(NSRect)rect {
  [NSColor.blackColor setFill];
  NSRectFill(rect);
}

// Leave input handling to the screen saver host.
- (NSView *)hitTest:(__unused NSPoint)point {
  return nil;
}

@end
