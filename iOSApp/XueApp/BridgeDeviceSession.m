#import "BridgeDeviceSession.h"
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <os/log.h>
#import <os/lock.h>

// The daemon in-flight lease lives in XueCore so the core checks lock its
// lifecycle; the ObjC side shares the same type instead of a private twin.
@import XueCore;

NS_ASSUME_NONNULL_BEGIN

// Private runner-daemon/AX calls require validation on each supported OS.
// See the runbook for the observed device paths and remaining lifecycle gaps.

@interface NSObject (XueBridgeDeviceSessionPrivate)
- (id)accessibilityInterface;
- (BOOL)loadAccessibility:(NSError **)error;
- (NSArray *)activeApplications;
- (id)requestSnapshotForElement:(id)element attributes:(id)attributes parameters:(id)parameters error:(NSError **)error;
- (id)defaultParameters;
- (int)processIdentifier;
@end

static id XGBounded(NSTimeInterval seconds, NSString **exceptionOut, id (^work)(void)) {
    __block id value = nil;
    __block NSException *captured = nil;
    NSThread *worker = [[NSThread alloc] initWithBlock:^{
        @try {
            value = work();
        } @catch (NSException *exception) {
            captured = exception;
        }
    }];
    worker.name = @"xue.bounded";
    [worker start];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while (worker.isFinished == NO && [deadline timeIntervalSinceNow] > 0) {
        [NSThread sleepForTimeInterval:0.02];
    }
    if (worker.isFinished == NO) {
        // The thread keeps running; its result is abandoned. The caller
        // records the timeout instead of blocking on the system.
        return nil;
    }
    if (exceptionOut && captured) *exceptionOut = captured.reason ?: captured.name;
    return value;
}

/// Loads the XCTest stack before any session work: XCTRunnerDaemonSession is
/// only registered once its frameworks are opened. The app embeds the
/// frameworks (bridge-probe build phase); the order matters — XCTestCore and
/// XCUIAutomation first so XCTest's @rpath dependencies resolve to the
/// embedded copies. Idempotent.
static void XGLoadXCTestStack(void) {
    static dispatch_once_t loadOnce;
    dispatch_once(&loadOnce, ^{
        // The probe's full candidate list (BridgeProbe.swift): system paths
        // first, then the app-embedded copies — the same load combination
        // that produced the working session on the device.
        NSArray<NSString *> *paths = @[
            @"/Developer/Library/Frameworks/XCTest.framework/XCTest",
            @"/Developer/Library/PrivateFrameworks/XCTestSupport.framework/XCTestSupport",
            @"/Developer/Library/PrivateFrameworks/XCUIAutomation.framework/XCUIAutomation",
            @"/System/Library/PrivateFrameworks/XCTest.framework/XCTest",
            @"/System/Library/PrivateFrameworks/XCTestCore.framework/XCTestCore",
            @"/System/Library/PrivateFrameworks/XCUIAutomation.framework/XCUIAutomation",
            @"/System/Developer/Library/Frameworks/XCTest.framework/XCTest",
            @"/System/Developer/Library/PrivateFrameworks/XCTestCore.framework/XCTestCore",
            @"/System/Developer/Library/PrivateFrameworks/XCTestSupport.framework/XCTestSupport",
            @"/System/Developer/Library/Frameworks/XCUIAutomation.framework/XCUIAutomation",
            @"/System/Developer/usr/lib/lib_TestingInterop.dylib",
        ];
        for (NSString *path in paths) {
            dlopen(path.fileSystemRepresentation, RTLD_LAZY);
        }
        NSString *frameworks = [[NSBundle mainBundle] bundlePath];
        frameworks = [frameworks stringByAppendingPathComponent:@"Frameworks"];
        NSArray<NSString *> *embedded = @[
            @"Testing.framework/Testing",
            @"XCTAutomationSupport.framework/XCTAutomationSupport",
            @"XCTestCore.framework/XCTestCore",
            @"XCTestSupport.framework/XCTestSupport",
            @"XCUIAutomation.framework/XCUIAutomation",
            @"XCTest.framework/XCTest",
        ];
        for (NSString *relative in embedded) {
            NSString *path = [frameworks stringByAppendingPathComponent:relative];
            dlopen(path.fileSystemRepresentation, RTLD_LAZY);
        }
    });
}

