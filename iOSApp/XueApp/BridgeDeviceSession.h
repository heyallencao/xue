#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

/// Persistent in-process automation session for the bridge device driver.
/// One instance owns one XCTRunnerDaemonSession; the driver observes the
/// foreground app's accessibility tree and synthesizes taps through it.
/// Healthy sessions may be reused across nearby device tasks. Disconnect on
/// explicit request, idle/background expiry, or before handing off to a UI
/// test runner; a lingering product session can block testmanagerd.
@interface XueBridgeDeviceSession : NSObject
/// Establishes the runner-daemon session, enables automation mode and loads
/// accessibility. Returns NO with a fixed-code error string; raw system error
/// text is not surfaced.
- (BOOL)startWithError:(NSError **)error;
/// Foreground app elements as dictionaries:
/// identifier/label/value/type/enabled/hasFocus/hasKeyboardFocus/frame
/// (frame = NSValue of CGRect). Empty array when the foreground app cannot
/// be read; foregroundPID is set when known. Bounded depth.
- (NSArray<NSDictionary<NSString *, id> *> *)observeForegroundPID:(int *)outPID
                                                            error:(NSError **)error;
/// Synthesizes one tap at the point. Returns YES when the daemon accepted
/// the event record; NO on refusal or no reply (codes only, no raw text).
- (BOOL)tapAtPoint:(CGPoint)point error:(NSError **)error;
/// Synthesizes one drag gesture; acceptance does not prove scrolling occurred.
- (BOOL)dragFrom:(CGPoint)start to:(CGPoint)end error:(NSError **)error NS_SWIFT_NAME(drag(from:to:));
/// Launches another app by bundle id through the session's daemon proxy.
/// Returns YES when the system accepted the launch request.
- (BOOL)launchAppWithBundleID:(NSString *)bundleID error:(NSError **)error;
/// Lightweight foreground identity check, without taking another snapshot.
- (int)foregroundProcessID;
/// Captures a screen image in memory for on-device recognition. Never persists it.
- (nullable NSData *)captureScreenWithError:(NSError **)error;
/// Invalidates the owned session. Safe to call twice.
- (void)stop;
/// Cancels a not-yet-ready activation; leaves a healthy connection intact.
- (void)cancelPendingStart;
@property (nonatomic, readonly) BOOL isAwaitingSystemAuthorization;
@property (nonatomic, readonly) BOOL isRunning;
@end

NS_ASSUME_NONNULL_END
