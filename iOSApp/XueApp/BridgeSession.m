#import "BridgeSession.h"
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <unistd.h>

// The daemon in-flight lease is implemented in BridgeDeviceSession.m and
// shared with XueCore's checked semantics (DeviceInFlightGuard); the probe
// holds it too so a diagnostic snapshot cannot stack on product daemon work.
@import XueCore;
DeviceInFlightGuard *XGDaemonGuard(void);
id XGGuardedBounded(NSTimeInterval seconds, NSString **exceptionOut, BOOL *completedOut, id (^work)(void));

// Private XCTest selectors discovered by runtime inspection (runbook stage 4).
// Declared here as facts to probe, not asserted as a stable contract.
@interface NSObject (XueBridgeSessionProbePrivateAPI)
+ (id)sharedSessionPromiseAndImplicitlyInitiateSession:(BOOL)start;
+ (id)connectionForInitiatingSharedSession;
+ (void)sessionWithConnection:(id)connection completion:(void (^)(id, NSError *))completion;
- (BOOL)promiseFulfilled;
- (id)value;
- (NSError *)error;
- (BOOL)supportsAutomationMode;
- (BOOL)enableAutomationModeWithError:(NSError **)error;
- (id)registerInvalidationHandler:(void (^)(void))handler;
- (id)connection;
- (void)invalidate;
@end

// Stage-5 probe helpers: snapshot request and harmless tap, mirroring the
// runbook-verified API surface. Facts only.
@interface NSObject (XueBridgeProbeAX)
- (id)accessibilityInterface;
- (BOOL)loadAccessibility:(NSError **)error;
- (NSArray *)activeApplications;
- (id)requestSnapshotForElement:(id)element attributes:(id)attributes parameters:(id)parameters error:(NSError **)error;
- (id)defaultParameters;
- (int)processIdentifier;
@end

static NSArray *XGSnapshotAttributes(void);
static NSMutableDictionary *XGSnapshotAttributesDiagnostics(void);

static NSMutableDictionary *XGSnapshotDiagnostics = nil;

static NSArray *XGSnapshotAttributes(void) {
    static NSArray *attributes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        XGSnapshotDiagnostics = [NSMutableDictionary dictionary];
        NSArray<NSString *> *keyPaths = @[@"elementType", @"frame",
                                          @"enabled", @"hasFocus", @"hasKeyboardFocus", @"children"];
        NSArray *mapped = keyPaths;
        Class snapshotClass = NSClassFromString(@"XCElementSnapshot");
        SEL mapSelector = NSSelectorFromString(@"axAttributesForElementSnapshotKeyPaths:isMacOS:");
        if (!snapshotClass) {
            XGSnapshotDiagnostics[@"diagnostic"] = @"XCElementSnapshot class not found";
        } else if (![snapshotClass respondsToSelector:mapSelector]) {
            XGSnapshotDiagnostics[@"diagnostic"] = @"mapping selector not available";
        } else {
            id result = ((id (*)(Class, SEL, id, BOOL))objc_msgSend)(snapshotClass, mapSelector, keyPaths, NO);
            XGSnapshotDiagnostics[@"mappedClass"] = NSStringFromClass([result class]);
            if ([result isKindOfClass:NSSet.class]) result = [(NSSet *)result allObjects];
            if ([result isKindOfClass:NSArray.class] && [(NSArray *)result count] > 0) {
                mapped = result;
                XGSnapshotDiagnostics[@"mappedCount"] = [NSString stringWithFormat:@"%lu", (unsigned long)[result count]];
            } else {
                XGSnapshotDiagnostics[@"diagnostic"] = @"mapping returned empty or non-array";
            }
        }
        attributes = mapped;
    });
    return attributes;
}

/// Runs `block` on a background queue with a timeout; returns nil on timeout.
/// Accessibility calls can hang when the AX server is not ready, so every one
/// of them is bounded (the runbook records hangs otherwise).
static id XGBounded(NSTimeInterval seconds, NSString **exceptionOut, id (^block)(void)) {
    __block id result = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @try {
            result = block();
        } @catch (NSException *exception) {
            if (exceptionOut) *exceptionOut = exception.name ?: @"exception";
            result = nil;
        }
        dispatch_semaphore_signal(done);
    });
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC))) != 0) {
        if (exceptionOut) *exceptionOut = @"timeout";
        return nil;
    }
    return result;
}

static NSString *XGErrorCodeSummary(NSError *error) {
    return error ? [NSString stringWithFormat:@"error code %ld", (long)error.code] : @"unknown error";
}