/// Appends a structural fact line to the shared diagnostics file (Debug).
/// The Swift side owns the file; this keeps the C layer's state visible to
/// the same stream without crossing back into Swift.
static void XGDiag(NSString *line) {
#if DEBUG
    @synchronized (XueBridgeDeviceSession.class) {
        NSURL *docs = [[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
        if (!docs) return;
        NSURL *url = [docs URLByAppendingPathComponent:@"tunnel-diagnostic.txt"];
        NSFileManager *files = NSFileManager.defaultManager;
        if (![files fileExistsAtPath:url.path]) {
            if (![files createFileAtPath:url.path contents:nil attributes:@{NSFileProtectionKey: NSFileProtectionComplete}]) return;
        }
        if (![files setAttributes:@{NSFileProtectionKey: NSFileProtectionComplete} ofItemAtPath:url.path error:nil]) return;
        if (![url setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil]) return;
        NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:url.path];
        @try {
            [handle seekToEndOfFile];
            NSString *out = [NSString stringWithFormat:@"[%@] objc: %@\n", NSDate.date, line];
            [handle writeData:[out dataUsingEncoding:NSUTF8StringEncoding]];
        } @catch (__unused NSException *e) {
        } @finally {
            [handle closeFile];
        }
    }
#endif
}

static void XGQuietAXNotifications(void) {
    static dispatch_once_t quietOnce;
    dispatch_once(&quietOnce, ^{
        Class client = NSClassFromString(@"XCAXClient_iOS");
        SEL selector = NSSelectorFromString(@"handleAccessibilityNotification:fromElement:payload:");
        Method method = client ? class_getInstanceMethod(client, selector) : NULL;
        if (method) {
            method_setImplementation(method, imp_implementationWithBlock(^(__unused void *me, __unused void *notification, __unused void *element, __unused void *payload) {}));
        }
    });
}

/// Attribute names requested from XCElementSnapshot, mapped through the
/// same axAttributesForElementSnapshotKeyPaths: route the probes verified.
static NSArray *XGDriverSnapshotAttributes(void) {
    static NSArray *attributes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // The competitor's proven key-path set: identifier/label/value come
        // through the mapping like the rest, and the suffix filter below
        // keeps exactly the servable attributes.
        NSArray<NSString *> *keyPaths = @[
            @"elementType", @"identifier", @"label", @"value", @"placeholderValue", @"frame",
            @"enabled", @"selected", @"hasFocus", @"hasKeyboardFocus", @"children",
        ];
        NSArray *mapped = keyPaths;
        Class snapshotClass = NSClassFromString(@"XCElementSnapshot");
        SEL mapSelector = NSSelectorFromString(@"axAttributesForElementSnapshotKeyPaths:isMacOS:");
        if (snapshotClass && [snapshotClass respondsToSelector:mapSelector]) {
            id result = ((id (*)(Class, SEL, id, BOOL))objc_msgSend)(snapshotClass, mapSelector, keyPaths, NO);
            if ([result isKindOfClass:NSSet.class]) result = [(NSSet *)result allObjects];
            if ([result isKindOfClass:NSArray.class] && [(NSArray *)result count] > 0) {
                // Suffix filter: keep only attributes the AX server is known
                // to serve (an unfiltered mapped set may carry attributes the
                // daemon chokes on — the whole request then hangs).
                NSArray<NSString *> *needed = @[@"ElementType", @"Identifier", @"Label", @"Value",
                                                @"PlaceholderValue", @"Frame", @"Enabled", @"Selected", @"Focus"];
                NSMutableArray *filtered = [NSMutableArray array];
                NSMutableArray *dropped = [NSMutableArray array];
                for (id attribute in (NSArray *)result) {
                    NSString *name = [attribute description];
                    BOOL kept = NO;
                    for (NSString *suffix in needed) {
                        if ([name hasSuffix:suffix]) { [filtered addObject:attribute]; kept = YES; break; }
                    }
                    // Window context attributes carry the geometry frame of
                    // reference: without them every element's frame comes
                    // back {{0,0},{0,0}} (observed 2026-11-15).
                    if (!kept && [name containsString:@"Window"]) {
                        [filtered addObject:attribute];
                        kept = YES;
                    }
                    if (!kept) [dropped addObject:name];
                }
                if (filtered.count > 0) mapped = filtered;
            }
        }
        attributes = [mapped copy];
    });
    return attributes;
}

/// Validates the exact ABI of a private selector before objc_msgSend:
/// respondsToSelector alone accepted object-returning callees for
/// struct-returning methods and produced silently wrong data (the frame
/// regression). returnEncoding is the full method return encoding; argument
/// encodings are listed without the implicit self/_cmd.
static BOOL XGSignatureValid(id target, SEL selector, const char *returnEncoding, NSArray<NSString *> *argumentEncodings) {
    if (!target || !selector) return NO;
    NSMethodSignature *signature = [target methodSignatureForSelector:selector];
    if (!signature) return NO;
    if (strcmp(signature.methodReturnType, returnEncoding) != 0) return NO;
    if ((NSUInteger)argumentEncodings.count != signature.numberOfArguments - 2) return NO;
    for (NSUInteger index = 0; index < argumentEncodings.count; index++) {
        const char *actual = [signature getArgumentTypeAtIndex:index + 2];
        if (strcmp(actual, argumentEncodings[index].UTF8String) != 0) return NO;
    }
    return YES;
}

/// The single daemon in-flight lease for this session. Stacking a new daemon
/// request while a previous one is still in flight historically wedged
/// testmanagerd ("churn"); the caller refuses to overlap. The lease is held
/// from worker start to worker FINISH (not caller timeout), so an abandoned
/// request still blocks follow-ups until its thread actually ends.
DeviceInFlightGuard *XGDaemonGuard(void) {
    static DeviceInFlightGuard *instance = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        instance = [[DeviceInFlightGuard alloc] init];
    });
    return instance;
}

/// Runs `work` bounded on a worker thread while holding the daemon in-flight
/// lease from worker start to worker finish. On timeout the thread keeps
/// running and KEEPS the lease; `completedOut` reports whether the work
/// actually finished, so the caller can tell an answered-but-empty miss
/// (safe to retry) from an abandoned timeout (never safe to stack).
id XGGuardedBounded(NSTimeInterval seconds, NSString **exceptionOut, BOOL *completedOut, id (^work)(void)) {
    __block BOOL completed = NO;
    DeviceInFlightGuard *guard = XGDaemonGuard();
    id (^guardedWork)(void) = ^id {
        if (![guard begin]) return nil;
        @try {
            return work();
        } @finally {
            [guard end];
            completed = YES;
        }
    };
    id value = XGBounded(seconds, exceptionOut, guardedWork);
    if (completedOut) *completedOut = completed;
    return value;
}

static id XueBridgeOwnedSharedSession = nil;

static void XGInvalidateSession(id session) {
    if (!session) return;
    @synchronized (XueBridgeDeviceSession.class) {
        if (XueBridgeOwnedSharedSession == session) XueBridgeOwnedSharedSession = nil;
    }
    if ([session respondsToSelector:NSSelectorFromString(@"invalidate")]) {
        ((void (*)(id, SEL))objc_msgSend)(session, NSSelectorFromString(@"invalidate"));
    }
}

@interface XGSessionActivationRequest : NSObject
@property (nonatomic, strong) id session;
@property (nonatomic, strong) AutomationActivation *activation;
@property (atomic, copy, nullable) NSString *failureCode;
@end
@implementation XGSessionActivationRequest
@end

@interface XueBridgeDeviceSession ()
- (BOOL)finishActivationRequest:(XGSessionActivationRequest *)request error:(NSError **)error;
@end

@implementation XueBridgeDeviceSession {
    id _session;
    id _proxy;
    id _ax;
    XGSessionActivationRequest *_activationRequest;
    BOOL _automationEnabled;
    os_log_t _log;
}

- (instancetype)init {
    if (self = [super init]) {
        _log = os_log_create("app.xue.mobile", "bridge");
    }
    return self;
}

