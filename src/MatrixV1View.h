// Matrix v1: a digital rain screen saver. macOS runs one copy per display, all
// in one host process, plus a standby copy and the System Settings previews.
#import <ScreenSaver/ScreenSaver.h>

NS_ASSUME_NONNULL_BEGIN

// Keys of the look settings, in the saver's defaults and in settings
// dictionaries. In the options sheet each control's identifier is its key;
// a slider's value label adds "Value", a colour's checkbox is
// "Colour-<name>" and a character set's is "Characters-<id>". The buttons
// are "Defaults", "Cancel" and "OK".
static NSString *const MatrixV1GlyphSizeKey = @"GlyphSize";  // points, 8 to 56
static NSString *const MatrixV1GlowKey = @"Glow";            // percent, 0 to 150 in fives
static NSString *const MatrixV1SpeedKey = @"Speed";          // percent, 25 to 300 in 25s
static NSString *const MatrixV1MirrorKey = @"Mirror";        // boolean
static NSString *const MatrixV1ColoursKey = @"Colours";      // palette names, never empty
static NSString *const MatrixV1CharactersKey = @"Characters";  // script ids, never empty
static NSString *const MatrixV1SameColourKey = @"SameColour";  // boolean: displays share one

// Posted in this process when the options sheet saves. Running copies reload.
static NSString *const MatrixV1SettingsChanged = @"MatrixV1SettingsChanged";

@interface MatrixV1View : ScreenSaverView

/// Character ids in menu order.
+ (NSArray<NSString *> *)matrixCharacterNames;

/// Palette names in menu order.
+ (NSArray<NSString *> *)matrixColourNames;
/// The menu title of a palette name, or nil for any other string.
+ (nullable NSString *)matrixTitleForColour:(NSString *)name;
/// The "#rrggbb" value of a palette name, or nil for any other string.
+ (nullable NSString *)matrixHexForColour:(NSString *)name;

/// The settings of a saver that has never been configured.
+ (NSDictionary<NSString *, id> *)matrixDefaultSettings;
/// The settings stored in `defaults`. Missing, mistyped and out-of-range
/// values are replaced, so every key is present and valid.
+ (NSDictionary<NSString *, id> *)matrixSettingsFromDefaults:(NSUserDefaults *)defaults;

/// The colour for a copy starting on `display`, or on none when nil. `taken`
/// maps the displays of the copies already drawing to their colours. A
/// display keeps its colour while that is still one of `choices`; otherwise
/// the result is drawn at random from the choices that the fewest other
/// displays use.
+ (NSString *)matrixColourFrom:(NSArray<NSString *> *)choices
                    forDisplay:(nullable NSNumber *)display
                         taken:(NSDictionary<NSNumber *, NSString *> *)taken;

/// The palette name this copy is drawing in, or nil while it is stopped. With
/// MatrixV1SameColourKey on, every copy draws in one colour, picked at random
/// when a copy starts while no copy is showing a shared colour.
@property(nonatomic, readonly, nullable) NSString *matrixColour;

// What a copy reads from its surroundings. A test host overrides these.
- (NSUserDefaults *)matrixDefaults;
/// The number of the display this copy is on, or nil while it is on none.
- (nullable NSNumber *)matrixDisplayKey;
- (BOOL)matrixIsVisible;

/// Whether a copy keeps its page. A full-size copy on a display gives it up
/// once it has been covered for a second: hidden, all that time, while another
/// full-size copy on its display could be seen.
+ (BOOL)matrixShouldDrawPreview:(BOOL)preview
                    hasDisplay:(BOOL)hasDisplay
                       visible:(BOOL)visible
                anotherVisible:(BOOL)anotherVisible
                secondsCovered:(NSTimeInterval)secondsCovered;
/// Seconds since the last key press, click or scroll.
- (NSTimeInterval)matrixSecondsSinceInput;

// Decisions and handlers, exposed so a test host can drive them directly.
- (BOOL)matrixShouldReleaseAt:(NSTimeInterval)now;
/// Handles com.apple.screenIsUnlocked, whose object names the session's user.
- (void)matrixScreenUnlocked:(NSNotification *)notification;

@end

NS_ASSUME_NONNULL_END