/// Appends a progress line to Documents/bridge-progress.txt (the same file the
/// Swift probe writes) so a hang can be located to the exact call.
static void XGProbeLog(NSString *line) {
    static NSString *path;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
        path = [docs stringByAppendingPathComponent:@"bridge-progress.txt"];
    });
    NSString *entry = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], line];
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
    if (handle) {
        @try {
            [handle seekToEndOfFile];
            [handle writeData:[entry dataUsingEncoding:NSUTF8StringEncoding]];
        } @finally {
            [handle closeFile];
        }
    } else {
        [entry writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
}

/// Selector names on `cls` whose name contains `needle`, semicolon-joined and
/// capped. Facts for the runbook: which automation APIs this session or proxy
/// actually offers on this OS build.
static NSString *XGSelectorNames(Class cls, NSString *needle, NSUInteger cap) {
    if (!cls) return @"class nil";
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (unsigned int i = 0; i < count && names.count < cap; i++) {
        NSString *name = NSStringFromSelector(method_getName(methods[i]));
        if ([name containsString:needle]) [names addObject:name];
    }
    free(methods);
    return names.count ? [names componentsJoinedByString:@"; "] : @"none";
}

@interface XueSessionProbeTree : NSObject
+ (void)appendSnapshotLines:(id)snapshot into:(NSMutableArray<NSString *> *)lines depth:(NSInteger)depth maxDepth:(NSInteger)maxDepth;
@end

@implementation XueSessionProbeTree
+ (void)appendSnapshotLines:(id)snapshot into:(NSMutableArray<NSString *> *)lines depth:(NSInteger)depth maxDepth:(NSInteger)maxDepth {
    if (!snapshot || depth > maxDepth || lines.count >= 14) return;
    NSString *elementType = nil;
    CGRect frame = CGRectZero;
    SEL typeSel = NSSelectorFromString(@"elementType");
    if ([snapshot respondsToSelector:typeSel]) {
        NSInteger type = ((NSInteger (*)(id, SEL))objc_msgSend)(snapshot, typeSel);
        elementType = [NSString stringWithFormat:@"%ld", (long)type];
    }
    SEL frameSel = NSSelectorFromString(@"frame");
    if ([snapshot respondsToSelector:frameSel]) {
        NSValue *frameValue = ((NSValue * (*)(id, SEL))objc_msgSend)(snapshot, frameSel);
        if ([frameValue isKindOfClass:NSValue.class]) frame = [frameValue CGRectValue];
    }
    [lines addObject:[NSString stringWithFormat:@"d%ld type=%@ frame=(%.0f,%.0f,%.0f,%.0f)",
        (long)depth, elementType ?: @"?",
        frame.origin.x, frame.origin.y, frame.size.width, frame.size.height]];
    SEL childrenSel = NSSelectorFromString(@"children");
    if ([snapshot respondsToSelector:childrenSel]) {
        NSArray *children = ((NSArray * (*)(id, SEL))objc_msgSend)(snapshot, childrenSel);
        if ([children isKindOfClass:NSArray.class]) {
            for (id child in children) {
                [self appendSnapshotLines:child into:lines depth:depth + 1 maxDepth:maxDepth];
                if (lines.count >= 14) break;
            }
        }
    }
}
@end

@implementation XueBridgeSessionProbe

+ (NSDictionary<NSString *, NSString *> *)probeReadAndTapReport {
    NSMutableDictionary<NSString *, NSString *> *result = [NSMutableDictionary dictionary];

    // 1. Establish a session (explicit-connection route) and keep it for the
    // probe's duration.
    NSMutableDictionary<NSString *, NSString *> *sessionFacts = [NSMutableDictionary dictionary];
    id session = [self establishOwnedSessionInto:sessionFacts];
    for (NSString *key in sessionFacts) result[[NSString stringWithFormat:@"session.%@", key]] = sessionFacts[key];
    if (!session) {
        result[@"error"] = @"session not established";
        return result;
    }
    // Session capability facts and liveness: supportsAutomationMode is the
    // process-level declaration (a UI-test runner's session reports yes; a
    // product process reported no in round 5), and the invalidation handler
    // records whether the session died during the probe.
    BOOL supports = [session respondsToSelector:NSSelectorFromString(@"supportsAutomationMode")]
        && ((BOOL (*)(id, SEL))objc_msgSend)(session, NSSelectorFromString(@"supportsAutomationMode"));
    result[@"supportsAutomationMode"] = supports ? @"yes" : @"no";
    XGProbeLog([NSString stringWithFormat:@"probe: supportsAutomationMode=%@", supports ? @"yes" : @"no"]);
    __block BOOL invalidated = NO;
    if ([session respondsToSelector:NSSelectorFromString(@"registerInvalidationHandler:")]) {
        ((id (*)(id, SEL, id))objc_msgSend)(session, NSSelectorFromString(@"registerInvalidationHandler:"), ^{ invalidated = YES; });
    }

    XGProbeLog(@"probe: fetching daemonProxy");
    id proxy = [session respondsToSelector:NSSelectorFromString(@"daemonProxy")]
        ? ((id (*)(id, SEL))objc_msgSend)(session, NSSelectorFromString(@"daemonProxy")) : nil;
    if (!proxy) {
        result[@"error"] = @"daemonProxy unavailable";
        XGProbeLog(@"probe: daemonProxy unavailable");
        return result;
    }
    XGProbeLog(@"probe: daemonProxy ready");

    // When the synchronous enableAutomationModeWithError: never answers (round
    // 5-6: product process without a UI-test session), ask the daemon proxy's
    // message-channel twin with a bounded wait, so a real reply or error is
    // recorded instead of a hang. The reply block's shape is checked against
    // the method signature first: the disable twin's reply takes no arguments.
    BOOL syncEnableFailed = [sessionFacts[@"automationMode"] isEqualToString:@"failed"];
    SEL asyncEnable = NSSelectorFromString(@"_XCT_enableAutomationModeWithReply:");
    if (syncEnableFailed) {
        NSMethodSignature *signature = [proxy methodSignatureForSelector:asyncEnable];
        if (signature && signature.numberOfArguments == 3
            && !strcmp([signature getArgumentTypeAtIndex:2], "@?")) {
            XGProbeLog(@"probe: async enableAutomationMode sent");
            __block NSString *asyncOutcome = @"no_reply";
            dispatch_semaphore_t replied = dispatch_semaphore_create(0);
            void (^reply)(void) = ^{
                asyncOutcome = @"answered";
                dispatch_semaphore_signal(replied);
            };
            ((void (*)(id, SEL, id))objc_msgSend)(proxy, asyncEnable, reply);
            dispatch_semaphore_wait(replied, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));
            result[@"asyncEnableAutomation"] = asyncOutcome;
            XGProbeLog([NSString stringWithFormat:@"probe: async enableAutomation %@", asyncOutcome]);
        } else {
            result[@"asyncEnableAutomation"] = signature
                ? [NSString stringWithFormat:@"unexpected signature (%lu args)", (unsigned long)signature.numberOfArguments]
                : @"selector unavailable";
            XGProbeLog([NSString stringWithFormat:@"probe: async enableAutomation %@", result[@"asyncEnableAutomation"]]);
        }
    }

    // Method-surface facts: which automation-related selectors the session and
    // its daemon proxy actually offer on this build, so the next step does not
    // guess API names.
    result[@"session.automationSelectors"] = XGSelectorNames([session class], @"utomation", 40);
    result[@"proxy.automationSelectors"] = XGSelectorNames([proxy class], @"utomation", 40);
    result[@"proxy.synthesizeSelectors"] = XGSelectorNames([proxy class], @"ynthesize", 20);
    id runnerAuto = NSClassFromString(@"XCTRunnerAutomationSession");
    result[@"runnerAutomationClass"] = runnerAuto ? @"registered" : @"not registered";
    if (runnerAuto) {
        result[@"runnerAutomationSelectors"] = XGSelectorNames(object_getClass(runnerAuto), @"", 60);
        result[@"runnerAutomationInstanceSelectors"] = XGSelectorNames(runnerAuto, @"", 60);
    }
    // The support declaration and the runner's own automation-session request:
    // recorded as typed facts, not called blindly.
    SEL support = NSSelectorFromString(@"applicationAutomationSessionSupport");
    if ([session respondsToSelector:support]) {
        NSMethodSignature *sig = [session methodSignatureForSelector:support];
        const char *rt = sig.methodReturnType;
        if (sig.numberOfArguments == 2 && (rt[0] == 'c' || rt[0] == 'B' || rt[0] == 'q' || rt[0] == 'i' || rt[0] == 'l')) {
            long value = ((long (*)(id, SEL))objc_msgSend)(session, support);
            result[@"applicationAutomationSessionSupport"] = [NSString stringWithFormat:@"%ld (type %c)", value, rt[0]];
        } else {
            result[@"applicationAutomationSessionSupport"] = [NSString stringWithFormat:@"type %s, %lu args", rt, (unsigned long)sig.numberOfArguments - 2];
        }
    }
    // The runner asks testmanagerd for an automation session on behalf of a
    // test target. Asking for this process's own pid is the last untried
    // route; the reply block is declared argumentless (an arm64 callee may
    // safely ignore extra register arguments) and bounded.
    SEL requestAuto = NSSelectorFromString(@"requestAutomationSessionForTestTargetWithPID:preferredBackendPath:reply:");
    if ([session respondsToSelector:requestAuto]) {
        NSMethodSignature *sig = [session methodSignatureForSelector:requestAuto];
        if (sig.numberOfArguments == 5
            && strcmp([sig getArgumentTypeAtIndex:2], @encode(int)) == 0
            && strcmp([sig getArgumentTypeAtIndex:3], "@") == 0
            && strcmp([sig getArgumentTypeAtIndex:4], "@?") == 0) {
            XGProbeLog(@"probe: requestAutomationSession sent (own pid)");
            __block NSString *reqOutcome = @"no_reply";
            dispatch_semaphore_t replied = dispatch_semaphore_create(0);
            void (^reply)(void) = ^{ reqOutcome = @"answered"; dispatch_semaphore_signal(replied); };
            ((void (*)(id, SEL, int, id, id))objc_msgSend)(session, requestAuto, (int)getpid(), nil, reply);
            dispatch_semaphore_wait(replied, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC));
            result[@"requestAutomationSession"] = reqOutcome;
            XGProbeLog([NSString stringWithFormat:@"probe: requestAutomationSession %@", reqOutcome]);
        } else {
            result[@"requestAutomationSession"] = @"signature mismatch";
        }
    }
    // Which bundle ids this build refuses for automation sessions — policy
    // stated by the system itself, if it answers.
    SEL unsupportedLocal = NSSelectorFromString(@"requestUnsupportedBundleIdentifiersForAutomationSessions:");
    if ([session respondsToSelector:unsupportedLocal]) {
        NSMethodSignature *sig = [session methodSignatureForSelector:unsupportedLocal];
        if (sig.numberOfArguments == 2 && strcmp(sig.methodReturnType, "@") == 0) {
            id answer = ((id (*)(id, SEL))objc_msgSend)(session, unsupportedLocal);
            result[@"unsupportedBundleIdentifiers"] = [answer isKindOfClass:NSArray.class]
                ? ([answer count] ? [answer componentsJoinedByString:@"; "] : @"(empty list)")
                : [NSString stringWithFormat:@"non-array %@", [answer class]];
        } else {
            result[@"unsupportedBundleIdentifiers"] = [NSString stringWithFormat:@"local signature %s, %lu args", sig.methodReturnType, (unsigned long)sig.numberOfArguments - 2];
        }
    }

    // Once AX notifications flow, XCAXClient_iOS asks XCUIApplicationMonitor on
    // the main queue, which throws outside a UI-test process (observed by the
    // mechanism reference); quiet it so reads stay safe in this product process.
    static dispatch_once_t quietOnce;
    dispatch_once(&quietOnce, ^{
        Class client = NSClassFromString(@"XCAXClient_iOS");
        SEL selector = NSSelectorFromString(@"handleAccessibilityNotification:fromElement:payload:");
        Method method = client ? class_getInstanceMethod(client, selector) : NULL;
        // The notification argument is a number, not an object; the block takes
        // plain pointers so nothing is retained.
        if (method) {
            method_setImplementation(method, imp_implementationWithBlock(^(__unused void *me, __unused void *notification, __unused void *element, __unused void *payload) {}));
        }
    });

    // 2. The accessibility client; load accessibility once for this session so
    // third-party apps answer (system apps answer either way).
    Class deviceClass = NSClassFromString(@"XCUIDevice");
    id device = deviceClass ? ((id (*)(Class, SEL))objc_msgSend)(deviceClass, NSSelectorFromString(@"sharedDevice")) : nil;
    id ax = [device respondsToSelector:NSSelectorFromString(@"accessibilityInterface")]
        ? ((id (*)(id, SEL))objc_msgSend)(device, NSSelectorFromString(@"accessibilityInterface")) : nil;
    // An unavailable AX client must not hide the input experiment below, so
    // this is a fact, not an early return.
    if (!ax) result[@"error"] = @"accessibilityInterface unavailable";
    if ([ax respondsToSelector:NSSelectorFromString(@"loadAccessibility:")]) {
        XGProbeLog(@"probe: loadAccessibility begin");
        __block NSString *why = nil;
        id loaded = XGBounded(4.0, nil, ^id {
            NSError *loadError = nil;
            BOOL done = ((BOOL (*)(id, SEL, NSError **))objc_msgSend)(ax, NSSelectorFromString(@"loadAccessibility:"), &loadError);
            why = XGErrorCodeSummary(loadError);
            return done ? @YES : @NO;
        });
        result[@"accessibilityLoaded"] = [loaded isEqual:@YES] ? @"yes" : @"no";
        if (![loaded isEqual:@YES]) result[@"accessibilityLoadError"] = why ?: @"no answer in 4 s";
        XGProbeLog([NSString stringWithFormat:@"probe: loadAccessibility %@", result[@"accessibilityLoaded"]]);
    }

    // 3. Foreground element: the single active application's AX element.
    XGProbeLog(@"probe: activeApplications begin");
    NSArray *active = XGBounded(4.0, nil, ^id {
        return [ax respondsToSelector:NSSelectorFromString(@"activeApplications")]
            ? ((NSArray * (*)(id, SEL))objc_msgSend)(ax, NSSelectorFromString(@"activeApplications")) : nil;
    }) ?: @[];
    result[@"activeApps"] = [NSString stringWithFormat:@"%lu", (unsigned long)active.count];
    XGProbeLog([NSString stringWithFormat:@"probe: activeApplications count=%lu", (unsigned long)active.count]);
    id front = nil;
    int frontPid = 0;
    for (id element in active) {
        int pid = [element respondsToSelector:NSSelectorFromString(@"processIdentifier")]
            ? ((int (*)(id, SEL))objc_msgSend)(element, NSSelectorFromString(@"processIdentifier")) : 0;
        if (pid > 0) { front = element; frontPid = pid; break; }
    }
    if (!front || frontPid <= 0) {
        // A missing foreground element still leaves the input experiment
        // meaningful, so record and continue.
        result[@"error"] = @"no foreground app element";
    } else {
        result[@"foregroundPid"] = [NSString stringWithFormat:@"%d", frontPid];
    }

    // 4. Read the tree before the input (bounded depth/children).
    SEL snapshotSelector = NSSelectorFromString(@"requestSnapshotForElement:attributes:parameters:error:");
    NSMutableDictionary *parameters = [NSMutableDictionary dictionary];
    id rootBefore = nil;
    NSMutableArray<NSString *> *beforeLines = [NSMutableArray array];
    if (front && [ax respondsToSelector:snapshotSelector]) {
        id defaults = XGBounded(2.0, nil, ^id {
            return [ax respondsToSelector:NSSelectorFromString(@"defaultParameters")]
                ? ((id (*)(id, SEL))objc_msgSend)(ax, NSSelectorFromString(@"defaultParameters")) : nil;
        });
        if ([defaults isKindOfClass:NSDictionary.class]) [parameters addEntriesFromDictionary:defaults];
        parameters[@"maxDepth"] = @8;
        parameters[@"maxChildren"] = @2000;
        parameters[@"maxArrayCount"] = @2000;
        parameters[@"traverseFromParentsToChildren"] = @YES;

        __block NSError *snapshotError = nil;
        __block NSString *snapshotException = nil;
        NSArray *attributes = XGSnapshotAttributes();
        result[@"snapshotAttributeCount"] = [NSString stringWithFormat:@"%lu (%@) diag=%@", (unsigned long)attributes.count, [attributes.firstObject class], XGSnapshotDiagnostics[@"diagnostic"] ?: XGSnapshotDiagnostics[@"mappedClass"] ?: @"mapped"];
        XGProbeLog(@"probe: requestSnapshot begin");
        BOOL probeLeaseBusy = [XGDaemonGuard() isBusy];
        __block BOOL probeCompleted = NO;
        id response = probeLeaseBusy ? nil : XGGuardedBounded(6.0, &snapshotException, &probeCompleted, ^id {
            NSError *error = nil;
            id value = ((id (*)(id, SEL, id, id, id, NSError **))objc_msgSend)(ax, snapshotSelector, front, attributes, parameters, &error);
            if (value == nil && error) snapshotError = error;
            return value;
        });
        XGProbeLog(response ? @"probe: requestSnapshot returned"
                            : (probeLeaseBusy ? @"probe: requestSnapshot skipped (lease busy)" : @"probe: requestSnapshot failed/timeout"));
        if (response) {
            id root = nil;
            @try { root = [response valueForKey:@"_rootElementSnapshot"]; } @catch (__unused NSException *e) {}
            if (!root) root = response;
            rootBefore = root;
            [XueSessionProbeTree appendSnapshotLines:root into:beforeLines depth:0 maxDepth:4];
            result[@"beforeTreeLines"] = [NSString stringWithFormat:@"%lu", (unsigned long)beforeLines.count];
            for (NSUInteger i = 0; i < beforeLines.count && i < 4; i++) {
                result[[NSString stringWithFormat:@"before.%lu", (unsigned long)i]] = beforeLines[i];
            }
        } else {
            result[@"snapshotError"] = snapshotError ? XGErrorCodeSummary(snapshotError) : @"nil response";
            result[@"snapshotException"] = snapshotException ?: @"";
        }
    }

    // 5. One harmless tap near the top edge of the screen (navigation title
    // area — no interactive element), through the session's event synthesis.
    Class pathClass = NSClassFromString(@"XCPointerEventPath");
    Class recordClass = NSClassFromString(@"XCSynthesizedEventRecord");
    if (!pathClass || !recordClass) {
        result[@"error"] = @"event synthesis classes unavailable";
        return result;
    }
    CGRect screen = UIScreen.mainScreen.bounds;
    CGPoint harmlessPoint = CGPointMake(screen.size.width / 2.0, 4.0);
    SEL initTouch = NSSelectorFromString(@"initForTouchAtPoint:offset:");
    id path = [pathClass instancesRespondToSelector:initTouch]
        ? ((id (*)(id, SEL, CGPoint, double))objc_msgSend)([pathClass alloc], initTouch, harmlessPoint, 0.0) : nil;
    if (!path) {
        result[@"error"] = @"pointer event path unavailable";
        return result;
    }
    ((void (*)(id, SEL, double))objc_msgSend)(path, NSSelectorFromString(@"liftUpAtOffset:"), 0.05);
    id record = [recordClass instancesRespondToSelector:NSSelectorFromString(@"initWithName:interfaceOrientation:")]
        ? ((id (*)(id, SEL, id, long))objc_msgSend)([recordClass alloc], NSSelectorFromString(@"initWithName:interfaceOrientation:"), @"xue probe tap", 1)
        : ((id (*)(id, SEL, id))objc_msgSend)([recordClass alloc], NSSelectorFromString(@"initWithName:"), @"xue probe tap");
    SEL addPath = NSSelectorFromString(@"addPointerEventPath:");
    if ([record respondsToSelector:addPath]) {
        ((void (*)(id, SEL, id))objc_msgSend)(record, addPath, path);
    }
    // Round 7 method enumeration: this build's proxy offers only the
    // two-piece variant; the three-piece selector resolves through remote
    // forwarding but is never answered (round-6 tap no_reply).
    SEL synthesize = NSSelectorFromString(@"_XCT_synthesizeEvent:completion:");
    if (![proxy respondsToSelector:synthesize]) {
        result[@"error"] = @"_XCT_synthesizeEvent unavailable";
        return result;
    }
    __block NSString *tapOutcome = @"no_reply";
    dispatch_semaphore_t tapped = dispatch_semaphore_create(0);
    XGProbeLog(@"probe: synthesize tap sent");
    ((void (*)(id, SEL, id, void (^)(NSError *)))objc_msgSend)(proxy, synthesize, record, ^(NSError *e) {
        tapOutcome = e ? XGErrorCodeSummary(e) : @"accepted";
        dispatch_semaphore_signal(tapped);
    });
    dispatch_semaphore_wait(tapped, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
    result[@"tap"] = tapOutcome;
    if (invalidated) result[@"sessionInvalidated"] = @"yes";
    XGProbeLog([NSString stringWithFormat:@"probe: tap outcome %@", tapOutcome]);

    // Close the owned session before returning: a lingering product session
    // wedges testmanagerd and blocks the next UI-test run's automation
    // initialization (2026-11-12 regression — the device test run failed at
    // "Timed out while enabling automation mode" while the probe session was
    // still open).
    id owned = XGOwnedSharedSession;
    if (owned && [owned respondsToSelector:NSSelectorFromString(@"invalidate")]) {
        ((void (*)(id, SEL))objc_msgSend)(owned, NSSelectorFromString(@"invalidate"));
        XGOwnedSharedSession = nil;
        result[@"probeSessionClosed"] = @"yes";
        XGProbeLog(@"probe: owned session invalidated");
    }

    // 6. Observe again after the input, only when a before-tree exists.
    if (front && rootBefore) {
        id afterResponse = XGBounded(6.0, nil, ^id {
            NSError *error = nil;
            return ((id (*)(id, SEL, id, id, id, NSError **))objc_msgSend)(ax, snapshotSelector, front, XGSnapshotAttributes(), parameters, &error);
        });
        if (afterResponse) {
            id afterRoot = nil;
            @try { afterRoot = [afterResponse valueForKey:@"_rootElementSnapshot"]; } @catch (__unused NSException *e) {}
            if (!afterRoot) afterRoot = afterResponse;
            NSMutableArray<NSString *> *afterLines = [NSMutableArray array];
            [XueSessionProbeTree appendSnapshotLines:afterRoot into:afterLines depth:0 maxDepth:4];
            result[@"afterTreeLines"] = [NSString stringWithFormat:@"%lu", (unsigned long)afterLines.count];
            result[@"afterTreeSameAsBefore"] = (beforeLines.count > 0 && [afterLines isEqualToArray:beforeLines] ? @"yes" : @"no");
        } else {
            result[@"afterSnapshotError"] = @"no answer in 6 s";
        }
    }
    return result;
}