- (BOOL)isRunning {
    @synchronized (self) { return _session != nil && _automationEnabled; }
}

- (BOOL)isAwaitingSystemAuthorization {
    @synchronized (self) {
        return _activationRequest != nil && _activationRequest.activation.state == AutomationActivationStatePending;
    }
}

- (BOOL)startWithError:(NSError **)error {
    if (self.isRunning) return YES;
    XGSessionActivationRequest *pending;
    @synchronized (self) { pending = _activationRequest; }
    if (pending) return [self finishActivationRequest:pending error:error];
    XGDiag(@"session start: entered");
    XGLoadXCTestStack();
    XGDiag(@"session start: frameworks loaded");
    os_log(_log, "session: establishing");
    Class cls = NSClassFromString(@"XCTRunnerDaemonSession");
    if (!cls) {
        if (error) *error = [NSError errorWithDomain:@"XueBridge" code:1
            userInfo:@{NSLocalizedDescriptionKey: @"XCTRunnerDaemonSession API unavailable"}];
        return NO;
    }
    __block id session = nil;
    __block NSString *completionError = nil;
    dispatch_semaphore_t ready = dispatch_semaphore_create(0);
    // Late sessions must never be released raw: deallocating a live XPC
    // connection trips _xpc_api_misuse and kills the app (2026-11-15 crash).
    static NSMutableSet<NSObject *> *lateSessions;
    static dispatch_once_t onceLate;
    dispatch_once(&onceLate, ^{
        lateSessions = [NSMutableSet set];
    });

    // Route 1 (primary): the shared-session promise with implicit
    // initiation — the system registers the session as the process's shared
    // session itself, which is what every AX consumer routes through.
    SEL promiseSelector = NSSelectorFromString(@"sharedSessionPromiseAndImplicitlyInitiateSession:");
    if ([cls respondsToSelector:promiseSelector]) {
        id promise = ((id (*)(Class, SEL, BOOL))objc_msgSend)(cls, promiseSelector, YES);
        BOOL fulfilled = NO;
        for (NSUInteger i = 0; i < 300; i++) {
            if (![promise respondsToSelector:NSSelectorFromString(@"promiseFulfilled")]) break;
            if (((BOOL (*)(id, SEL))objc_msgSend)(promise, NSSelectorFromString(@"promiseFulfilled"))) {
                fulfilled = YES;
                break;
            }
            usleep(10000);
        }
        if (fulfilled && [promise respondsToSelector:NSSelectorFromString(@"value")]) {
            session = ((id (*)(id, SEL))objc_msgSend)(promise, NSSelectorFromString(@"value"));
            os_log(_log, "session: promise route fulfilled");
        } else {
            XGDiag(@"promise route late/unfulfilled; falling back to the explicit connection");
        }
    }

    // Route 2 (fallback): explicit connection, then point +sharedSession at
    // the owned session — the whole AX stack asks the class's sharedSession
    // internally, so an unregistered session leaves snapshot requests
    // unrouted (they hang with XCTFuture/1000).
    if (!session) {
        if (![cls respondsToSelector:NSSelectorFromString(@"connectionForInitiatingSharedSession")]
            || ![cls respondsToSelector:NSSelectorFromString(@"sessionWithConnection:completion:")]) {
            if (error) *error = [NSError errorWithDomain:@"XueBridge" code:1
                userInfo:@{NSLocalizedDescriptionKey: @"session APIs unavailable"}];
            return NO;
        }
        id connection = XGBounded(10.0, nil, ^id {
            return ((id (*)(Class, SEL))objc_msgSend)(cls, NSSelectorFromString(@"connectionForInitiatingSharedSession"));
        });
        if (!connection) {
            if (error) *error = [NSError errorWithDomain:@"XueBridge" code:2
                userInfo:@{NSLocalizedDescriptionKey: @"connection request unanswered in 10 s"}];
            return NO;
        }
        ((void (*)(Class, SEL, id, void (^)(id, NSError *)))objc_msgSend)(
            cls, NSSelectorFromString(@"sessionWithConnection:completion:"),
            connection, ^(id opened, NSError *openedError) {
                if (openedError == nil) session = opened;
                else completionError = [NSString stringWithFormat:@"%@/%ld", openedError.domain, (long)openedError.code];
                dispatch_semaphore_signal(ready);
            });
        dispatch_semaphore_wait(ready, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC));
        if (!session) {
            dispatch_semaphore_wait(ready, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));
            if (!session) {
                NSString *detail = completionError ?: @"no reply in 30 s";
                os_log(_log, "session: open failed — %{public}@", detail);
                if (error) *error = [NSError errorWithDomain:@"XueBridge" code:3
                    userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"session open failed: %@", detail]}];
                return NO;
            }
            os_log(_log, "session: opened late; invalidating the stray session");
            NSObject *stray = (NSObject *)session;
            @synchronized (lateSessions) {
                [lateSessions addObject:stray];
            }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                if ([stray respondsToSelector:NSSelectorFromString(@"invalidate")]) {
                    ((void (*)(id, SEL))objc_msgSend)(stray, NSSelectorFromString(@"invalidate"));
                }
                @synchronized (lateSessions) {
                    [lateSessions removeObject:stray];
                }
            });
            if (error) *error = [NSError errorWithDomain:@"XueBridge" code:3
                userInfo:@{NSLocalizedDescriptionKey: @"session opened after the deadline; stray invalidated"}];
            return NO;
        }
        // Swizzle +sharedSession to answer the owned session (idempotent).
        static dispatch_once_t onceShared;
        dispatch_once(&onceShared, ^{
            Method method = class_getClassMethod(cls, NSSelectorFromString(@"sharedSession"));
            if (!method) return;
            IMP original = method_getImplementation(method);
            IMP replacement = imp_implementationWithBlock(^id(id self) {
                id owned = XueBridgeOwnedSharedSession;
                return owned ?: ((id (*)(id, SEL))original)(self, NSSelectorFromString(@"sharedSession"));
            });
            method_setImplementation(method, replacement);
            os_log(_log, "session: +sharedSession now answers the owned session");
        });
        @synchronized (XueBridgeDeviceSession.class) { XueBridgeOwnedSharedSession = session; }
    }
    if ([session respondsToSelector:NSSelectorFromString(@"registerInvalidationHandler:")]) {
        __weak typeof(self) weakSelf = self;
        __weak id weakSession = session;
        ((id (*)(id, SEL, id))objc_msgSend)(session, NSSelectorFromString(@"registerInvalidationHandler:"), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            id invalidated = weakSession;
            if (!strongSelf || !invalidated) return;
            @synchronized (strongSelf) {
                // A callback from an old session must not clear a newer one.
                if (strongSelf->_session != invalidated) return;
                [strongSelf->_activationRequest.activation cancel];
                strongSelf->_activationRequest = nil;
                strongSelf->_session = nil;
                strongSelf->_proxy = nil;
                strongSelf->_ax = nil;
                strongSelf->_automationEnabled = NO;
            }
            @synchronized (XueBridgeDeviceSession.class) {
                if (XueBridgeOwnedSharedSession == invalidated) XueBridgeOwnedSharedSession = nil;
            }
            os_log(strongSelf->_log, "session: invalidated by system");
        });
    }
    SEL enableSelector = NSSelectorFromString(@"enableAutomationModeWithError:");
    if (![session respondsToSelector:enableSelector] || ![XGDaemonGuard() begin]) {
        XGInvalidateSession(session);
        if (error) *error = [NSError errorWithDomain:@"XueBridge" code:13
            userInfo:@{NSLocalizedDescriptionKey: @"automation request unavailable or still in flight"}];
        return NO;
    }
    XGSessionActivationRequest *request = [XGSessionActivationRequest new];
    request.session = session;
    request.activation = [AutomationActivation new];
    @synchronized (self) {
        _session = session;
        _activationRequest = request;
    }
    // System authorization can outlive a UI polling interval. Keep ONE request
    // and its candidate session until it really finishes; never abandon a
    // successful late result or issue another enable while it is pending.
    NSThread *worker = [[NSThread alloc] initWithBlock:^{
        BOOL enabled = NO;
        @try {
            NSError *enableError = nil;
            enabled = ((BOOL (*)(id, SEL, NSError **))objc_msgSend)(request.session, enableSelector, &enableError);
            if (enableError) {
                request.failureCode = [NSString stringWithFormat:@"%@/%ld", enableError.domain, (long)enableError.code];
            }
        } @catch (NSException *exception) {
            request.failureCode = @"exception";
        } @finally {
            // Release the daemon lease before publishing the result: a resumed
            // caller may immediately begin accessibility initialization.
            [XGDaemonGuard() end];
            if ([request.activation completeWithEnabled:enabled]) {
                XGInvalidateSession(request.session);
            }
        }
    }];
    worker.name = @"xue.automation.enable";
    [worker start];
    return [self finishActivationRequest:request error:error];
}

