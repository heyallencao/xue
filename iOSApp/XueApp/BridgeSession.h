#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Stage-4 bridge probe, session part (runbook). Establishes a runner-daemon
/// session from within the product process by calling XCTest's own
/// shared-session promise API. Reports bounded facts and error codes; raw
/// accessibility text and localized errors are not persisted.
@interface XueBridgeSessionProbe : NSObject
/// Returns a dictionary of facts: fulfilled/error/session/automation keys.
+ (NSDictionary<NSString *, NSString *> *)establishSessionReport;
/// Explicit-connection establishment (runner-style): connection → session →
/// invalidation handler → automation mode. Facts only.
+ (NSDictionary<NSString *, NSString *> *)establishOwnedSessionReport;
/// Stage-5 probe: establish a session, load accessibility, read the foreground
/// app's tree, synthesize one harmless tap near the screen's top edge, read
/// again. Facts only; no text input here.
+ (NSDictionary<NSString *, NSString *> *)probeReadAndTapReport;
@end

NS_ASSUME_NONNULL_END