/// Explicit-connection session establishment, the path a UI test runner uses.
/// Sequence: connectionForInitiatingSharedSession → sessionWithConnection: →
/// registerInvalidationHandler: → enableAutomationModeWithError:. No input is
/// synthesized here; reading and input verification belong to runbook stage 5.
+ (NSDictionary<NSString *, NSString *> *)establishOwnedSessionReport {
    NSMutableDictionary<NSString *, NSString *> *result = [NSMutableDictionary dictionary];
    id session = [self establishOwnedSessionInto:result];
    if (!session) return result;
    result[@"opened"] = @"yes";

    __block BOOL invalidated = NO;
    if ([session respondsToSelector:NSSelectorFromString(@"registerInvalidationHandler:")]) {
        ((id (*)(id, SEL, id))objc_msgSend)(session, NSSelectorFromString(@"registerInvalidationHandler:"), ^{
            invalidated = YES;
        });
    }

    if ([session respondsToSelector:NSSelectorFromString(@"supportsAutomationMode")]
        && ((BOOL (*)(id, SEL))objc_msgSend)(session, NSSelectorFromString(@"supportsAutomationMode"))) {
        result[@"automationMode"] = @"already-enabled";
        return result;
    }

    NSError *automationError = nil;
    BOOL enabled = [session respondsToSelector:NSSelectorFromString(@"enableAutomationModeWithError:")]
        && ((BOOL (*)(id, SEL, NSError **))objc_msgSend)(session, NSSelectorFromString(@"enableAutomationModeWithError:"), &automationError);
    result[@"automationMode"] = enabled ? @"enabled" : @"failed";
    if (!enabled) {
        result[@"automationError"] = XGErrorCodeSummary(automationError);
    }
    return result;
}