- (BOOL)finishActivationRequest:(XGSessionActivationRequest *)request error:(NSError **)error {
    AutomationActivationState state = request.activation.state;
    if (state == AutomationActivationStatePending) {
        if (error) *error = [NSError errorWithDomain:@"XueBridge" code:14
            userInfo:@{NSLocalizedDescriptionKey: @"waiting for system automation activation"}];
        return NO;
    }
    @synchronized (self) {
        if (_activationRequest != request || state == AutomationActivationStateCancelled) {
            if (error) *error = [NSError errorWithDomain:@"XueBridge" code:15
                userInfo:@{NSLocalizedDescriptionKey: @"automation activation cancelled"}];
            return NO;
        }
    }
    if (state != AutomationActivationStateEnabled) {
        os_log(_log, "session: automation activation failed %{public}@", request.failureCode ?: @"no error code");
        [self stop];
        if (error) *error = [NSError errorWithDomain:@"XueBridge" code:4
            userInfo:@{NSLocalizedDescriptionKey: @"system did not enable automation"}];
        return NO;
    }
    id session = request.session;
    id proxy = [session respondsToSelector:NSSelectorFromString(@"daemonProxy")]
        ? ((id (*)(id, SEL))objc_msgSend)(session, NSSelectorFromString(@"daemonProxy")) : nil;
    if (!proxy) {
        [self stop];
        if (error) *error = [NSError errorWithDomain:@"XueBridge" code:4
            userInfo:@{NSLocalizedDescriptionKey: @"automation proxy unavailable"}];
        return NO;
    }
    @synchronized (self) {
        // Re-check under the same lock that publishes the proxy: a stop() in
        // this window already invalidated the session and cleared the request;
        // publishing its proxy would point the driver at a dead connection.
        if (_activationRequest != request) {
            if (error) *error = [NSError errorWithDomain:@"XueBridge" code:15
                userInfo:@{NSLocalizedDescriptionKey: @"automation activation cancelled"}];
            return NO;
        }
        _activationRequest = nil;
        _proxy = proxy;
    }

    // The DEFAULT shared AX client: a fresh XCAXClient_iOS instance does not
    // route through the shared session (its loadAccessibility never
    // answers), while the device's shared client does once the session is
    // registered (promise route or the +sharedSession swizzle below).
    // The AX notification quieting is REQUIRED outside a test-runner
    // process: unquieted, handleAccessibilityNotification creates
    // XCUIApplication objects for notified apps and XCUIApplication asserts
    // on init outside a runner (crash report xue-2026-11-15-041818).
    XGQuietAXNotifications();
    id device = NSClassFromString(@"XCUIDevice")
        ? ((id (*)(Class, SEL))objc_msgSend)(NSClassFromString(@"XCUIDevice"), NSSelectorFromString(@"sharedDevice")) : nil;
    _ax = [device respondsToSelector:NSSelectorFromString(@"accessibilityInterface")]
        ? ((id (*)(id, SEL))objc_msgSend)(device, NSSelectorFromString(@"accessibilityInterface")) : nil;
    XGDiag([NSString stringWithFormat:@"session up; ax=%@; loading accessibility", _ax ? @"client" : @"NIL"]);
    BOOL loaded = NO;
    SEL loadSelector = NSSelectorFromString(@"loadAccessibility:");
    BOOL loadABIOK = _ax && (XGSignatureValid(_ax, loadSelector, "B", @[@"^@"])
                          || XGSignatureValid(_ax, loadSelector, "c", @[@"^@"]));
    if (loadABIOK) {
        // A fresh client's first load initializes the whole AX connection;
        // give it a generous bound and one retry. Each attempt holds the
        // daemon in-flight lease; an attempt under a still-held lease is
        // skipped instead of stacking daemon work.
        for (NSInteger attempt = 0; attempt < 2 && !loaded; attempt++) {
            if (attempt > 0) [NSThread sleepForTimeInterval:2.0];
            BOOL loadLeaseBusy = [XGDaemonGuard() isBusy];
            __block NSString *why = nil;
            __block BOOL loadCompleted = NO;
            id result = loadLeaseBusy ? nil : XGGuardedBounded(20.0, nil, &loadCompleted, ^id {
                NSError *loadError = nil;
                BOOL done = ((BOOL (*)(id, SEL, NSError **))objc_msgSend)(_ax, loadSelector, &loadError);
                why = loadError ? [NSString stringWithFormat:@"%@/%ld", loadError.domain, (long)loadError.code] : nil;
                return done ? @YES : @NO;
            });
            if (loadLeaseBusy) {
                XGDiag([NSString stringWithFormat:@"loadAccessibility attempt %ld: skipped (lease busy)", (long)attempt + 1]);
                continue;
            }
            loaded = result == (id)@YES;
            XGDiag([NSString stringWithFormat:@"loadAccessibility attempt %ld: %@%@", (long)attempt + 1, loaded ? @"yes" : @"no", why ? [NSString stringWithFormat:@" (%@)", why] : @""]);
        }
    } else {
        XGDiag(@"loadAccessibility: client or selector missing or ABI mismatch");
    }
    if (!loaded) {
        // Reads of system apps still work without the load; third-party apps
        // need it. Report but keep the session: observe() will classify.
        os_log(_log, "session: accessibility load unanswered; continuing with degraded reads");
    }
    // First use of a new session pays for the accessibility client's first
    // snapshot — the mechanism-verified behavior (a fresh session's first
    // read hangs and only later reads answer). Pay it here with a shallow
    // throwaway snapshot so observe()'s real read is an ordinary one.
    int warmPid = 0;
    id warmFront = [self frontAppElementPID:&warmPid];
    if (warmFront) {
        NSMutableDictionary *warmParameters = [NSMutableDictionary dictionary];
        id defaults = [_ax respondsToSelector:NSSelectorFromString(@"defaultParameters")]
            ? ((id (*)(id, SEL))objc_msgSend)(_ax, NSSelectorFromString(@"defaultParameters")) : nil;
        if ([defaults isKindOfClass:NSDictionary.class]) [warmParameters addEntriesFromDictionary:defaults];
        warmParameters[@"maxDepth"] = @3;
        warmParameters[@"maxChildren"] = @30;
        warmParameters[@"maxArrayCount"] = @30;
        warmParameters[@"traverseFromParentsToChildren"] = @YES;
        BOOL warmLeaseBusy = [XGDaemonGuard() isBusy];
        __block BOOL warmCompleted = NO;
        id warmed = warmLeaseBusy ? nil : XGGuardedBounded(3.0, nil, &warmCompleted, ^id {
            NSError *warmError = nil;
            return ((id (*)(id, SEL, id, id, id, NSError **))objc_msgSend)(
                _ax, NSSelectorFromString(@"requestSnapshotForElement:attributes:parameters:error:"),
                warmFront, XGDriverSnapshotAttributes(), warmParameters, &warmError);
        });
        XGDiag([NSString stringWithFormat:@"warm-up snapshot: %@", warmed ? @"answered" : (warmLeaseBusy ? @"skipped (lease busy)" : @"timeout (paid; later reads answer)")]);
        // The screenshot warm-up goes through the daemon proxy and
        // initializes the daemon-side display/AX services the snapshot path
        // then uses (the competitor warms both; either alone was not
        // verified to suffice).
        SEL screenshotSelector = NSSelectorFromString(@"_XCT_requestScreenshotOfScreenWithID:withRect:uti:compressionQuality:withReply:");
        if ([_proxy respondsToSelector:screenshotSelector]) {
            id screen = [NSClassFromString(@"XCUIScreen") respondsToSelector:NSSelectorFromString(@"mainScreen")]
                ? ((id (*)(Class, SEL))objc_msgSend)(NSClassFromString(@"XCUIScreen"), NSSelectorFromString(@"mainScreen")) : nil;
            SEL displaySel = NSSelectorFromString(@"_XCT_displayID");
            unsigned long display = 1;
            if (screen && [screen respondsToSelector:displaySel]) {
                display = ((unsigned long (*)(id, SEL))objc_msgSend)(screen, displaySel);
            }
            BOOL shotLeaseBusy = [XGDaemonGuard() isBusy];
            __block BOOL shotCompleted = NO;
            id screenshotAnswer = shotLeaseBusy ? nil : XGGuardedBounded(5.0, nil, &shotCompleted, ^id {
                __block id value = nil;
                dispatch_semaphore_t shot = dispatch_semaphore_create(0);
                ((void (*)(id, SEL, unsigned long, CGRect, NSString *, double, void (^)(NSData *, NSError *)))objc_msgSend)(
                    _proxy, screenshotSelector, display, CGRectNull, @"public.jpeg", 0.6,
                    ^(NSData *data, NSError *shotError) {
                        value = data;
                        dispatch_semaphore_signal(shot);
                    });
                dispatch_semaphore_wait(shot, dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC));
                return value;
            });
            XGDiag([NSString stringWithFormat:@"warm-up screenshot: %@", screenshotAnswer ? @"answered" : (shotLeaseBusy ? @"skipped (lease busy)" : @"no answer")]);
        } else {
            XGDiag(@"warm-up screenshot: selector unavailable");
        }
    }
    _automationEnabled = YES;
    os_log(_log, "session: established (automation enabled, ax loaded %d)", loaded ? 1 : 0);
    return YES;
}

