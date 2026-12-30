// Loads the built bundle in offscreen AppKit windows. Nothing is captured
// from the screen, and no notification or input is posted to the Mac.
//
//   check <bundle>                         run every check
//   check <bundle> thumbnail <png>         draw the picture for thumbnail.tiff
//   check <bundle> hold <seconds> <size> <glow> <speed>
//                                          run a three-display Mac's copies for measure.py
//   check <bundle> render <png> <size> <glow> <width> <height> <ticks>
//                                          save one seeded frame to compare renderers
#import <OSLog/OSLog.h>
#import <ScreenSaver/ScreenSaver.h>
#import <WebKit/WebKit.h>
#import <objc/runtime.h>
#import <unistd.h>
#import "MatrixV1View.h"

static NSString *const kUnlocked = @"com.apple.screenIsUnlocked";
// The bundle's class, found at run time: this host does not link against it.
static Class saverClass;

#pragma mark - Helpers

static void Check(BOOL passed, NSString *message) {
  if (!passed) {
    NSLog(@"FAILED: %@", message);
    exit(1);
  }
}

static void Run(NSTimeInterval seconds) {
  [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
}

static void WaitFor(BOOL (^condition)(void), NSTimeInterval seconds, NSString *message) {
  NSDate *end = [NSDate dateWithTimeIntervalSinceNow:seconds];
  while (!condition()) {
    Check(end.timeIntervalSinceNow > 0, message);
    Run(0.05);
  }
}

static id Evaluate(WKWebView *web, NSString *expression) {
  __block id value = nil;
  __block BOOL done = NO;
  [web evaluateJavaScript:expression completionHandler:^(id result, NSError *error) {
    Check(!error, error.description);
    value = result;
    done = YES;
  }];
  WaitFor(^BOOL { return done; }, 6, @"JavaScript timed out");
  return value;
}

/// Waits for `view` to log, after `since`, that its page draws with `renderer`.
/// Reads only this process's own log, which needs no permission.
static void CheckRendererLogged(NSView *view, NSString *renderer, NSDate *since) {
  NSString *line = [NSString stringWithFormat:@"%p renderer=%@", view, renderer];
  WaitFor(^BOOL {
    NSError *error = nil;
    OSLogStore *store = [OSLogStore storeWithScope:OSLogStoreCurrentProcessIdentifier
                                             error:&error];
    Check(store != nil, error.description);
    NSPredicate *ours = [NSPredicate predicateWithFormat:@"subsystem == %@",
                                                         @"local.matrix-v1.screensaver"];
    for (OSLogEntry *entry in [store entriesEnumeratorWithOptions:0 position:nil
                                                        predicate:ours error:&error]) {
      if ([entry.date compare:since] != NSOrderedAscending &&
          [entry.composedMessage isEqual:line]) {
        return YES;
      }
    }
    return NO;
  }, 6, [@"Expected the log line " stringByAppendingString:line]);
}

static void SaveEvidence(NSData *png, NSString *name) {
  NSString *folder = NSProcessInfo.processInfo.environment[@"MATRIX_EVIDENCE"];
  if (!folder) return;
  Check([png writeToFile:[folder stringByAppendingPathComponent:name] atomically:YES],
        [@"Could not save " stringByAppendingString:name]);
}

#pragma mark - Seams

/// Settings held in memory, so a run leaves nothing in ~/Library/Preferences.
@interface MemoryDefaults : NSUserDefaults
@end

@implementation MemoryDefaults {
  NSMutableDictionary<NSString *, id> *_values;
}

- (instancetype)init {
  // Nothing is ever written through to this name.
  self = [super initWithSuiteName:@"local.matrix-v1.screensaver.check"];
  if (self) _values = [NSMutableDictionary dictionary];
  return self;
}

- (id)objectForKey:(NSString *)key {
  return _values[key];
}

- (void)setObject:(id)value forKey:(NSString *)key {
  _values[key] = value;
}

- (void)removeObjectForKey:(NSString *)key {
  [_values removeObjectForKey:key];
}

- (void)setInteger:(NSInteger)value forKey:(NSString *)key {
  _values[key] = @(value);
}

- (void)setBool:(BOOL)value forKey:(NSString *)key {
  _values[key] = value ? @YES : @NO;
}

- (BOOL)synchronize {
  return YES;
}

@end

// Only the test subclass sees these. The person running the checks can keep
// using the Mac, and the real saver's settings are never read or written.
static NSTimeInterval inputAge = INFINITY;
static MemoryDefaults *testDefaults;
static char displaySlot;
static char visibleSlot;

static BOOL TestVisible(id view, __unused SEL selector) {
  return [objc_getAssociatedObject(view, &visibleSlot) boolValue];
}

static void SetVisible(NSView *view, BOOL visible) {
  objc_setAssociatedObject(view, &visibleSlot, @(visible), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}


static NSTimeInterval TestInputAge(__unused id view, __unused SEL selector) {
  return inputAge;
}

static NSUserDefaults *TestDefaults(__unused id view, __unused SEL selector) {
  return testDefaults;
}

static NSNumber *TestDisplayKey(id view, __unused SEL selector) {
  return objc_getAssociatedObject(view, &displaySlot);
}

/// Puts `view` on `display`, or on none when nil.
static void SetDisplay(NSView *view, NSNumber *display) {
  objc_setAssociatedObject(view, &displaySlot, display, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static Class MakeProbe(Class saver) {
  Class probe = objc_allocateClassPair(saver, "MatrixV1Probe", 0);
  Check(class_addMethod(probe, @selector(matrixIsVisible), (IMP)TestVisible, "B@:") &&
            class_addMethod(probe, @selector(matrixSecondsSinceInput), (IMP)TestInputAge, "d@:") &&
            class_addMethod(probe, @selector(matrixDefaults), (IMP)TestDefaults, "@@:") &&
            class_addMethod(probe, @selector(matrixDisplayKey), (IMP)TestDisplayKey, "@@:"),
        @"Could not isolate the saver from the Mac");
  objc_registerClassPair(probe);
  return probe;
}

static void Store(NSDictionary<NSString *, id> *values) {
  for (NSString *key in [saverClass matrixDefaultSettings]) {
    [testDefaults removeObjectForKey:key];
  }
  for (NSString *key in values) [testDefaults setObject:values[key] forKey:key];
}

#pragma mark - Windows and pages

static NSMutableArray<NSWindow *> *openWindows;

static NSWindow *OffscreenWindow(NSSize size) {
  NSRect frame = {NSMakePoint(-10000, -10000), size};
  NSWindow *window = [[NSWindow alloc] initWithContentRect:frame
                                                 styleMask:NSWindowStyleMaskBorderless
                                                   backing:NSBackingStoreBuffered
                                                     defer:NO];
  window.releasedWhenClosed = NO;
  [openWindows addObject:window];
  return window;
}

static MatrixV1View *MakeCopy(Class saver, NSSize size, BOOL preview, NSNumber *display) {
  NSWindow *window = OffscreenWindow(size);
  MatrixV1View *view = [[saver alloc] initWithFrame:window.contentView.bounds isPreview:preview];
  Check(view && view.isPreview == preview, @"Initialization or preview mode");
  SetDisplay(view, display);
  window.contentView = view;
  [window orderBack:nil];
  return view;
}

// A real session unlock during a check must not remove its views.
static void Detach(ScreenSaverView *view) {
  [NSDistributedNotificationCenter.defaultCenter removeObserver:view name:kUnlocked object:nil];
}

static void Start(ScreenSaverView *view) {
  [view startAnimation];
  Detach(view);
}

static WKWebView *Web(ScreenSaverView *view) {
  return (WKWebView *)view.subviews.firstObject;
}

static void CloseWindows(void) {
  for (NSWindow *window in openWindows) {
    if ([window.contentView isKindOfClass:ScreenSaverView.class]) {
      [(ScreenSaverView *)window.contentView stopAnimation];
    }
    [window close];
  }
  [openWindows removeAllObjects];
}

/// The palette name nearest to the bright pixels of a page's canvas. A WebGL
/// canvas is read with readPixels in the task that redrew it; copying it into
/// a 2D canvas instead keeps a buffer alive and skews `make measure`. A page
/// from before `matrixRedraw` has only the 2D canvas, which keeps its pixels.
static NSString *DrawnColour(WKWebView *web) {
  NSMutableArray<NSString *> *palette = [NSMutableArray array];
  for (NSString *name in [saverClass matrixColourNames]) {
    [palette addObject:[NSString stringWithFormat:@"['%@','%@']", name,
                                                  [saverClass matrixHexForColour:name]]];
  }
  NSString *script = [NSString stringWithFormat:
      @"(() => { const gl = matrix.getContext('webgl2'); window.matrixRedraw?.();"
       "  const w = matrix.width; const h = Math.min(matrix.height, 600); let data;"
       "  if (gl) { data = new Uint8Array(4 * w * h);"
       "    gl.readPixels(0, matrix.height - h, w, h, gl.RGBA, gl.UNSIGNED_BYTE, data); }"
       "  else data = matrix.getContext('2d').getImageData(0, 0, w, h).data;"
       "  const sum = [0, 0, 0]; let lit = 0;"
       "  for (let i = 0; i < data.length; i += 4) {"
       "    if (Math.max(data[i], data[i + 1], data[i + 2]) < 60) continue;"
       "    lit++; for (let c = 0; c < 3; c++) sum[c] += data[i + c]; }"
       "  if (lit < 200) return '';"
       "  const unit = rgb => rgb.map(v => v / Math.max(...rgb));"
       "  const seen = unit(sum); let best = ''; let least = Infinity;"
       "  for (const [name, hex] of [%@]) {"
       "    const want = unit([1, 3, 5].map(i => parseInt(hex.slice(i, i + 2), 16)));"
       "    const far = Math.hypot(...want.map((v, c) => v - seen[c]));"
       "    if (far < least) { least = far; best = name; } }"
       "  return best; })()",
      [palette componentsJoinedByString:@","]];
  return Evaluate(web, script);
}

/// Waits for the bundled page to draw rain in `colour` at the window's scale,
/// with either renderer: `hold` measures builds from before WebGL2 too.
static void CheckRain(WKWebView *web, NSString *colour) {
  WaitFor(^BOOL { return web.URL.isFileURL && !web.loading; }, 8, @"Local page did not load");
  Check(!web.configuration.websiteDataStore.persistent, @"Web data must be ephemeral");
  Check([Evaluate(web, @"document.title") isEqual:@"Matrix v1"], @"Wrong document");
  WaitFor(^BOOL {
    return [Evaluate(web, @"(() => { const scale = Math.min(devicePixelRatio, 2);"
                           "return matrix.width === Math.round(innerWidth * scale) && "
                           "matrix.height === Math.round(innerHeight * scale); })()") boolValue] &&
           [DrawnColour(web) isEqual:colour];
  }, 6, [@"Expected a correctly scaled canvas raining in " stringByAppendingString:colour]);
}

/// CheckRain, drawn with WebGL2.
static void CheckPage(WKWebView *web, NSString *colour) {
  WaitFor(^BOOL { return web.URL.isFileURL && !web.loading; }, 8, @"Local page did not load");
  WaitFor(^BOOL { return [Evaluate(web, @"window.matrixRenderer === 'webgl2'") boolValue]; }, 6,
          @"The page must draw with WebGL2");
  CheckRain(web, colour);
}

/// Waits for the page of `view` to give way to the 2D renderer, then for green
/// rain that keeps falling and a log line saying so after `since`.
static void CheckFellBack(MatrixV1View *view, NSDate *since, NSString *failure) {
  WKWebView *web = Web(view);
  WaitFor(^BOOL {
    return !web.loading && [Evaluate(web, @"window.matrixRenderer === '2d'") boolValue];
  }, 8, failure);
  CheckRain(web, @"green");
  NSString *const frame = @"matrixRedraw(), matrix.toDataURL()";
  NSString *shown = Evaluate(web, frame);
  WaitFor(^BOOL { return ![shown isEqual:Evaluate(web, frame)]; }, 5, @"The 2D fallback froze");
  CheckRendererLogged(view, @"2d", since);
}

/// Hides WebGL2 from every page `web` loads from now on.
static void HideWebGL2(WKWebView *web) {
  [web.configuration.userContentController addUserScript:[[WKUserScript alloc]
      initWithSource:@"const getContext = HTMLCanvasElement.prototype.getContext;"
                      "HTMLCanvasElement.prototype.getContext = function (kind, ...rest) {"
                      "  return kind === 'webgl2' ? null"
                      "                           : getContext.call(this, kind, ...rest); };"
       injectionTime:WKUserScriptInjectionTimeAtDocumentStart
    forMainFrameOnly:YES]];
}

static NSDictionary *PageSettings(WKWebView *web) {
  WaitFor(^BOOL { return web.URL.isFileURL && !web.loading; }, 8, @"Local page did not load");
  return Evaluate(web, @"window.matrixSettings");
}

/// The canvas as a PNG, at its own pixel size.
static NSData *CanvasImage(WKWebView *web) {
  NSString *data = Evaluate(web, @"matrixRedraw(), matrix.toDataURL().split(',')[1]");
  return [[NSData alloc] initWithBase64EncodedString:data options:0];
}

// Read the composited web page, not just the JavaScript canvas buffer.
static NSData *PageImage(WKWebView *web) {
  __block NSImage *snapshot;
  WKSnapshotConfiguration *config = [[WKSnapshotConfiguration alloc] init];
  config.snapshotWidth = @760;
  [web takeSnapshotWithConfiguration:config completionHandler:^(NSImage *image, NSError *error) {
    Check(!error, error.description);
    snapshot = image;
  }];
  WaitFor(^BOOL { return snapshot != nil; }, 8, @"Snapshot timed out");
  NSBitmapImageRep *bitmap = [NSBitmapImageRep imageRepWithData:snapshot.TIFFRepresentation];
  NSUInteger lit = 0;
  for (NSInteger y = 0; y < bitmap.pixelsHigh; y += 5) {
    for (NSInteger x = 0; x < bitmap.pixelsWide; x += 5) {
      NSColor *color = [[bitmap colorAtX:x y:y] colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
      CGFloat high = MAX(color.redComponent, MAX(color.greenComponent, color.blueComponent));
      CGFloat low = MIN(color.redComponent, MIN(color.greenComponent, color.blueComponent));
      if (high - low > 0.10) ++lit;
    }
  }
  Check(lit > 20, @"Snapshot was grey or blank");
  return [bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
}

#pragma mark - Settings

static NSArray<NSString *> *CharacterNames(void) {
  return @[@"latin", @"digits", @"katakana", @"cyrillic", @"greek", @"kanji",
           @"hangul", @"devanagari", @"hebrew"];
}

static void CheckSettings(Class saver) {
  NSDictionary *fallback = @{
    MatrixV1GlyphSizeKey: @8, MatrixV1GlowKey: @100, MatrixV1SpeedKey: @100,
    MatrixV1MirrorKey: @YES, MatrixV1ColoursKey: @[@"green"], MatrixV1SameColourKey: @NO,
    MatrixV1CharactersKey: CharacterNames(),
  };
  NSDictionary * (^read)(NSDictionary *) = ^(NSDictionary *stored) {
    Store(stored);
    return [saver matrixSettingsFromDefaults:testDefaults];
  };
  Check([[saver matrixDefaultSettings] isEqual:fallback], @"Wrong default settings");
  Check([read(@{}) isEqual:fallback], @"An unconfigured saver must use the defaults");

  NSDictionary *stored = read(@{
    MatrixV1GlyphSizeKey: @20.4, MatrixV1GlowKey: @63, MatrixV1SpeedKey: @260,
    MatrixV1MirrorKey: @0, MatrixV1ColoursKey: @[@"violet", @"amber", @"amber", @"unknown", @7],
    MatrixV1SameColourKey: @1,
  });
  NSDictionary *expected = @{
    MatrixV1GlyphSizeKey: @20, MatrixV1GlowKey: @65, MatrixV1SpeedKey: @250,
    MatrixV1MirrorKey: @NO, MatrixV1ColoursKey: @[@"amber", @"violet"],
    MatrixV1SameColourKey: @YES,
    MatrixV1CharactersKey: CharacterNames(),
  };
  Check([stored isEqual:expected], @"Stored settings were not snapped, filtered and ordered");
  Check(stored[MatrixV1MirrorKey] == (id)kCFBooleanFalse &&
            fallback[MatrixV1MirrorKey] == (id)kCFBooleanTrue &&
            read(@{MatrixV1MirrorKey: @5})[MatrixV1MirrorKey] == (id)kCFBooleanTrue,
        @"Mirror must reach the page as a boolean");
  Check(stored[MatrixV1SameColourKey] == (id)kCFBooleanTrue &&
            fallback[MatrixV1SameColourKey] == (id)kCFBooleanFalse,
        @"The same-colour setting must be a boolean");

  Check([read(@{MatrixV1GlyphSizeKey: @34})[MatrixV1GlyphSizeKey] isEqual:@34],
        @"Existing saved sizes must be preserved");
  NSDictionary *low = read(@{MatrixV1GlyphSizeKey: @2, MatrixV1GlowKey: @-20,
                             MatrixV1SpeedKey: @(-INFINITY)});
  Check([low[MatrixV1GlyphSizeKey] isEqual:@8] && [low[MatrixV1GlowKey] isEqual:@0] &&
            [low[MatrixV1SpeedKey] isEqual:@25],
        @"Low values were not raised to the minimum");
  NSDictionary *high = read(@{MatrixV1GlyphSizeKey: @(INFINITY), MatrixV1GlowKey: @1000,
                              MatrixV1SpeedKey: @9999});
  Check([high[MatrixV1GlyphSizeKey] isEqual:@56] && [high[MatrixV1GlowKey] isEqual:@150] &&
            [high[MatrixV1SpeedKey] isEqual:@300],
        @"High values were not lowered to the maximum");

  for (NSDictionary *bad in @[
         @{MatrixV1GlyphSizeKey: @"20", MatrixV1GlowKey: @[], MatrixV1SpeedKey: NSDate.date,
           MatrixV1MirrorKey: @"no", MatrixV1ColoursKey: @"amber", MatrixV1SameColourKey: @"yes"},
         @{MatrixV1GlyphSizeKey: @(NAN), MatrixV1ColoursKey: @[]},
         @{MatrixV1ColoursKey: @[@"unknown", @"Green"]},
       ]) {
    Check([read(bad) isEqual:fallback], @"Unusable stored values must fall back");
  }

  for (id bad in @[@"latin", @7, @{}, @[], @[@"unknown", @7]]) {
    Check([read(@{MatrixV1CharactersKey: bad}) isEqual:fallback],
          @"Bad character selections must fall back");
  }
  Check([read(@{MatrixV1CharactersKey: @[@"hebrew", @"latin", @"hebrew", @7, @"unknown"]})
              [MatrixV1CharactersKey] isEqual:@[@"latin", @"hebrew"]],
        @"Character selections must be filtered and canonically ordered");
  NSArray<NSString *> *names = [saver matrixColourNames];
  Check([names isEqual:@[@"green", @"amber", @"ice", @"crimson", @"violet", @"pink"]],
        @"Wrong palette");
  NSRegularExpression *hex = [NSRegularExpression regularExpressionWithPattern:@"^#[0-9a-f]{6}$"
                                                                       options:0
                                                                         error:NULL];
  NSMutableSet<NSString *> *values = [NSMutableSet set];
  for (NSString *name in names) {
    NSString *value = [saver matrixHexForColour:name];
    Check(value && [hex numberOfMatchesInString:value options:0
                                         range:NSMakeRange(0, value.length)] == 1 &&
              [saver matrixTitleForColour:name].length > 0,
          [@"Incomplete palette entry " stringByAppendingString:name]);
    [values addObject:value];
  }
  Check(values.count == names.count, @"Two palette names share a colour");
  Check([[saver matrixHexForColour:@"pink"] isEqual:@"#ff4fa3"] &&
            [[saver matrixTitleForColour:@"pink"] isEqual:@"Ultraviolet"],
        @"Wrong Ultraviolet swatch");
  Check(![saver matrixHexForColour:@"unknown"] && ![saver matrixTitleForColour:@"unknown"],
        @"Unknown colours have no value");
  Store(@{});
  NSLog(@"Settings passed");
}

#pragma mark - Colour choice

static void CheckColourChoice(Class saver) {
  NSArray<NSString *> *three = @[@"green", @"amber", @"ice"];
  NSString * (^pick)(NSArray *, id, NSDictionary *) = ^(NSArray *choices, id display,
                                                        NSDictionary *taken) {
    return [saver matrixColourFrom:choices forDisplay:display taken:taken];
  };
  NSMutableSet<NSString *> *first = [NSMutableSet set];
  NSMutableSet<NSString *> *tied = [NSMutableSet set];
  for (int i = 0; i < 300; i++) {
    [first addObject:pick(three, @1, @{})];
    // Another copy on the same display shares its colour.
    Check([pick(three, @1, @{@1: @"amber", @2: @"green"}) isEqual:@"amber"],
          @"A display changed colour while a copy was drawing on it");
    // A new display takes the one colour no display uses.
    Check([pick(three, @3, @{@1: @"amber", @2: @"green"}) isEqual:@"ice"],
          @"A free colour was passed over");
    // With every colour in use, the least used ones are next.
    Check([pick(@[@"green", @"amber"], @4, @{@1: @"green", @2: @"amber", @3: @"green"})
              isEqual:@"amber"],
          @"The most used colour was repeated");
    [tied addObject:pick(@[@"green", @"amber"], @3, @{@1: @"green", @2: @"amber"})];
    // A colour that is no longer selected is not kept, or counted.
    Check([pick(@[@"ice"], @1, @{@1: @"amber"}) isEqual:@"ice"] &&
              [pick(@[@"green", @"ice"], @2, @{@1: @"amber", @3: @"green"}) isEqual:@"ice"],
          @"An unselected colour was kept");
    Check([pick(@[@"crimson"], @2, @{@1: @"crimson"}) isEqual:@"crimson"],
          @"One selected colour must serve every display");
    // A copy on no display is given one of the least used colours as well.
    Check([pick(@[@"green", @"amber"], nil, @{@1: @"green"}) isEqual:@"amber"],
          @"A copy on no display repeated a colour in use");
  }
  Check([first isEqual:[NSSet setWithArray:three]], @"The first display must pick at random");
  Check(tied.count == 2, @"A tie must be broken at random");
  NSLog(@"Colour choice passed");
}

#pragma mark - Lifecycle

// Replay notifications on only this object. Never post test events to the Mac.
// Another login session's unlock must not stop this session's saver.
static void CheckUnrelatedStops(MatrixV1View *view) {
  NSView *original = Web(view);
  for (id sender in @[@"other-session", NSNull.null, @(getuid())]) {
    id object = sender == NSNull.null ? nil : sender;
    [view matrixScreenUnlocked:[NSNotification notificationWithName:kUnlocked object:object]];
    Check(view.isAnimating && original && Web(view) == original,
          [NSString stringWithFormat:@"An unlock from %@ removed the active view", sender]);
  }
}

static void SimulateUnlock(MatrixV1View *view) {
  NSString *user = [NSString stringWithFormat:@"%u", getuid()];
  [view matrixScreenUnlocked:[NSNotification notificationWithName:kUnlocked object:user]];
}

static void CheckInputPolicy(MatrixV1View *view) {
  NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
  inputAge = 0.5;
  Check(![view matrixShouldReleaseAt:now + 3], @"Input during startup");
  Check(![view matrixShouldReleaseAt:now + 6.5], @"Single input stopped a view");
  Check(![view matrixShouldReleaseAt:now + 7], @"Input sampled twice too soon");
  inputAge = 2.6;
  Check(![view matrixShouldReleaseAt:now + 8.6], @"Same event counted twice");
  inputAge = 0.5;
  Check(![view matrixShouldReleaseAt:now + 11], @"Quiet interval did not reset the check");
  Start(view);
  Check(![view matrixShouldReleaseAt:now + 14], @"A repeat start retained stale input");
  Check([view matrixShouldReleaseAt:now + 17] == !view.isPreview, @"Wrong idle decision");
  inputAge = 0;
  Check(![view matrixShouldReleaseAt:now + 20], @"No timing data must keep drawing");
  inputAge = INFINITY;
  Start(view);
}

static void CheckMode(Class probe, BOOL preview) {
  Store(@{});
  MatrixV1View *view = MakeCopy(probe, preview ? NSMakeSize(320, 180) : NSMakeSize(1000, 620),
                                preview, nil);
  Check(!view.matrixColour, @"A stopped copy has no colour");
  Start(view);
  WKWebView *web = Web(view);
  Start(view);
  Check(view.isAnimating && view.subviews.count == 1 && Web(view) == web &&
            [web isKindOfClass:WKWebView.class],
        @"Expected exactly one active web view after a repeat start");
  Check(fabs(view.animationTimeInterval - 0.1) < 1e-9, @"Expected ten frames a second");
  Check(![view hitTest:NSMakePoint(1, 1)], @"Must leave input to the host");
  CheckInputPolicy(view);
  Check(Web(view) == web, @"Repeat starts replaced the page");
  CheckPage(web, @"green");
  NSDictionary *look = @{@"size": @8, @"glow": @100, @"speed": @100, @"mirror": @YES,
                         @"colour": @"#00ff00", @"preview": @(preview), @"scripts": CharacterNames()};
  Check([PageSettings(web) isEqual:look], @"The page did not receive the settings");
  Check([Evaluate(web, @"window.matrixNative === true && typeof advanceMatrix === 'function' && "
                       "typeof matrixSettings.mirror === 'boolean' && "
                       "typeof matrixSettings.preview === 'boolean'") boolValue],
        @"The page is not driven by the host");

  [view.window setContentSize:NSMakeSize(720, 400)];
  [view.window.contentView layoutSubtreeIfNeeded];
  Check(NSEqualRects(web.frame, view.bounds), @"Web view did not resize");
  WaitFor(^BOOL { return [Evaluate(web, @"innerWidth===720 && innerHeight===400") boolValue]; },
          4, @"Page did not resize");
  CheckPage(web, @"green");
  NSString *const frame = @"matrixRedraw(), matrix.toDataURL()";
  NSString *before = Evaluate(web, frame);
  WaitFor(^BOOL { return ![before isEqual:Evaluate(web, frame)]; }, 5, @"Rain froze");
  // 8-point glyphs in 720 by 400. A preview shows the full-screen look in
  // miniature instead: the glyphs shrink with the frame.
  NSString *grid = preview
      ? @"screen.height > 400 && matrixGrid.rows > 12 && matrixGrid.rows === "
         "Math.ceil(400 / (8 * 400 / screen.height))"
      : @"matrixGrid.cols === 125 && matrixGrid.rows === 50";
  Check([Evaluate(web, grid) boolValue], @"Wrong glyph size for this kind of copy");
  if (preview) {
    SaveEvidence(CanvasImage(web), @"preview.png");
    SimulateUnlock(view);
    Check(view.isAnimating && Web(view) == web, @"Unlock removed the preview");
  } else {
    SaveEvidence(CanvasImage(web), @"canvas.png");
    // A lost GPU context comes back, and the rain goes on.
    Evaluate(web, @"window.lose = matrix.getContext('webgl2').getExtension('WEBGL_lose_context');"
                   "lose.loseContext(); setTimeout(() => lose.restoreContext(), 200); void 0");
    WaitFor(^BOOL {
      return ![Evaluate(web, @"matrix.getContext('webgl2').isContextLost()") boolValue];
    }, 4, @"The GPU context did not come back");
    CheckPage(web, @"green");
    NSString *restored = Evaluate(web, frame);
    WaitFor(^BOOL { return ![restored isEqual:Evaluate(web, frame)]; }, 5,
            @"Rain froze after the GPU context came back");
    // A context that stays lost gives way to the 2D canvas after about two
    // seconds of ticks.
    NSDate *lostAt = NSDate.date;
    Evaluate(web, @"matrix.getContext('webgl2').getExtension('WEBGL_lose_context')"
                   ".loseContext(); void 0");
    CheckFellBack(view, lostAt, @"A GPU context that stayed lost kept the canvas black");
    // WebKit reports a lost renderer to the delegate, which must load the page again.
    NSDate *reloadAt = NSDate.date;
    Evaluate(web, @"window.beforeReload = true; void 0");
    [web.navigationDelegate webViewWebContentProcessDidTerminate:web];
    WaitFor(^BOOL {
      return !web.loading && [Evaluate(web, @"typeof beforeReload === 'undefined' && "
                                            "typeof advanceMatrix === 'function'") boolValue];
    }, 8, @"The page was not loaded again after its process ended");
    CheckPage(web, @"green");
    CheckRendererLogged(view, @"webgl2", reloadAt);
    // A restore whose shaders no longer build gives way to the 2D canvas.
    NSDate *brokenAt = NSDate.date;
    Evaluate(web, @"(() => { const gl = matrix.getContext('webgl2');"
                   "  const lose = gl.getExtension('WEBGL_lose_context');"
                   "  gl.shaderSource = shader =>"
                   "      WebGL2RenderingContext.prototype.shaderSource.call(gl, shader, 'broken');"
                   "  lose.loseContext(); setTimeout(() => lose.restoreContext(), 200); })()");
    CheckFellBack(view, brokenAt, @"A failed GPU restore kept the canvas black");
    // Where WebGL2 is missing the 2D canvas draws from the start.
    NSDate *hiddenAt = NSDate.date;
    Evaluate(web, @"window.beforeHiding = true; void 0");
    HideWebGL2(web);
    [web reload];
    WaitFor(^BOOL {
      return !web.loading &&
             [Evaluate(web, @"typeof beforeHiding === 'undefined'") boolValue];
    }, 8, @"The page did not load again without WebGL2");
    CheckFellBack(view, hiddenAt, @"The page did not fall back to the 2D canvas");
    CheckUnrelatedStops(view);
    SimulateUnlock(view);
    Check(!view.isAnimating && !view.subviews.count && !view.matrixColour,
          @"Unlock cleanup failed");
  }
  [view stopAnimation];
  Check(!view.isAnimating && !view.subviews.count && !web.navigationDelegate &&
            !view.matrixColour,
        @"Stop failed");
  Start(view);
  Check(Web(view) != web, @"Expected fresh web view");
  CheckPage(Web(view), @"green");
  if (preview) {
    // The smallest glyphs keep the full-screen grid too, however fine it gets.
    Store(@{MatrixV1GlyphSizeKey: @8});
    Start(view);
    CheckPage(Web(view), @"green");
    Check([Evaluate(Web(view), @"matrixGrid.rows > 100 && matrixGrid.rows === "
                               "Math.ceil(400 / (8 * 400 / screen.height))") boolValue],
          @"A preview hid the smallest glyph size");
    SaveEvidence(CanvasImage(Web(view)), @"preview-small.png");
    Store(@{});
  }
  CloseWindows();
  NSLog(@"%@ passed", preview ? @"Preview" : @"Full-size");
}

#pragma mark - Character alphabets

static void CheckCharacters(Class probe) {
  for (NSString *name in CharacterNames()) {
    Store(@{MatrixV1CharactersKey: @[name], MatrixV1GlyphSizeKey: @34,
            MatrixV1MirrorKey: @NO, MatrixV1GlowKey: @0});
    MatrixV1View *view = MakeCopy(probe, NSMakeSize(720, 400), NO, nil);
    Start(view);
    WKWebView *web = Web(view);
    CheckPage(web, @"green");
    Check([PageSettings(web)[@"scripts"] isEqual:@[name]], @"Wrong selected script on page");
    // Capture a fresh actual renderer atlas and every glyph it draws.
    NSDictionary *drawn = Evaluate(web,
        @"(() => { const create = document.createElement.bind(document);"
         "  const glyphs = []; let atlas;"
         "  document.createElement = tag => { const canvas = create(tag);"
         "    if (tag === 'canvas' && !atlas) { atlas = canvas;"
         "      const pen = canvas.getContext('2d'); const text = pen.fillText.bind(pen);"
         "      pen.fillText = (char, ...args) => { glyphs.push(char); text(char, ...args); }; }"
         "    return canvas; };"
         "  try { MatrixV1.start(window); advanceMatrix();"
         "    return {glyphs, image: atlas.toDataURL().split(',')[1],"
         "      expected: MatrixV1.buildBag(matrixSettings.scripts).unique};"
         "  } finally { document.createElement = create; } })()");
    Check([drawn[@"glyphs"] isEqual:drawn[@"expected"]] && [drawn[@"glyphs"] count] > 0,
          @"A single-set renderer drew another alphabet");
    NSData *image = [[NSData alloc] initWithBase64EncodedString:drawn[@"image"] options:0];
    SaveEvidence(image, [NSString stringWithFormat:@"characters-%@.png", name]);
    CloseWindows();
  }
  Store(@{});
  NSLog(@"Characters passed");
}

#pragma mark - Settings reach the page

static void CheckLook(Class probe) {
  NSDictionary *stored = @{
    MatrixV1GlyphSizeKey: @20, MatrixV1GlowKey: @0, MatrixV1SpeedKey: @200,
    MatrixV1MirrorKey: @NO, MatrixV1ColoursKey: @[@"amber"],
    MatrixV1CharactersKey: @[@"hebrew"],
  };
  Store(stored);
  MatrixV1View *view = MakeCopy(probe, NSMakeSize(1000, 620), NO, nil);
  Start(view);
  WKWebView *web = Web(view);
  Check(fabs(view.animationTimeInterval - 0.05) < 1e-9, @"Speed did not set the frame rate");
  Check([view.matrixColour isEqual:@"amber"], @"Wrong colour name");
  NSDictionary *look = @{@"size": @20, @"glow": @0, @"speed": @200, @"mirror": @NO,
                         @"colour": @"#ffb000", @"preview": @NO, @"scripts": @[@"hebrew"]};
  Check([PageSettings(web) isEqual:look], @"The page did not receive the stored settings");
  CheckPage(web, @"amber");
  Check([Evaluate(web, @"matrixGrid.cols === 69 && matrixGrid.rows === 31") boolValue],
        @"Glyph size did not set the grid");
  Check([Evaluate(web, @"MatrixV1.readSettings(matrixSettings).scripts.join() === 'hebrew' && "
                       "MatrixV1.buildBag(matrixSettings.scripts).unique.every(c => "
                       "c.codePointAt(0) >= 0x05D0 && c.codePointAt(0) <= 0x05EA)") boolValue],
        @"A single selected set must exclude every other script");
  SaveEvidence(CanvasImage(web), @"canvas-amber.png");

  // Stored again unchanged, nothing restarts.
  Store(stored);
  Start(view);
  [NSNotificationCenter.defaultCenter postNotificationName:MatrixV1SettingsChanged object:nil];
  Check(Web(view) == web, @"Unchanged settings replaced the page");

  NSMutableDictionary *changed = [stored mutableCopy];
  changed[MatrixV1ColoursKey] = @[@"crimson"];
  Store(changed);
  Start(view);
  Check(Web(view) != web && view.isAnimating && view.subviews.count == 1,
        @"A repeat start ignored new settings");
  CheckPage(Web(view), @"crimson");

  // The options sheet announces a save inside the host process.
  web = Web(view);
  changed[MatrixV1ColoursKey] = @[@"ice"];
  changed[MatrixV1SpeedKey] = @50;
  Store(changed);
  [NSNotificationCenter.defaultCenter postNotificationName:MatrixV1SettingsChanged object:nil];
  Detach(view);
  Check(Web(view) != web && fabs(view.animationTimeInterval - 0.2) < 1e-9,
        @"A running copy ignored saved options");
  CheckPage(Web(view), @"ice");

  [view stopAnimation];
  changed[MatrixV1ColoursKey] = @[@"violet"];
  Store(changed);
  [NSNotificationCenter.defaultCenter postNotificationName:MatrixV1SettingsChanged object:nil];
  Check(!view.isAnimating && !view.subviews.count, @"Saved options started a stopped copy");
  Start(view);
  CheckPage(Web(view), @"violet");
  changed[MatrixV1ColoursKey] = @[@"pink"];
  Store(changed);
  Start(view);
  CheckPage(Web(view), @"pink");
  CloseWindows();
  Store(@{});
  NSLog(@"Look settings passed");
}

#pragma mark - Displays

static NSSet<NSString *> *Colours(NSArray<MatrixV1View *> *copies) {
  NSMutableSet<NSString *> *colours = [NSMutableSet set];
  for (MatrixV1View *copy in copies) {
    Check(copy.matrixColour != nil, @"A running copy has no colour");
    [colours addObject:copy.matrixColour];
  }
  return colours;
}

static void CheckDisplays(Class probe) {
  Store(@{MatrixV1ColoursKey: @[@"green", @"amber", @"ice"]});
  // Like the host on a three-display Mac: more than one copy on the built-in
  // display and a copy on each other display.
  MatrixV1View *standby = MakeCopy(probe, NSMakeSize(1512, 982), NO, @1);
  NSArray<MatrixV1View *> *displays = @[
    MakeCopy(probe, NSMakeSize(1920, 1080), NO, @2), MakeCopy(probe, NSMakeSize(1512, 982), NO, @1),
    MakeCopy(probe, NSMakeSize(1920, 1080), NO, @3),
  ];
  NSArray<MatrixV1View *> *all = [@[standby] arrayByAddingObjectsFromArray:displays];
  for (int round = 0; round < 3; round++) {
    for (MatrixV1View *copy in all) Start(copy);
    Check(Colours(displays).count == 3, @"Three displays did not get three colours");
    Check([standby.matrixColour isEqual:displays[1].matrixColour],
          @"Two copies on one display differ");
    if (round < 2) {
      for (MatrixV1View *copy in all) [copy stopAnimation];
    }
  }
  Check(Web(standby) && Web(displays[0]) != Web(displays[2]),
        @"Displays must have separate renderers");
  for (MatrixV1View *copy in all) {
    WKWebView *web = Web(copy);
    CheckPage(web, copy.matrixColour);
    Check([PageSettings(web)[@"colour"] isEqual:[probe matrixHexForColour:copy.matrixColour]],
          @"A page was given another copy's colour");
    Check([Evaluate(web, @"document.hidden") boolValue], @"Test window must be occluded");
    Evaluate(web, @"window.ticks = []; window.began = performance.now();"
                   "const tick = window.advanceMatrix;"
                   "window.advanceMatrix = () => {"
                   "  tick(); ticks.push(performance.now() - began); };"
                   "void 0");
  }
  Evaluate(Web(displays[0]), @"window.testOneDisplay = true; void 0");
  Check([Evaluate(Web(displays[2]), @"typeof window.testOneDisplay === 'undefined'") boolValue],
        @"Display pages shared state");

  // Do not query JavaScript during the run: a query could wake a suspended
  // page and mask a freeze.
  Run(12);
  for (MatrixV1View *copy in all) {
    CheckUnrelatedStops(copy);
    WKWebView *web = Web(copy);
    NSArray<NSNumber *> *stats = Evaluate(web,
        @"(() => { const end = performance.now() - began; const times = [0, ...ticks, end];"
         "const gaps = times.slice(1).map((t, i) => t - times[i]);"
         "return [ticks.length, Math.max(...gaps), end]; })()");
    double rate = stats[0].doubleValue * 1000 / stats[2].doubleValue;
    NSLog(@"%.0fx%.0f %@: %.2f frames a second, longest gap %.0f ms over %.1f s",
          web.bounds.size.width, web.bounds.size.height, copy.matrixColour, rate,
          stats[1].doubleValue, stats[2].doubleValue / 1000);
    Check(rate >= 9.3 && rate <= 10.3 && stats[1].doubleValue < 1000,
          @"Wrong cadence or stalled animation in an occluded window");
  }
  for (MatrixV1View *copy in displays) {
    WKWebView *web = Web(copy);
    NSData *first = PageImage(web);
    Run(0.5);
    Check(![first isEqual:PageImage(web)], @"Composited view did not advance");
    SaveEvidence(first, [NSString stringWithFormat:@"display-%@-%@.png",
                                                   [copy matrixDisplayKey], copy.matrixColour]);
  }

  // Fewer colours than displays: every colour is used and none three times.
  Store(@{MatrixV1ColoursKey: @[@"crimson", @"violet"]});
  [NSNotificationCenter.defaultCenter postNotificationName:MatrixV1SettingsChanged object:nil];
  for (MatrixV1View *copy in all) Detach(copy);
  Check([Colours(displays) isEqual:[NSSet setWithArray:@[@"crimson", @"violet"]]] &&
            [standby.matrixColour isEqual:displays[1].matrixColour],
        @"Two colours were not shared across three displays");
  for (MatrixV1View *copy in displays) CheckPage(Web(copy), copy.matrixColour);
  Store(@{MatrixV1ColoursKey: @[@"ice"]});
  for (MatrixV1View *copy in all) Start(copy);
  Check([Colours(all) isEqual:[NSSet setWithObject:@"ice"]], @"One colour must fill every display");

  // A copy whose window moves to another display takes that display's colour.
  Store(@{MatrixV1ColoursKey: @[@"green", @"amber", @"ice"]});
  for (MatrixV1View *copy in all) Start(copy);
  Check(Colours(displays).count == 3, @"New colours were not dealt out");
  WKWebView *moved = Web(displays[2]);
  SetDisplay(displays[2], @2);
  WaitFor(^BOOL { return Web(displays[2]) != moved; }, 3, @"A moved copy kept its old page");
  Detach(displays[2]);
  Check([displays[2].matrixColour isEqual:displays[0].matrixColour],
        @"A moved copy ignored its new display's colour");
  CheckPage(Web(displays[2]), displays[2].matrixColour);

  // Stopped copies on a display do not hide the colour of one that is drawing there.
  for (int i = 0; i < 6; i++) MakeCopy(probe, NSMakeSize(64, 36), NO, @1);
  MatrixV1View *extra = MakeCopy(probe, NSMakeSize(640, 360), NO, @1);
  Start(extra);
  Check([extra.matrixColour isEqual:displays[1].matrixColour],
        @"A stopped copy hid its display's colour");
  [extra stopAnimation];

  // A stopped copy gives its colour back: the next new display can take it.
  NSMutableSet<NSString *> *spare = [NSMutableSet setWithArray:@[@"green", @"amber", @"ice"]];
  [spare minusSet:Colours(displays)];
  MatrixV1View *fourth = MakeCopy(probe, NSMakeSize(640, 360), NO, @4);
  Start(fourth);
  Check([spare isEqual:[NSSet setWithObject:fourth.matrixColour]],
        @"A new display passed over the free colour");
  [fourth stopAnimation];
  [displays[0] stopAnimation];
  [displays[2] stopAnimation];
  Start(fourth);
  Check(![fourth.matrixColour isEqual:displays[1].matrixColour],
        @"A new display repeated a colour while others were free");

  for (MatrixV1View *copy in all) {
    SimulateUnlock(copy);
    Check(!copy.isAnimating && !copy.subviews.count, @"Full-size view remained after unlock");
  }
  CloseWindows();
  Store(@{});
  NSLog(@"Displays passed");
}

#pragma mark - Copies on no display

// macOS can start a copy before its window is on a display. Such a copy
// must not hold back a colour, and joins its display once it has one.
static void CheckCopiesOffDisplay(Class probe) {
  Store(@{MatrixV1ColoursKey: @[@"green", @"amber"]});
  NSSize small = NSMakeSize(64, 36);
  MatrixV1View *roamer = MakeCopy(probe, small, NO, nil);
  MatrixV1View *second = MakeCopy(probe, small, NO, @2);
  MatrixV1View *third = MakeCopy(probe, small, NO, @3);
  void (^move)(NSNumber *) = ^(NSNumber *display) {
    WKWebView *page = Web(roamer);
    SetDisplay(roamer, display);
    WaitFor(^BOOL { return Web(roamer) != page; }, 3, @"A copy ignored its change of display");
    Detach(roamer);
  };
  Start(roamer);
  WKWebView *page = Web(roamer);
  Run(0.5);
  Check(Web(roamer) == page, @"A copy on no display kept restarting");
  Start(roamer);
  Check(Web(roamer) == page, @"A repeat start replaced the page of a copy on no display");
  // Were the roamer's colour held back, the two displays would repeat each
  // other in half the rounds.
  for (int round = 0; round < 10; round++) {
    Start(second);
    Start(third);
    Check(![second.matrixColour isEqual:third.matrixColour],
          @"A copy on no display held back a colour");
    move(@2);
    Check([roamer.matrixColour isEqual:second.matrixColour],
          @"A copy did not take the colour of the display it reached");
    [second stopAnimation];
    [third stopAnimation];
    move(nil);
  }
  CloseWindows();
  Store(@{});
  NSLog(@"Copies on no display passed");
}

#pragma mark - One colour for every display

static void Announce(NSDictionary<NSString *, id> *stored, NSArray<MatrixV1View *> *copies) {
  Store(stored);
  [NSNotificationCenter.defaultCenter postNotificationName:MatrixV1SettingsChanged object:nil];
  for (MatrixV1View *copy in copies) Detach(copy);
}

static void CheckSameColour(Class probe) {
  NSArray<NSString *> *every = [probe matrixColourNames];
  NSDictionary *together = @{MatrixV1ColoursKey: every, MatrixV1SameColourKey: @YES};
  NSDictionary *apart = @{MatrixV1ColoursKey: every};
  NSSize small = NSMakeSize(64, 36);
  NSArray<MatrixV1View *> *displays = @[
    MakeCopy(probe, small, NO, @1), MakeCopy(probe, small, NO, @2), MakeCopy(probe, small, NO, @3),
  ];
  // With the standby copy on the first display and a copy on no display yet.
  MatrixV1View *roamer = MakeCopy(probe, small, NO, nil);
  NSArray<MatrixV1View *> *all =
      [displays arrayByAddingObjectsFromArray:@[MakeCopy(probe, small, NO, @1), roamer]];

  // Every showing picks its colour afresh. Six colours leave eight showings
  // alike once in 279,936 runs.
  Store(together);
  NSMutableSet<NSString *> *shown = [NSMutableSet set];
  for (int round = 0; round < 8; round++) {
    for (MatrixV1View *copy in all) Start(copy);
    Check(Colours(all).count == 1, @"Copies that share a colour differ");
    [shown unionSet:Colours(all)];
    if (round < 7) {
      for (MatrixV1View *copy in all) [copy stopAnimation];
    }
  }
  Check(shown.count > 1, @"The shared colour was not picked again for a new showing");
  WKWebView *page = Web(roamer);
  SetDisplay(roamer, @2);
  WaitFor(^BOOL { return Web(roamer) != page; }, 3, @"A copy ignored its change of display");
  Detach(roamer);
  Check(Colours(all).count == 1, @"A copy that reached a display left the shared colour");
  for (MatrixV1View *copy in all) {
    Check([PageSettings(Web(copy))[@"colour"] isEqual:[probe matrixHexForColour:copy.matrixColour]],
          @"A page was not given the shared colour");
  }

  // Fewer colours ticked while it shows: the copies still agree.
  Announce(@{MatrixV1ColoursKey: @[@"crimson", @"violet"], MatrixV1SameColourKey: @YES}, all);
  Check(Colours(all).count == 1 &&
            [@[@"crimson", @"violet"] containsObject:roamer.matrixColour],
        @"Copies disagreed after the ticked colours changed");
  for (MatrixV1View *copy in all) [copy stopAnimation];

  // Switched off while it shows, the displays take colours of their own;
  // switched on, they agree on a colour picked afresh.
  Store(apart);
  for (MatrixV1View *copy in displays) Start(copy);
  [shown removeAllObjects];
  for (int round = 0; round < 8; round++) {
    Announce(together, displays);
    Check(Colours(displays).count == 1, @"Displays differ after switching to one colour");
    [shown unionSet:Colours(displays)];
    Announce(apart, displays);
    Check(Colours(displays).count == 3, @"Displays share after switching one colour off");
  }
  Check(shown.count > 1, @"Switching to one colour reused an old pick");
  CloseWindows();
  Store(@{});
  NSLog(@"Same colour passed");
}

#pragma mark - Hidden copies

static void CheckHiddenCopies(Class probe) {
  // Preview, display, visible, covered seconds, other visible, expected draw.
  NSArray<NSArray<NSNumber *> *> *cases = @[
    @[@NO, @YES, @NO, @0, @YES, @YES],
    @[@NO, @YES, @NO, @0.99, @YES, @YES],
    @[@NO, @YES, @NO, @1, @YES, @NO],
    @[@NO, @YES, @NO, @2, @YES, @NO],
    @[@NO, @YES, @YES, @2, @YES, @YES],
    @[@NO, @YES, @NO, @2, @NO, @YES],
    @[@YES, @YES, @NO, @2, @YES, @YES],
    @[@NO, @NO, @NO, @2, @YES, @YES],
  ];
  for (NSArray<NSNumber *> *row in cases) {
    Check([probe matrixShouldDrawPreview:row[0].boolValue hasDisplay:row[1].boolValue
                                visible:row[2].boolValue anotherVisible:row[4].boolValue
                         secondsCovered:row[3].doubleValue] == row[5].boolValue,
          @"Hidden copies: pure visibility rule");
  }
  Store(@{});
  NSSize size = NSMakeSize(320, 180);
  MatrixV1View *front = MakeCopy(probe, size, NO, @1);
  MatrixV1View *back = MakeCopy(probe, size, NO, @1);
  MatrixV1View *preview = MakeCopy(probe, size, YES, @1);
  MatrixV1View *alone = MakeCopy(probe, size, NO, @2);
  SetVisible(front, YES);
  SetVisible(back, YES);
  for (MatrixV1View *copy in @[front, back, preview, alone]) Start(copy);
  NSString *colour = back.matrixColour;
  Check(Web(back) != nil, @"Hidden copies: start must create a page");
  SetVisible(back, YES);
  WKWebView *oldPage = Web(back);
  CheckPage(oldPage, colour);
  Evaluate(oldPage, @"window.hiddenTicks = 0; const oldTick = window.advanceMatrix;"
                     "window.advanceMatrix = () => { oldTick(); hiddenTicks++; }; void 0");
  SetVisible(back, NO);
  [back animateOneFrame];
  Run(1.4);
  Check(!Web(back) && back.isAnimating && Web(front) && Web(preview) && Web(alone),
        @"Hidden copies: suppression, preview or other-display fallback");
  NSNumber *ticks = Evaluate(oldPage, @"hiddenTicks");
  Run(0.3);
  Check([Evaluate(oldPage, @"hiddenTicks") isEqual:ticks],
        @"Hidden copies: removed page kept advancing");
  oldPage = nil;
  Check([back.matrixColour isEqual:colour] && [front.matrixColour isEqual:colour],
        @"Hidden copies: suppression changed colours");
  CheckPage(Web(front), colour);
  NSData *before = CanvasImage(Web(front));
  Run(0.3);
  Check(![before isEqual:CanvasImage(Web(front))], @"Hidden copies: visible rain froze");

  SetVisible(front, NO);
  [back animateOneFrame];
  Check(Web(back) != nil, @"Hidden copies: fallback must resume immediately");
  CheckPage(Web(back), colour);
  SetVisible(preview, YES);
  [back animateOneFrame];
  Check(Web(back) != nil, @"Hidden copies: a visible preview stood in for the display");
  SetVisible(preview, NO);
  SetVisible(front, YES);
  [back animateOneFrame];
  WKWebView *resumed = Web(back);
  Check(resumed != nil, @"Hidden copies: a resumed copy yielded without a new grace");
  // A visible copy whose report flickers must not rebuild the hidden one's page.
  for (int i = 0; i < 15; i++) {
    SetVisible(front, i % 2 == 1);
    [back animateOneFrame];
    Run(0.1);
  }
  Check(Web(back) == resumed, @"Hidden copies: visibility flicker rebuilt a page");
  SetVisible(front, YES);
  [back animateOneFrame];
  Run(1.3);
  Check(!Web(back), @"Hidden copies: covered copy did not yield after a steady second");
  SetVisible(back, YES);
  [back animateOneFrame];
  Check(Web(back) != nil, @"Hidden copies: visible copy must resume immediately");
  CheckPage(Web(back), colour);
  SetVisible(front, NO);
  [front animateOneFrame];
  Run(1.3);
  Check(!Web(front) && Web(back), @"Hidden copies: visible swap did not swap drawing");

  WKWebView *page = Web(back);
  SetVisible(front, YES);
  [front animateOneFrame];
  SetVisible(back, NO);
  [back animateOneFrame];
  Run(0.25);
  SetVisible(back, YES);
  [back animateOneFrame];
  Check(Web(back) == page, @"Hidden copies: short hidden blip tore down the page");
  SetVisible(back, NO);
  [back animateOneFrame];
  Run(0.8);
  Check(Web(back) == page, @"Hidden copies: grace did not reset after visibility");
  Run(0.5);
  Check(!Web(back), @"Hidden copies: hidden copy did not yield after grace");

  [back stopAnimation];
  Check(!back.isAnimating && !back.matrixColour, @"Hidden copies: hidden stop failed");
  Start(back);
  Check(Web(back) && back.isAnimating, @"Hidden copies: hidden restart failed");
  Run(1.3);
  Check(!Web(back), @"Hidden copies: restarted hidden copy did not yield");
  Store(@{MatrixV1GlyphSizeKey: @20, MatrixV1CharactersKey: @[@"greek"]});
  [NSNotificationCenter.defaultCenter postNotificationName:MatrixV1SettingsChanged object:nil];
  for (MatrixV1View *copy in @[front, back, preview, alone]) Detach(copy);
  Run(1.3);
  Check(!Web(back), @"Hidden copies: changed settings defeated suppression");
  SetVisible(back, YES);
  [back animateOneFrame];
  Check(Web(back) != nil, @"Hidden copies: settings copy did not resume immediately");
  NSDictionary *look = PageSettings(Web(back));
  Check([look[@"size"] isEqual:@20] && [look[@"scripts"] isEqual:@[@"greek"]],
        @"Hidden copies: settings did not reach resumed page");
  SetVisible(back, NO);
  [back animateOneFrame];
  Run(1.3);
  Check(!Web(back), @"Hidden copies: expected suppression before repeat start");
  NSString *keptColour = back.matrixColour;
  Start(back);
  Check(!Web(back) && back.isAnimating && [back.matrixColour isEqual:keptColour],
        @"Hidden copies: repeat start gave a hidden copy its page back");
  SetDisplay(back, nil);
  [back animateOneFrame];
  Detach(back);
  Check(Web(back) && back.isAnimating, @"Hidden copies: leaving display did not resume");
  SetDisplay(back, @1);
  [back animateOneFrame];
  Detach(back);
  Run(1.3);
  Check(!Web(back), @"Hidden copies: returning to display did not yield");
  SimulateUnlock(back);
  Check(!back.isAnimating && !back.matrixColour, @"Hidden copies: unlock did not stop");
  [back animateOneFrame];
  Check(!Web(back), @"Hidden copies: stopped frame recreated page");
  CloseWindows();
  Store(@{});
  NSLog(@"Hidden copies passed");
}

#pragma mark - Options sheet

static NSView *Find(NSView *root, NSString *identifier) {
  if ([root.identifier isEqual:identifier]) return root;
  for (NSView *child in root.subviews) {
    NSView *found = Find(child, identifier);
    if (found) return found;
  }
  return nil;
}

static id Control(NSWindow *sheet, NSString *identifier) {
  NSView *control = Find(sheet.contentView, identifier);
  Check(control != nil, [@"Missing control " stringByAppendingString:identifier]);
  return control;
}

static void Slide(NSWindow *sheet, NSString *key, double value) {
  NSSlider *slider = Control(sheet, key);
  slider.doubleValue = value;
  [slider sendAction:slider.action to:slider.target];
}

static void Click(NSWindow *sheet, NSString *identifier) {
  [(NSButton *)Control(sheet, identifier) performClick:nil];
}

static BOOL Ticked(NSWindow *sheet, NSString *identifier) {
  return ((NSButton *)Control(sheet, identifier)).state == NSControlStateValueOn;
}

/// What the sheet's controls show, in the form of a settings dictionary.
static NSDictionary *Shown(NSWindow *sheet) {
  NSMutableArray<NSString *> *colours = [NSMutableArray array];
  for (NSString *name in [saverClass matrixColourNames]) {
    if (Ticked(sheet, [@"Colour-" stringByAppendingString:name])) [colours addObject:name];
  }
  NSMutableDictionary *shown = [NSMutableDictionary dictionary];
  for (NSString *key in @[MatrixV1GlyphSizeKey, MatrixV1GlowKey, MatrixV1SpeedKey]) {
    NSSlider *slider = Control(sheet, key);
    shown[key] = @(slider.integerValue);
    NSTextField *value = Control(sheet, [key stringByAppendingString:@"Value"]);
    NSString *label = value.stringValue;
    NSString *unit = [key isEqual:MatrixV1GlyphSizeKey] ? @" pt" : @"%";
    Check([label isEqual:[NSString stringWithFormat:@"%ld%@", (long)slider.integerValue, unit]],
          [@"Value label out of step for " stringByAppendingString:key]);
  }
  for (NSString *key in @[MatrixV1MirrorKey, MatrixV1SameColourKey]) {
    shown[key] = Ticked(sheet, key) ? @YES : @NO;
  }
  NSMutableArray<NSString *> *characters = [NSMutableArray array];
  for (NSString *name in CharacterNames()) {
    if (Ticked(sheet, [@"Characters-" stringByAppendingString:name])) [characters addObject:name];
  }
  shown[MatrixV1CharactersKey] = characters;
  shown[MatrixV1ColoursKey] = colours;
  return shown;
}

static void Leaves(NSView *view, NSMutableArray<NSView *> *leaves) {
  if ([view isKindOfClass:NSControl.class]) {
    [leaves addObject:view];
  } else {
    for (NSView *child in view.subviews) Leaves(child, leaves);
  }
}

/// Every control is inside the sheet, shows all of its text and overlaps no other.
static void CheckSheetLayout(NSWindow *sheet) {
  NSView *content = sheet.contentView;
  [content layoutSubtreeIfNeeded];
  NSMutableArray<NSView *> *leaves = [NSMutableArray array];
  Leaves(content, leaves);
  Check(leaves.count == 3 + 3 + 3 + 1 + 6 + 1 + 1 + 1 + 3 + 10, @"Unexpected number of controls");
  NSArray<NSString *> *titles = @[
    @"Latin A–Z", @"Digits, symbols", @"Katakana", @"Cyrillic", @"Greek", @"Kanji",
    @"Hangul", @"Devanagari", @"Hebrew",
  ];
  NSMutableArray<NSValue *> *frames = [NSMutableArray array];
  for (NSUInteger i = 0; i < CharacterNames().count; i++) {
    NSButton *box = Control(sheet, [@"Characters-" stringByAppendingString:CharacterNames()[i]]);
    Check([box.title isEqual:titles[i]], @"Wrong character label");
    NSRect frame = [box convertRect:box.bounds toView:content];
    if (i % 3) {
      NSRect previous = frames.lastObject.rectValue;
      Check(fabs(NSMidY(frame) - NSMidY(previous)) < 1 && NSMinX(frame) > NSMaxX(previous),
            @"Character sets must have three controls per row in canonical order");
    } else if (i) {
      Check(NSMaxY(frame) < NSMinY(frames[i - 3].rectValue),
            @"Character rows must descend in canonical order");
    }
    [frames addObject:[NSValue valueWithRect:frame]];
  }
  // Frames reach a few points past the 20-point margin the text is aligned to.
  NSRect inside = NSInsetRect(content.bounds, 16, 16);
  for (NSView *leaf in leaves) {
    NSRect frame = [leaf convertRect:leaf.bounds toView:content];
    NSString *name = [NSString stringWithFormat:@"%@ at %@ in %@",
                                                leaf.identifier ?: [(NSControl *)leaf stringValue],
                                                NSStringFromRect(frame),
                                                NSStringFromRect(content.bounds)];
    Check(NSContainsRect(inside, frame),
          [@"Outside the sheet's margins: " stringByAppendingString:name]);
    Check(leaf.fittingSize.width <= frame.size.width + 0.5,
          [@"Clipped text: " stringByAppendingString:name]);
    for (NSView *other in leaves) {
      NSRect taken = [other convertRect:other.bounds toView:content];
      Check(other == leaf || !NSIntersectsRect(frame, taken),
            [@"Overlapping control: " stringByAppendingString:name]);
    }
  }
}

// Draws the whole window, frame and background included, without showing it.
static void SaveSheetImage(NSWindow *sheet, NSAppearanceName appearance, NSString *name) {
  sheet.appearance = [NSAppearance appearanceNamed:appearance];
  NSView *frame = sheet.contentView.superview;
  [frame layoutSubtreeIfNeeded];
  [frame displayIfNeeded];
  NSBitmapImageRep *picture = [frame bitmapImageRepForCachingDisplayInRect:frame.bounds];
  [frame cacheDisplayInRect:frame.bounds toBitmapImageRep:picture];
  SaveEvidence([picture representationUsingType:NSBitmapImageFileTypePNG properties:@{}], name);
  sheet.appearance = nil;
}

static void CheckSheet(Class probe) {
  Store(@{});
  MatrixV1View *view = MakeCopy(probe, NSMakeSize(640, 360), NO, nil);
  Start(view);
  Check(view.hasConfigureSheet, @"The saver must offer options");
  __block NSUInteger saves = 0;
  id observer = [NSNotificationCenter.defaultCenter
      addObserverForName:MatrixV1SettingsChanged object:nil queue:nil
              usingBlock:^(__unused NSNotification *note) { saves++; }];

  NSWindow *sheet = view.configureSheet;
  NSDictionary *fallback = [probe matrixDefaultSettings];
  Check([Shown(sheet) isEqual:fallback], @"A new sheet must show the defaults");
  SaveSheetImage(sheet, NSAppearanceNameAqua, @"sheet-light.png");
  SaveSheetImage(sheet, NSAppearanceNameDarkAqua, @"sheet-dark.png");
  CheckSheetLayout(sheet);

  // Sliders settle on their steps.
  Slide(sheet, MatrixV1GlyphSizeKey, 20.4);
  Slide(sheet, MatrixV1GlowKey, 63);
  Slide(sheet, MatrixV1SpeedKey, 260);
  // Several colours can be ticked, and the last one cannot be cleared.
  Click(sheet, @"Colour-violet");
  Click(sheet, @"Colour-amber");
  Click(sheet, @"Colour-green");
  Click(sheet, MatrixV1MirrorKey);
  Click(sheet, MatrixV1SameColourKey);
  for (NSString *name in CharacterNames()) {
    if (![name isEqual:@"hebrew"]) Click(sheet, [@"Characters-" stringByAppendingString:name]);
  }
  Click(sheet, @"Characters-hebrew");
  Check([Shown(sheet)[MatrixV1CharactersKey] isEqual:@[@"hebrew"]],
        @"The last character set must stay ticked");
  NSDictionary *edited = @{
    MatrixV1GlyphSizeKey: @20, MatrixV1GlowKey: @65, MatrixV1SpeedKey: @250,
    MatrixV1MirrorKey: @NO, MatrixV1ColoursKey: @[@"amber", @"violet"],
    MatrixV1SameColourKey: @YES,
    MatrixV1CharactersKey: @[@"hebrew"],
  };
  Check([Shown(sheet) isEqual:edited], @"The controls did not take the edits");
  Click(sheet, @"Colour-amber");
  Click(sheet, @"Colour-violet");
  Check([Shown(sheet)[MatrixV1ColoursKey] isEqual:@[@"violet"]],
        @"The last colour must stay ticked");
  Click(sheet, @"Colour-amber");
  CheckSheetLayout(sheet);

  // Cancel ends the sheet and stores nothing.
  NSWindow *parent = OffscreenWindow(NSMakeSize(700, 500));
  [parent orderBack:nil];
  __block BOOL ended = NO;
  [parent beginSheet:sheet completionHandler:^(__unused NSModalResponse code) { ended = YES; }];
  WaitFor(^BOOL { return sheet.sheetParent == parent; }, 4, @"The sheet did not attach");
  WKWebView *web = Web(view);
  Click(sheet, @"Cancel");
  WaitFor(^BOOL { return ended; }, 4, @"Cancel did not end the sheet");
  Check(saves == 0 && Web(view) == web &&
            [[probe matrixSettingsFromDefaults:testDefaults] isEqual:fallback],
        @"Cancel changed the settings");

  // A sheet opened again shows what is stored, not the cancelled edits.
  sheet = view.configureSheet;
  Check([Shown(sheet) isEqual:fallback], @"Cancelled edits came back");
  Slide(sheet, MatrixV1GlyphSizeKey, 20.4);
  Slide(sheet, MatrixV1GlowKey, 63);
  Slide(sheet, MatrixV1SpeedKey, 260);
  Click(sheet, @"Colour-violet");
  Click(sheet, @"Colour-amber");
  Click(sheet, @"Colour-green");
  Click(sheet, MatrixV1MirrorKey);
  Click(sheet, MatrixV1SameColourKey);
  for (NSString *name in CharacterNames()) {
    if (![name isEqual:@"hebrew"]) Click(sheet, [@"Characters-" stringByAppendingString:name]);
  }
  Click(sheet, @"Characters-hebrew");
  Check([Shown(sheet)[MatrixV1CharactersKey] isEqual:@[@"hebrew"]],
        @"The last character set must stay ticked");
  ended = NO;
  [parent beginSheet:sheet completionHandler:^(__unused NSModalResponse code) { ended = YES; }];
  WaitFor(^BOOL { return sheet.sheetParent == parent; }, 4, @"The sheet did not attach again");
  Click(sheet, @"OK");
  WaitFor(^BOOL { return ended; }, 4, @"OK did not end the sheet");
  Detach(view);
  Check(saves == 1 && [[probe matrixSettingsFromDefaults:testDefaults] isEqual:edited],
        @"OK did not store the edits");
  Check([[testDefaults objectForKey:MatrixV1ColoursKey] isEqual:@[@"amber", @"violet"]] &&
            [[testDefaults objectForKey:MatrixV1SpeedKey] isEqual:@250] &&
            [testDefaults objectForKey:MatrixV1MirrorKey] == (id)kCFBooleanFalse &&
            [testDefaults objectForKey:MatrixV1SameColourKey] == (id)kCFBooleanTrue,
        @"The stored values are not the ones shown");
  // The running copy picks them up at once.
  Check(Web(view) != web && [@[@"amber", @"violet"] containsObject:view.matrixColour] &&
            fabs(view.animationTimeInterval - 0.04) < 1e-9,
        @"A running copy ignored the saved options");
  NSDictionary *look = PageSettings(Web(view));
  Check([look[@"size"] isEqual:@20] && [look[@"glow"] isEqual:@65] &&
            [look[@"mirror"] isEqual:@NO] && [look[@"scripts"] isEqual:@[@"hebrew"]],
        @"The page did not receive the saved options");

  // Defaults only fills in the controls. Shown as a plain window, OK closes it.
  sheet = view.configureSheet;
  Check([Shown(sheet) isEqual:edited], @"A new sheet must show the stored settings");
  Click(sheet, @"Defaults");
  Check([Shown(sheet) isEqual:fallback], @"Defaults did not reset the controls");
  Check([[probe matrixSettingsFromDefaults:testDefaults] isEqual:edited],
        @"Defaults saved before OK");
  [sheet setFrameOrigin:NSMakePoint(-10000, -10000)];
  [sheet orderBack:nil];
  Check(sheet.visible && !sheet.sheetParent, @"Expected a plain window");
  Click(sheet, @"OK");
  Check(!sheet.visible && saves == 2 &&
            [[probe matrixSettingsFromDefaults:testDefaults] isEqual:fallback],
        @"OK did not close a plain window and store the defaults");
  sheet = view.configureSheet;
  [sheet orderBack:nil];
  Click(sheet, @"Cancel");
  Check(!sheet.visible && saves == 2, @"Cancel did not close a plain window");

  [NSNotificationCenter.defaultCenter removeObserver:observer];
  CloseWindows();
  Store(@{});
  NSLog(@"Options sheet passed");
}

#pragma mark - The real surroundings

static void CheckSurroundings(Class saver) {
  MatrixV1View *real = [[saver alloc] initWithFrame:NSMakeRect(0, 0, 320, 180) isPreview:NO];
  MatrixV1View *other = [[saver alloc] initWithFrame:NSMakeRect(0, 0, 320, 180) isPreview:NO];
  Check([real matrixSecondsSinceInput] > 0, @"Unexpected input age");
  Check([[real matrixDefaults] isKindOfClass:ScreenSaverDefaults.class],
        @"Settings must live in the saver's own defaults");
  Check(![real matrixDisplayKey], @"A copy outside a window is on no display");
  Check(![real matrixIsVisible], @"A copy outside a window is hidden");

  NSScreen *screen = NSScreen.screens.firstObject;
  Check(screen != nil, @"These checks need a logged-in session with a display");
  NSRect frame = NSMakeRect(NSMidX(screen.frame), NSMidY(screen.frame), 2, 2);
  NSWindow *window = [[NSWindow alloc] initWithContentRect:frame
                                                 styleMask:NSWindowStyleMaskBorderless
                                                   backing:NSBackingStoreBuffered
                                                     defer:YES];
  window.releasedWhenClosed = NO;
  window.contentView = real;
  Check([real matrixIsVisible] ==
            ((window.occlusionState & NSWindowOcclusionStateVisible) != 0),
        @"Visibility must follow the window occlusion state");
  Check([[real matrixDisplayKey] isEqual:screen.deviceDescription[@"NSScreenNumber"]],
        @"A copy in a window on a display must be keyed by that display");
  window.contentView = other;
  Check([[other matrixDisplayKey] isEqual:[window.screen deviceDescription][@"NSScreenNumber"]] &&
            ![real matrixDisplayKey],
        @"Display keys must follow the window");
  [window close];
  NSLog(@"Surroundings passed");
}

#pragma mark - Thumbnail and measurement

// The picture System Settings shows in its list: 90 by 58 points of small rain.
static void Thumbnail(Class probe, NSArray<NSString *> *arguments) {
  Check(arguments.count == 1, @"thumbnail needs <png>");
  Store(@{MatrixV1GlyphSizeKey: @10});
  MatrixV1View *view = MakeCopy(probe, NSMakeSize(180, 116), NO, nil);
  Start(view);
  CheckPage(Web(view), @"green");
  Check([CanvasImage(Web(view)) writeToFile:arguments[0] atomically:YES],
        @"Could not save the thumbnail");
  CloseWindows();
}

// The most copies the real host was seen to run on a three-display Mac, for
// an outside sampler to measure: four on the built-in display and two on each
// external one.
static void Hold(Class probe, NSArray<NSString *> *arguments) {
  Check(arguments.count == 4 || arguments.count == 5,
        @"hold needs <seconds> <size> <glow> <speed> [none|one]");
  NSString *visible = arguments.count == 5 ? arguments[4] : @"none";
  Check([@[@"none", @"one"] containsObject:visible], @"Invalid visibility mode");
  Store(@{
    MatrixV1GlyphSizeKey: @(arguments[1].integerValue),
    MatrixV1GlowKey: @(arguments[2].integerValue),
    MatrixV1SpeedKey: @(arguments[3].integerValue),
    MatrixV1ColoursKey: [probe matrixColourNames],
  });
  NSMutableArray<MatrixV1View *> *copies = [NSMutableArray array];
  for (NSNumber *display in @[@1, @1, @1, @1, @2, @2, @3, @3]) {
    BOOL builtIn = [display isEqual:@1];
    NSSize size = builtIn ? NSMakeSize(1512, 982) : NSMakeSize(1920, 1080);
    MatrixV1View *copy = MakeCopy(probe, size, NO, display);
    [copies addObject:copy];
  }
  @autoreleasepool {
    for (MatrixV1View *copy in copies) Start(copy);
    for (MatrixV1View *copy in copies) {
      Check(Web(copy) != nil, @"hold: a copy started without a page");
      CheckRain(Web(copy), copy.matrixColour);
      Evaluate(Web(copy), @"window.ticks = 0; const tick = window.advanceMatrix;"
                           "window.advanceMatrix = () => { tick(); ticks++; }; void 0");
    }
  }
  // With "one", the first copy on each display is visible and the rest yield.
  BOOL one = [visible isEqual:@"one"];
  NSMutableSet<NSNumber *> *seen = [NSMutableSet set];
  NSMutableArray<NSNumber *> *draws = [NSMutableArray array];
  for (MatrixV1View *copy in copies) {
    NSNumber *display = [copy matrixDisplayKey];
    BOOL first = ![seen containsObject:display];
    SetVisible(copy, one && first);
    [draws addObject:@(!one || first)];
    [seen addObject:display];
  }
  NSDate *began = NSDate.date;
  printf("started %d\n", getpid());
  fflush(stdout);
  // Match AppKit's event-loop pools so removed web views can actually exit
  // during the sampler's hold, rather than at the end of main's pool.
  while (-began.timeIntervalSinceNow < arguments[0].doubleValue) {
    @autoreleasepool { Run(0.1); }
  }
  NSTimeInterval elapsed = -began.timeIntervalSinceNow;
  NSMutableArray<NSString *> *rates = [NSMutableArray array];
  for (NSUInteger i = 0; i < copies.count; i++) {
    WKWebView *page = Web(copies[i]);
    double ticks = page ? [Evaluate(page, @"ticks") doubleValue] : 0;
    // A copy that stopped, or kept drawing when it should have yielded, would
    // make this a measurement of some other workload.
    Check((page != nil) == draws[i].boolValue && (ticks > 0) == draws[i].boolValue,
          @"hold: a copy did not end in the state its mode expects");
    [rates addObject:[NSString stringWithFormat:@"%.2f", ticks / elapsed]];
  }
  printf("frames_per_second %s\n", [rates componentsJoinedByString:@" "].UTF8String);
  fflush(stdout);
  CloseWindows();
}

#pragma mark - Renderers

/// Stores the look of a seeded frame: green rain at `size` points and `glow`.
static void StoreSeededLook(NSInteger size, NSInteger glow) {
  Store(@{
    MatrixV1GlyphSizeKey: @(size),
    MatrixV1GlowKey: @(glow),
    MatrixV1SpeedKey: @100,
    MatrixV1ColoursKey: @[@"green"],
  });
}

/// Draws `ticks` of seeded rain in the started page of `web`, the same in
/// every build, and returns its PNG with the page's time per tick, scale,
/// canvas size and renderer.
static NSDictionary *SeededFrame(WKWebView *web, NSInteger ticks) {
  WaitFor(^BOOL {
    return web.URL.isFileURL && !web.loading &&
           [Evaluate(web, @"typeof advanceMatrix === 'function'") boolValue];
  }, 8, @"Page did not start");
  NSString *script = [NSString stringWithFormat:
      @"(() => { let seed = 8; Math.random = () => {"
       "  seed = (seed + 0x6D2B79F5) | 0; let t = Math.imul(seed ^ (seed >>> 15), 1 | seed);"
       "  t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;"
       "  return ((t ^ (t >>> 14)) >>> 0) / 4294967296; };"
       "  dispatchEvent(new Event('resize'));"
       "  const began = performance.now();"
       "  for (let i = 0; i < %ld; i++) advanceMatrix();"
       "  const ms = (performance.now() - began) / %ld;"
       "  return JSON.stringify({ms, dpr: devicePixelRatio, w: matrix.width, h: matrix.height,"
       "    renderer: window.matrixRenderer || '2d', url: matrix.toDataURL()}); })()",
      (long)ticks, (long)MAX(1, ticks)];
  NSMutableDictionary *result = [NSJSONSerialization
      JSONObjectWithData:[Evaluate(web, script) dataUsingEncoding:NSUTF8StringEncoding]
                 options:NSJSONReadingMutableContainers error:NULL];
  NSString *url = result[@"url"];
  result[@"png"] = [[NSData alloc] initWithBase64EncodedString:
      [url substringFromIndex:[url rangeOfString:@","].location + 1] options:0];
  return result;
}

// One seeded frame for comparing builds. Saves the canvas and prints the
// page's time per tick.
static void Render(Class probe, NSArray<NSString *> *arguments) {
  Check(arguments.count == 6, @"render needs <png> <size> <glow> <width> <height> <ticks>");
  StoreSeededLook(arguments[1].integerValue, arguments[2].integerValue);
  MatrixV1View *view = MakeCopy(probe, NSMakeSize(arguments[3].doubleValue,
                                                  arguments[4].doubleValue), NO, @1);
  Start(view);
  NSDictionary *result = SeededFrame(Web(view), arguments[5].integerValue);
  Check([result[@"png"] writeToFile:arguments[0] atomically:YES], @"Could not save the render");
  NSString *line =
      [NSString stringWithFormat:@"render ms_per_tick=%.3f scale=%@ canvas=%@x%@ %@",
                                 [result[@"ms"] doubleValue], result[@"dpr"], result[@"w"],
                                 result[@"h"], result[@"renderer"]];
  printf("%s\n", line.UTF8String);
  fflush(stdout);
  CloseWindows();
}

/// The PNG `png` as sRGB bytes, four a pixel.
static NSData *Pixels(NSData *png, NSSize *size) {
  CGImageRef image = [NSBitmapImageRep imageRepWithData:png].CGImage;
  Check(image != NULL, @"Unreadable frame");
  size_t width = CGImageGetWidth(image), height = CGImageGetHeight(image);
  NSMutableData *pixels = [NSMutableData dataWithLength:4 * width * height];
  CGColorSpaceRef sRGB = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  CGContextRef context = CGBitmapContextCreate(pixels.mutableBytes, width, height, 8, 4 * width,
                                               sRGB, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
  CGContextDrawImage(context, CGRectMake(0, 0, width, height), image);
  CGContextRelease(context);
  CGColorSpaceRelease(sRGB);
  *size = NSMakeSize(width, height);
  return pixels;
}

/// The two renderers' seeded frames of one look, compared pixel by pixel. A
/// pixel's difference is that of its most different channel.
static void CheckRenderersAgree(Class probe, NSString *name, NSInteger size, BOOL preview,
                                NSSize frame, double over2Bound, double over32Bound) {
  StoreSeededLook(size, 100);
  NSData *images[2];
  NSString *const renderers[2] = {@"webgl2", @"2d"};
  for (int i = 0; i < 2; i++) {
    MatrixV1View *view = MakeCopy(probe, frame, preview, @1);
    Start(view);
    WKWebView *web = Web(view);
    if (i == 1) {
      WaitFor(^BOOL { return !web.loading; }, 8, @"Local page did not load");
      HideWebGL2(web);
      [web reload];
      WaitFor(^BOOL {
        return !web.loading && [Evaluate(web, @"window.matrixRenderer === '2d'") boolValue];
      }, 8, @"The page did not fall back to the 2D canvas");
    }
    NSDictionary *result = SeededFrame(web, 20);
    Check([result[@"renderer"] isEqual:renderers[i]],
          [NSString stringWithFormat:@"%@ drew with %@, not %@", name, result[@"renderer"],
                                     renderers[i]]);
    images[i] = result[@"png"];
    SaveEvidence(images[i], [NSString stringWithFormat:@"renderers-%@-%@.png", name,
                                                       renderers[i]]);
    CloseWindows();
  }
  NSSize gpuSize, flatSize;
  NS_VALID_UNTIL_END_OF_SCOPE NSData *gpuPixels = Pixels(images[0], &gpuSize);
  NS_VALID_UNTIL_END_OF_SCOPE NSData *flatPixels = Pixels(images[1], &flatSize);
  const uint8_t *gpu = gpuPixels.bytes, *flat = flatPixels.bytes;
  Check(NSEqualSizes(gpuSize, flatSize) && gpuSize.width > 0,
        [name stringByAppendingString:@": the renderers drew different sizes"]);
  NSUInteger count = (NSUInteger)(gpuSize.width * gpuSize.height), over2 = 0, over32 = 0;
  int most = 0;
  for (NSUInteger i = 0; i < count; i++) {
    int difference = 0;
    for (int c = 0; c < 3; c++) difference = MAX(difference, abs(gpu[4 * i + c] - flat[4 * i + c]));
    most = MAX(most, difference);
    over2 += difference > 2;
    over32 += difference > 32;
  }
  NSString *figures = [NSString stringWithFormat:
      @"%@ %.0fx%.0f: %.3f%% of pixels over 2 levels (bound %.2f%%), %.4f%% over 32 "
       "(bound %.4f%%), largest %d", name, gpuSize.width, gpuSize.height,
      100.0 * over2 / count, 100 * over2Bound, 100.0 * over32 / count, 100 * over32Bound, most];
  NSLog(@"%@", figures);
  Check(over2 <= over2Bound * count && over32 <= over32Bound * count,
        [@"The WebGL2 and 2D renderers differ: " stringByAppendingString:figures]);
}

/// The WebGL2 renderer draws what the 2D renderer draws, apart from small
/// differences around white tips; a wrong shader, byte or gain cannot pass.
static void CheckRenderers(Class probe) {
  // Measured on an M1-generation Mac: 0.73% over 2 levels and 0.008% over 32 at 8 pt,
  // 0.91% and none at 34 pt, 2.07% and 0.24% for the 8-point preview.
  CheckRenderersAgree(probe, @"full-size-8", 8, NO, NSMakeSize(1512, 982), 0.015, 0.0005);
  CheckRenderersAgree(probe, @"full-size-34", 34, NO, NSMakeSize(1512, 982), 0.015, 0.0005);
  CheckRenderersAgree(probe, @"preview-8", 8, YES, NSMakeSize(320, 180), 0.035, 0.005);
  NSLog(@"Renderers passed");
}

int main(int argc, const char *argv[]) {
  @autoreleasepool {
    Check(argc >= 2, @"Pass the absolute path to the saver bundle");
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
    NSBundle *bundle = [NSBundle bundleWithPath:@(argv[1])];
    NSError *error = nil;
    BOOL loaded = [bundle loadAndReturnError:&error];
    Check(loaded, error.description);
    Class saver = saverClass = bundle.principalClass;
    Check([saver isSubclassOfClass:ScreenSaverView.class] &&
              [NSStringFromClass(saver) isEqual:@"MatrixV1View"],
          @"Missing principal class");
#if defined(__x86_64__)
    NSLog(@"Checking the x86_64 slice");
#else
    NSLog(@"Checking the arm64 slice");
#endif

    testDefaults = [[MemoryDefaults alloc] init];
    openWindows = [NSMutableArray array];
    Class probe = MakeProbe(saver);
    NSMutableArray<NSString *> *arguments = [NSMutableArray array];
    for (int i = 3; i < argc; i++) [arguments addObject:@(argv[i])];
    NSString *mode = argc > 2 ? @(argv[2]) : @"check";
    if ([mode isEqual:@"thumbnail"]) {
      Thumbnail(probe, arguments);
    } else if ([mode isEqual:@"hold"]) {
      Hold(probe, arguments);
    } else if ([mode isEqual:@"render"]) {
      Render(probe, arguments);
    } else {
      Check([mode isEqual:@"check"], [@"Unknown mode " stringByAppendingString:mode]);
      CheckHiddenCopies(probe);
      CheckSettings(saver);
      CheckColourChoice(saver);
      CheckSurroundings(saver);
      CheckMode(probe, NO);
      CheckMode(probe, YES);
      CheckRenderers(probe);
      CheckCharacters(probe);
      CheckLook(probe);
      CheckSheet(probe);
      CheckDisplays(probe);
      CheckCopiesOffDisplay(probe);
      CheckSameColour(probe);
    }
    NSLog(@"All checks passed");
  }
  return 0;
}