/// Establishes a session and fills `facts`. Returns the session (the caller
/// owns it) or nil on failure, in which case `facts` explains why.
// The owned session. XCTest's accessibility client (XCUIDeed's
// accessibilityInterface) and XCUIScreen reach testmanagerd through
// +[XCTRunnerDaemonSession sharedSession]; while this process holds a session
// of its own, that class method must answer it, or snapshot requests hang.
static id XGOwnedSharedSession = nil;

+ (id)establishOwnedSessionInto:(NSMutableDictionary<NSString *, NSString *> *)facts {
    Class cls = NSClassFromString(@"XCTRunnerDaemonSession");
    if (!cls) {
        facts[@"error"] = @"XCTRunnerDaemonSession class not registered";
        return nil;
    }
    if (![cls respondsToSelector:NSSelectorFromString(@"connectionForInitiatingSharedSession")]
        || ![cls respondsToSelector:NSSelectorFromString(@"sessionWithConnection:completion:")]) {
        facts[@"error"] = @"connection/session API unavailable";
        return nil;
    }

    XGProbeLog(@"establish: requesting connection");
    id connection = XGBounded(10.0, nil, ^id {
        return ((id (*)(Class, SEL))objc_msgSend)(cls, NSSelectorFromString(@"connectionForInitiatingSharedSession"));
    });
    if (!connection) {
        facts[@"error"] = @"connection is nil or timed out after 10 s";
        XGProbeLog(@"establish: connection failed");
        return nil;
    }
    XGProbeLog(@"establish: connection ready");

    __block id session = nil;
    __block NSError *openError = nil;
    dispatch_semaphore_t ready = dispatch_semaphore_create(0);
    XGProbeLog(@"establish: sessionWithConnection sent");
    ((void (*)(Class, SEL, id, void (^)(id, NSError *)))objc_msgSend)(
        cls, NSSelectorFromString(@"sessionWithConnection:completion:"),
        connection, ^(id s, NSError *e) {
            session = s;
            openError = e;
            dispatch_semaphore_signal(ready);
        });
    if (dispatch_semaphore_wait(ready, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) != 0) {
        facts[@"error"] = @"sessionWithConnection timed out after 5 s";
        XGProbeLog(@"establish: session completion timed out");
        return nil;
    }
    XGProbeLog(@"establish: session completion received");

    // XCTest's runner completes UI-automation initialization on a fresh
    // session before enabling automation mode (round-7 method enumeration
    // surfaced finishInitializationForUIAutomation). Try the same step and
    // record what answers, bounded in case it waits forever like the enable.
    SEL finishInit = NSSelectorFromString(@"finishInitializationForUIAutomation");
    if ([session respondsToSelector:finishInit]) {
        NSMethodSignature *sig = [session methodSignatureForSelector:finishInit];
        if (sig.numberOfArguments == 2) {
            XGProbeLog(@"establish: finishInitializationForUIAutomation sent");
            id finished = XGBounded(10.0, nil, ^id {
                ((void (*)(id, SEL))objc_msgSend)(session, finishInit);
                return @YES;
            });
            facts[@"finishInit"] = finished ? @"answered" : @"no answer in 10 s";
            XGProbeLog([NSString stringWithFormat:@"establish: finishInitialization %@", facts[@"finishInit"]]);
        } else {
            facts[@"finishInit"] = [NSString stringWithFormat:@"unexpected signature (%lu args)", (unsigned long)sig.numberOfArguments - 2];
            XGProbeLog([NSString stringWithFormat:@"establish: finishInitialization %@", facts[@"finishInit"]]);
        }
    } else {
        facts[@"finishInit"] = @"selector unavailable";
    }
    if (!session) {
        facts[@"openError"] = XGErrorCodeSummary(openError);
        return nil;
    }

    // Point +sharedSession at the owned session so the accessibility client's
    // requests flow through it. The original implementation stays as fallback
    // for when the process holds no session.
    static dispatch_once_t swizzleOnce;
    dispatch_once(&swizzleOnce, ^{
        Method method = class_getClassMethod(cls, NSSelectorFromString(@"sharedSession"));
        if (method) {
            IMP original = method_getImplementation(method);
            method_setImplementation(method, imp_implementationWithBlock(^(id selfClass) {
                id owned = XGOwnedSharedSession;
                if (owned) return owned;
                return ((id (*)(id, SEL))original)(selfClass, NSSelectorFromString(@"sharedSession"));
            }));
        } else {
            facts[@"sharedSessionSwizzle"] = @"method not found";
        }
    });
    XGOwnedSharedSession = session;
    if ([session respondsToSelector:NSSelectorFromString(@"enableAutomationModeWithError:")]) {
        XGProbeLog(@"establish: enabling automation mode");
        __block NSError *automationError = nil;
        __block BOOL enabled = NO;
        // Round 9 verdict: a self-launched process is never answered (the
        // request times out at exactly 60 s with XCTFuture 1000, then every
        // automation request goes no_reply), so the probe spends only 12 s
        // here instead of reproducing the full minute.
        XGBounded(12.0, nil, ^id {
            enabled = ((BOOL (*)(id, SEL, NSError **))objc_msgSend)(session, NSSelectorFromString(@"enableAutomationModeWithError:"), &automationError);
            return enabled ? @YES : @NO;
        });
        facts[@"automationMode"] = enabled ? @"enabled" : @"failed";
        XGProbeLog([NSString stringWithFormat:@"establish: automation mode %@", enabled ? @"enabled" : @"failed"]);
        if (!enabled) {
            facts[@"automationError"] = XGErrorCodeSummary(automationError);
        }
    }
    return session;
}