/// The foreground app's AX element; activeApplications can be empty right
/// after loadAccessibility, so short retries are built in.
- (id)frontAppElementPID:(int *)outPID {
    XGDiag(@"front lookup: entered");
    SEL activeSelector = NSSelectorFromString(@"activeApplications");
    SEL pidSelector = NSSelectorFromString(@"processIdentifier");
    if (!_ax || !XGSignatureValid(_ax, activeSelector, "@", @[])) {
        if (outPID) *outPID = 0;
        return nil;
    }
    id front = nil;
    int frontPid = 0;
    for (NSInteger attempt = 0; attempt < 4 && front == nil; attempt++) {
        if (attempt > 0) [NSThread sleepForTimeInterval:1.5];
        NSArray *active = XGBounded(4.0, nil, ^id {
            return ((NSArray * (*)(id, SEL))objc_msgSend)(_ax, activeSelector);
        }) ?: @[];
        for (id element in active) {
            int pid = XGSignatureValid(element, pidSelector, "i", @[])
                ? ((int (*)(id, SEL))objc_msgSend)(element, pidSelector) : 0;
            if (pid > 0) {
                front = element;
                frontPid = pid;
                break;
            }
        }
    }
    if (outPID) *outPID = frontPid;
    return front;
}

- (NSArray<NSDictionary<NSString *, id> *> *)observeForegroundPID:(int *)outPID error:(NSError **)error {
    if (!self.isRunning) {
        if (error) *error = [NSError errorWithDomain:@"XueBridge" code:10
            userInfo:@{NSLocalizedDescriptionKey: @"session not running"}];
        return @[];
    }
    int frontPid = 0;
    id front = [self frontAppElementPID:&frontPid];
    XGDiag([NSString stringWithFormat:@"observe: front lookup done, pid=%d", frontPid]);
    if (outPID) *outPID = frontPid;
    if (!front) {
        if (error) *error = [NSError errorWithDomain:@"XueBridge" code:11
            userInfo:@{NSLocalizedDescriptionKey: @"no foreground app element"}];
        return @[];
    }
    NSMutableDictionary *parameters = [NSMutableDictionary dictionary];
    SEL defaultsSelector = NSSelectorFromString(@"defaultParameters");
    SEL snapshotSelector = NSSelectorFromString(@"requestSnapshotForElement:attributes:parameters:error:");
    // ABI-validated private calls only; a signature drift reports code 21
    // instead of sending a malformed request to the daemon.
    if (!XGSignatureValid(_ax, defaultsSelector, "@", @[])
        || !XGSignatureValid(_ax, snapshotSelector, "@", @[@"@", @"@", @"@", @"^@"])) {
        if (error) *error = [NSError errorWithDomain:@"XueBridge" code:21
            userInfo:@{NSLocalizedDescriptionKey: @"AX snapshot ABI mismatch"}];
        return @[];
    }
    id defaults = ((id (*)(id, SEL))objc_msgSend)(_ax, defaultsSelector);
    if ([defaults isKindOfClass:NSDictionary.class]) [parameters addEntriesFromDictionary:defaults];
    // The verified traversal shape: bounded depth/width keeps large app trees
    // servable; the daemon refuses some unbounded shapes outright.
    parameters[@"maxDepth"] = @12;
    parameters[@"maxChildren"] = @2000;
    parameters[@"maxArrayCount"] = @2000;
    parameters[@"traverseFromParentsToChildren"] = @YES;

    NSArray *requestAttributes = XGDriverSnapshotAttributes();
    if ([XGDaemonGuard() isBusy]) {
        // A previous timed-out request's thread is still running and holds
        // the lease; issuing another stacks daemon work and has wedged
        // testmanagerd before. Refuse until the worker finishes.
        XGDiag(@"snapshot: skipped, previous request still in flight");
        if (error) *error = [NSError errorWithDomain:@"XueBridge" code:13
            userInfo:@{NSLocalizedDescriptionKey: @"previous snapshot still in flight"}];
        return @[];
    }
    __block BOOL firstCompleted = NO;
    id (^requestBlock)(void) = ^id {
        NSError *snapshotError = nil;
        id value = ((id (*)(id, SEL, id, id, id, NSError **))objc_msgSend)(
            _ax, snapshotSelector, front, requestAttributes, parameters, &snapshotError);
        if (value == nil && snapshotError) {
            XGDiag([NSString stringWithFormat:@"snapshot error: %@/%ld", snapshotError.domain, (long)snapshotError.code]);
        }
        return value;
    };
    // The lease is taken inside the worker and released when the worker
    // finishes; a timed-out attempt abandons the result but keeps the lease.
    id response = XGGuardedBounded(8.0, nil, &firstCompleted, requestBlock);
    if (!response && firstCompleted) {
        // One retry: a first-read miss right after the warm-up is cheaper
        // than failing the whole observation. Only a completed-but-empty
        // attempt is retried; an abandoned timeout keeps its lease and must
        // never be followed by a second daemon request.
        [NSThread sleepForTimeInterval:1.0];
        __block BOOL retryCompleted = NO;
        response = XGGuardedBounded(8.0, nil, &retryCompleted, requestBlock);
    }
    if (!response) {
        XGDiag(@"snapshot: both attempts unanswered");
        if (error) *error = [NSError errorWithDomain:@"XueBridge" code:12
            userInfo:@{NSLocalizedDescriptionKey: @"snapshot unanswered in 8 s"}];
        return @[];
    }
    id root = nil;
    @try { root = [response valueForKey:@"_rootElementSnapshot"]; } @catch (__unused NSException *e) {}
    if (!root) root = response;
    NSMutableArray<NSDictionary<NSString *, id> *> *elements = [NSMutableArray array];
    [self collectElementsFromSnapshot:root into:elements depth:0];
    typedef CFStringRef (*CopyAppIdentifier)(int);
    static CopyAppIdentifier copyIdentifier;
    static dispatch_once_t identifierOnce;
    dispatch_once(&identifierOnce, ^{
        void *library = dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices", RTLD_LAZY);
        if (library) copyIdentifier = (CopyAppIdentifier)dlsym(library, "SBSCopyDisplayIdentifierForProcessID");
    });
    if (copyIdentifier && elements.count > 0) {
        NSString *identifier = CFBridgingRelease(copyIdentifier(frontPid));
        if ([identifier isKindOfClass:NSString.class] && identifier.length > 0) {
            NSMutableDictionary *first = [elements[0] mutableCopy];
            first[@"appBundleID"] = identifier;
            elements[0] = first;
        }
    }
    NSUInteger framed = 0;
    for (NSDictionary *entry in elements) { if (entry[@"frame"]) framed++; }
    XGDiag([NSString stringWithFormat:@"snapshot: elements=%lu framed=%lu", (unsigned long)elements.count, (unsigned long)framed]);
    os_log(_log, "observe: foreground pid %d, %lu elements", frontPid, (unsigned long)elements.count);
    return elements;
}

- (void)collectElementsFromSnapshot:(id)snapshot into:(NSMutableArray<NSDictionary<NSString *, id> *> *)elements depth:(NSInteger)depth {
    if (!snapshot || depth > 12 || elements.count >= 800) return;
    NSMutableDictionary<NSString *, id> *entry = [NSMutableDictionary dictionary];
    SEL typeSel = NSSelectorFromString(@"elementType");
    if ([snapshot respondsToSelector:typeSel]) {
        NSInteger type = ((NSInteger (*)(id, SEL))objc_msgSend)(snapshot, typeSel);
        entry[@"type"] = @(type);
    }
    SEL frameSel = NSSelectorFromString(@"frame");
    NSMethodSignature *frameSignature = [snapshot methodSignatureForSelector:frameSel];
    if (frameSignature && strcmp(frameSignature.methodReturnType, @encode(CGRect)) == 0) {
        CGRect frame = ((CGRect (*)(id, SEL))objc_msgSend)(snapshot, frameSel);
        if (!CGRectIsNull(frame) && !CGRectIsInfinite(frame)
            && isfinite(frame.origin.x) && isfinite(frame.origin.y)
            && isfinite(frame.size.width) && isfinite(frame.size.height)
            && CGRectGetWidth(frame) > 0 && CGRectGetHeight(frame) > 0) {
            entry[@"frame"] = [NSValue valueWithCGRect:frame];
        }
    }
    for (NSString *key in @[@"identifier", @"label", @"value"]) {
        SEL valueSel = NSSelectorFromString(key);
        if ([snapshot respondsToSelector:valueSel]) {
            id value = ((id (*)(id, SEL))objc_msgSend)(snapshot, valueSel);
            if ([value isKindOfClass:NSString.class] && [(NSString *)value length] > 0) {
                entry[key] = value;
            }
        }
    }
    for (NSString *key in @[@"enabled", @"hasFocus", @"hasKeyboardFocus"]) {
        SEL flagSel = NSSelectorFromString(key);
        if ([snapshot respondsToSelector:flagSel]) {
            entry[key] = ((BOOL (*)(id, SEL))objc_msgSend)(snapshot, flagSel) ? @YES : @NO;
        }
    }
    // Non-empty text-bearing or interactive entries are worth the model's
    // attention; purely structural containers still carry children below.
    [elements addObject:entry];
    SEL childrenSel = NSSelectorFromString(@"children");
    if ([snapshot respondsToSelector:childrenSel]) {
        NSArray *children = ((NSArray * (*)(id, SEL))objc_msgSend)(snapshot, childrenSel);
        for (id child in children) {
            [self collectElementsFromSnapshot:child into:elements depth:depth + 1];
        }
    }
}