+ (NSDictionary<NSString *, NSString *> *)establishSessionReport {
    NSMutableDictionary<NSString *, NSString *> *result = [NSMutableDictionary dictionary];

    Class cls = NSClassFromString(@"XCTRunnerDaemonSession");
    if (!cls) {
        result[@"error"] = @"XCTRunnerDaemonSession class not registered";
        return result;
    }

    SEL promiseSelector = NSSelectorFromString(@"sharedSessionPromiseAndImplicitlyInitiateSession:");
    if (![cls respondsToSelector:promiseSelector]) {
        result[@"error"] = @"sharedSessionPromiseAndImplicitlyInitiateSession: unavailable";
        return result;
    }

    id promise = ((id (*)(Class, SEL, BOOL))objc_msgSend)(cls, promiseSelector, YES);
    if (!promise) {
        result[@"error"] = @"promise is nil";
        return result;
    }

    // Wait up to 5 s for the shared session promise; a busy or refusing
    // testmanagerd is reported as-is.
    BOOL fulfilled = NO;
    for (NSInteger i = 0; i < 500; i++) {
        fulfilled = ((BOOL (*)(id, SEL))objc_msgSend)(promise, NSSelectorFromString(@"promiseFulfilled"));
        if (fulfilled) break;
        usleep(10000);
    }
    result[@"promiseFulfilled"] = fulfilled ? @"yes" : @"no";
    if (!fulfilled) {
        result[@"error"] = @"promise not fulfilled within 5 s";
        return result;
    }

    NSError *promiseError = ((NSError * (*)(id, SEL))objc_msgSend)(promise, NSSelectorFromString(@"error"));
    if (promiseError) {
        result[@"promiseError"] = XGErrorCodeSummary(promiseError);
        return result;
    }

    id session = ((id (*)(id, SEL))objc_msgSend)(promise, NSSelectorFromString(@"value"));
    if (!session) {
        result[@"error"] = @"promise fulfilled with nil session";
        return result;
    }
    result[@"session"] = @"opened";

    BOOL supports = ((BOOL (*)(id, SEL))objc_msgSend)(session, NSSelectorFromString(@"supportsAutomationMode"));
    result[@"supportsAutomationMode"] = supports ? @"yes" : @"no";
    if (supports) {
        result[@"automationMode"] = @"already-enabled";
        return result;
    }

    NSError *automationError = nil;
    BOOL enabled = ((BOOL (*)(id, SEL, NSError **))objc_msgSend)(session, NSSelectorFromString(@"enableAutomationModeWithError:"), &automationError);
    if (enabled) {
        result[@"automationMode"] = @"enabled";
    } else {
        result[@"automationMode"] = @"failed";
        result[@"automationError"] = XGErrorCodeSummary(automationError);
    }
    return result;
}

@end