- (BOOL)tapAtPoint:(CGPoint)point error:(NSError **)error {
    return [self synthesizeFrom:point to:point drag:NO error:error];
}

- (BOOL)dragFrom:(CGPoint)start to:(CGPoint)end error:(NSError **)error {
    return [self synthesizeFrom:start to:end drag:YES error:error];
}

- (BOOL)synthesizeFrom:(CGPoint)point to:(CGPoint)end drag:(BOOL)drag error:(NSError **)error {
    if (!self.isRunning || !_proxy) {
        if (error) *error = [NSError errorWithDomain:@"XueBridge" code:20
            userInfo:@{NSLocalizedDescriptionKey: @"session not running"}];
        return NO;
    }
    Class pathClass = NSClassFromString(@"XCPointerEventPath");
    Class recordClass = NSClassFromString(@"XCSynthesizedEventRecord");
    SEL initTouch = NSSelectorFromString(@"initForTouchAtPoint:offset:");
    SEL liftUp = NSSelectorFromString(@"liftUpAtOffset:");
    SEL move = NSSelectorFromString(@"moveToPoint:atOffset:");
    SEL initRecord = NSSelectorFromString(@"initWithName:interfaceOrientation:");
    SEL addPath = NSSelectorFromString(@"addPointerEventPath:");
    SEL synthesize = NSSelectorFromString(@"_XCT_synthesizeEvent:implicitConfirmationInterval:completion:");
    SEL synthesizeLegacy = NSSelectorFromString(@"_XCT_synthesizeEvent:completion:");
    BOOL dispatchABI = XGSignatureValid(_proxy, synthesize, "v", @[@"@", @"d", @"@?"])
        || XGSignatureValid(_proxy, synthesizeLegacy, "v", @[@"@", @"@?"]);
    if (!pathClass || !recordClass || !dispatchABI
        || ![pathClass instancesRespondToSelector:initTouch]
        || ![pathClass instancesRespondToSelector:liftUp]
        || (drag && ![pathClass instancesRespondToSelector:move])
        || ![recordClass instancesRespondToSelector:addPath]) {
        if (error) *error = [NSError errorWithDomain:@"XueBridge" code:21
            userInfo:@{NSLocalizedDescriptionKey: @"event synthesis API unavailable"}];
        return NO;
    }
    id path = ((id (*)(id, SEL, CGPoint, double))objc_msgSend)([pathClass alloc], initTouch, point, 0.0);
    if (!path) {
        if (error) *error = [NSError errorWithDomain:@"XueBridge" code:22
            userInfo:@{NSLocalizedDescriptionKey: @"pointer event path unavailable"}];
        return NO;
    }
    if (drag) ((void (*)(id, SEL, CGPoint, double))objc_msgSend)(path, move, end, 0.35);
    ((void (*)(id, SEL, double))objc_msgSend)(path, liftUp, drag ? 0.4 : 0.05);
    NSString *name = drag ? @"xue drag" : @"xue tap";
    id record = [recordClass instancesRespondToSelector:initRecord]
        ? ((id (*)(id, SEL, id, long))objc_msgSend)([recordClass alloc], initRecord, name, 1)
        : ((id (*)(id, SEL, id))objc_msgSend)([recordClass alloc], NSSelectorFromString(@"initWithName:"), name);
    if ([record respondsToSelector:addPath]) {
        ((void (*)(id, SEL, id))objc_msgSend)(record, addPath, path);
    }
    __block NSString *outcome = @"no_reply";
    dispatch_semaphore_t replied = dispatch_semaphore_create(0);
    // The three-arg variant with implicitConfirmationInterval 0 is the
    // competitor-verified path; the legacy two-arg form stays as a fallback.
    if ([_proxy respondsToSelector:synthesize]) {
        ((void (*)(id, SEL, id, double, void (^)(NSError *)))objc_msgSend)(_proxy, synthesize, record, 0.0, ^(NSError *synthError) {
            outcome = synthError ? @"refused" : @"accepted";
            dispatch_semaphore_signal(replied);
        });
    } else {
        ((void (*)(id, SEL, id, void (^)(NSError *)))objc_msgSend)(_proxy, synthesizeLegacy, record, ^(NSError *synthError) {
            outcome = synthError ? @"refused" : @"accepted";
            dispatch_semaphore_signal(replied);
        });
    }
    dispatch_semaphore_wait(replied, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
    os_log(_log, "%@: %@", drag ? @"drag" : @"tap", outcome);
    if (![outcome isEqualToString:@"accepted"]) {
        if (error) *error = [NSError errorWithDomain:@"XueBridge" code:23
            userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"%@ %@", drag ? @"drag" : @"tap", outcome]}];
        return NO;
    }
    return YES;
}

- (int)foregroundProcessID {
    if (!self.isRunning) return 0;
    int pid = 0;
    [self frontAppElementPID:&pid];
    return pid;
}

- (BOOL)launchAppWithBundleID:(NSString *)bundleID error:(NSError **)error {
    if (!self.isRunning || !_proxy) {
        if (error) *error = [NSError errorWithDomain:@"XueBridge" code:30
            userInfo:@{NSLocalizedDescriptionKey: @"session not running"}];
        return NO;
    }
    SEL launchSelector = NSSelectorFromString(@"_XCT_launchApplicationWithBundleID:arguments:environment:completion:");
    if (!XGSignatureValid(_proxy, launchSelector, "v", @[@"@", @"@", @"@", @"@?"])) {
        if (error) *error = [NSError errorWithDomain:@"XueBridge" code:31
            userInfo:@{NSLocalizedDescriptionKey: @"launch API unavailable or ABI mismatch"}];
        return NO;
    }
    __block NSString *outcome = @"no_reply";
    dispatch_semaphore_t replied = dispatch_semaphore_create(0);
    ((void (*)(id, SEL, NSString *, NSArray *, NSDictionary *, void (^)(NSError *)))objc_msgSend)(
        _proxy, launchSelector, bundleID, @[], @{}, ^(NSError *launchError) {
            outcome = launchError ? [NSString stringWithFormat:@"refused/%@-%ld", launchError.domain, (long)launchError.code]
                                  : @"accepted";
            dispatch_semaphore_signal(replied);
        });
    dispatch_semaphore_wait(replied, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));
    os_log(_log, "launch %@: %@", bundleID, outcome);
    if (![outcome isEqualToString:@"accepted"]) {
        if (error) *error = [NSError errorWithDomain:@"XueBridge" code:32
            userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"launch %@", outcome]}];
        return NO;
    }
    return YES;
}

- (nullable NSData *)captureScreenWithError:(NSError **)error {
    id screen = [NSClassFromString(@"XCUIScreen") respondsToSelector:NSSelectorFromString(@"mainScreen")]
        ? ((id (*)(Class, SEL))objc_msgSend)(NSClassFromString(@"XCUIScreen"), NSSelectorFromString(@"mainScreen")) : nil;
    NSData *data = XGBounded(5.0, nil, ^id {
        SEL capture = NSSelectorFromString(@"screenshot");
        if (![screen respondsToSelector:capture]) return nil;
        id image = ((id (*)(id, SEL))objc_msgSend)(screen, capture);
        SEL png = NSSelectorFromString(@"PNGRepresentation");
        return [image respondsToSelector:png] ? ((id (*)(id, SEL))objc_msgSend)(image, png) : nil;
    });
    XGDiag([NSString stringWithFormat:@"screen capture: bytes=%lu", (unsigned long)([data isKindOfClass:NSData.class] ? data.length : 0)]);
    if (![data isKindOfClass:NSData.class] || data.length == 0) {
        if (error) *error = [NSError errorWithDomain:@"XueBridge" code:40 userInfo:@{NSLocalizedDescriptionKey: @"screen capture unavailable"}];
        return nil;
    }
    return data;
}

- (void)cancelPendingStart {
    @synchronized (self) {
        if (!_activationRequest) return;
        [self stop];
    }
}

- (void)stop {
    id owned;
    XGSessionActivationRequest *pending;
    @synchronized (self) {
        owned = _session;
        pending = _activationRequest;
        _activationRequest = nil;
        _session = nil;
        _proxy = nil;
        _ax = nil;
        _automationEnabled = NO;
    }
    @synchronized (XueBridgeDeviceSession.class) {
        if (owned && XueBridgeOwnedSharedSession == owned) XueBridgeOwnedSharedSession = nil;
    }
    // Do not invalidate a session while its synchronous enable is still on
    // the stack. The worker owns late cleanup; the checked gate grants that
    // cleanup to exactly one caller, including cancel/complete races.
    if (!pending || [pending.activation cancel]) XGInvalidateSession(owned);
    os_log(_log, "session: disconnected (pending=%d)", pending != nil);
}

- (void)dealloc {
    [self stop];
}

@end

NS_ASSUME_NONNULL_END
