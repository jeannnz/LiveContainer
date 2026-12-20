//
//  LCWorkerBridge.m
//  LiveContainerSwiftUI
//
//  Dynamic bridge invoking LaunchServices / BackBoardServices APIs available under TrollStore entitlements.
//

#import "LCWorkerBridge.h"
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <signal.h>

typedef void (*BKSTerminateFn)(NSString *bundleID, int reasonID, BOOL reportOtherClients, NSString *description);
typedef BOOL (*LSOpenBoolURLFn)(id, SEL, NSURL *, NSDictionary *);
typedef BOOL (*LSOpenAppFn)(id, SEL, NSString *);
typedef BOOL (*LSAppInstalledFn)(id, SEL, NSString *);
typedef id (*BKSAssertionInitFn)(id, SEL, int, unsigned int, unsigned int, NSString *);

static id sKeepAliveAssertion = nil;
static BOOL sHasKeepAliveBgTask = NO;
static UIBackgroundTaskIdentifier sKeepAliveBgTask = 0;

static id LCGetLSApplicationWorkspace(void) {
    Class cls = NSClassFromString(@"LSApplicationWorkspace");
    if (!cls) return nil;
    SEL sel = NSSelectorFromString(@"defaultWorkspace");
    if (![cls respondsToSelector:sel]) return nil;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    return [cls performSelector:sel];
#pragma clang diagnostic pop
}

static void *LCBackBoardServicesHandle(void) {
    static void *handle = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        handle = dlopen("/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices", RTLD_LAZY);
    });
    return handle;
}

@implementation LCWorkerBridge

+ (BOOL)isApplicationInstalledWithBundleId:(NSString *)bundleId {
    if (bundleId.length == 0) return NO;
    id workspace = LCGetLSApplicationWorkspace();
    if (!workspace) return NO;
    SEL sel = NSSelectorFromString(@"applicationIsInstalled:");
    if (![workspace respondsToSelector:sel]) return NO;
    IMP imp = [workspace methodForSelector:sel];
    if (!imp) return NO;
    return ((LSAppInstalledFn)imp)(workspace, sel, bundleId);
}

+ (BOOL)launchApplicationWithBundleId:(NSString *)bundleId viaTrollStoreJIT:(BOOL)useTrollStoreJIT {
    if (bundleId.length == 0) return NO;
    NSLog(@"[LCWorker] launch bundleId=%@ useJIT=%d", bundleId, useTrollStoreJIT ? 1 : 0);
    id workspace = LCGetLSApplicationWorkspace();

    if (useTrollStoreJIT) {
        NSString *encoded = [bundleId stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLQueryAllowedCharacterSet];
        NSURL *jitURL = [NSURL URLWithString:[NSString stringWithFormat:@"apple-magnifier://enable-jit?bundle-id=%@", encoded ?: bundleId]];
        if (!jitURL) return NO;

        __block BOOL isForeground = NO;
        void (^checkState)(void) = ^{
            isForeground = (UIApplication.sharedApplication.applicationState == UIApplicationStateActive);
        };
        if (NSThread.isMainThread) {
            checkState();
        } else {
            dispatch_sync(dispatch_get_main_queue(), checkState);
        }

        if (isForeground) {
            __block BOOL opened = NO;
            void (^openBlock)(void) = ^{
                UIApplication *app = UIApplication.sharedApplication;
                if ([app canOpenURL:jitURL]) {
                    [app openURL:jitURL options:@{} completionHandler:nil];
                    opened = YES;
                }
            };
            if (NSThread.isMainThread) {
                openBlock();
            } else {
                dispatch_sync(dispatch_get_main_queue(), openBlock);
            }
            if (opened) {
                NSLog(@"[LCWorker] opened TrollStore JIT URL in foreground for %@", bundleId);
                return YES;
            }
        }

        if (workspace) {
            SEL openSensitiveSel = NSSelectorFromString(@"openSensitiveURL:withOptions:");
            if ([workspace respondsToSelector:openSensitiveSel]) {
                IMP imp = [workspace methodForSelector:openSensitiveSel];
                if (imp && ((LSOpenBoolURLFn)imp)(workspace, openSensitiveSel, jitURL, nil)) {
                    NSLog(@"[LCWorker] opened TrollStore JIT URL via LSApplicationWorkspace for %@", bundleId);
                    return YES;
                }
            }
        }

        __block BOOL fallbackOpened = NO;
        void (^fallbackBlock)(void) = ^{
            UIApplication *app = UIApplication.sharedApplication;
            if ([app canOpenURL:jitURL]) {
                [app openURL:jitURL options:@{} completionHandler:nil];
                fallbackOpened = YES;
            }
        };
        if (NSThread.isMainThread) {
            fallbackBlock();
        } else {
            dispatch_sync(dispatch_get_main_queue(), fallbackBlock);
        }
        NSLog(@"[LCWorker] TrollStore JIT URL fallback result=%d for %@", fallbackOpened ? 1 : 0, bundleId);
        return fallbackOpened;
    }

    if (!workspace) return NO;
    SEL openAppSel = NSSelectorFromString(@"openApplicationWithBundleID:");
    if (![workspace respondsToSelector:openAppSel]) return NO;
    IMP imp = [workspace methodForSelector:openAppSel];
    if (!imp) return NO;
    BOOL ok = ((LSOpenAppFn)imp)(workspace, openAppSel, bundleId);
    NSLog(@"[LCWorker] openApplicationWithBundleID=%@ ok=%d", bundleId, ok ? 1 : 0);
    return ok;
}

+ (BOOL)terminateApplicationWithBundleId:(NSString *)bundleId pid:(int32_t)pid {
    BOOL issued = NO;
    if (bundleId.length > 0) {
        void *bks = LCBackBoardServicesHandle();
        if (bks) {
            BKSTerminateFn termFn = (BKSTerminateFn)dlsym(bks, "BKSTerminateApplicationForReasonAndReportWithDescription");
            if (termFn) {
                termFn(bundleId, 1, NO, @"WOS LC host terminated worker");
                issued = YES;
            }
        }
    }
    if (pid > 0) {
        if (kill(pid, SIGTERM) == 0) {
            issued = YES;
        }
    }
    return issued;
}

+ (void)bringHostToForeground {
    NSString *hostBundleId = NSBundle.mainBundle.bundleIdentifier;
    if (hostBundleId.length == 0) return;
    [self launchApplicationWithBundleId:hostBundleId viaTrollStoreJIT:NO];
}

+ (void)beginBackgroundKeepAlive {
    void (^work)(void) = ^{
        if (!sKeepAliveAssertion) {
            LCBackBoardServicesHandle();
            Class assertionCls = NSClassFromString(@"BKSProcessAssertion");
            SEL initSel = NSSelectorFromString(@"initWithPID:flags:reason:name:");
            if (assertionCls && [assertionCls instancesRespondToSelector:initSel]) {
                id raw = [assertionCls alloc];
                IMP imp = [raw methodForSelector:initSel];
                if (imp) {
                    // flags=0x7 (PreventTaskSuspend | PreventTaskThrottleDown | WantsForegroundResourcePriority), reason=4 (FinishTask)
                    sKeepAliveAssertion = ((BKSAssertionInitFn)imp)(raw, initSel, getpid(), 0x7, 4, @"WOSLCControlCenterHost");
                }
            }
        }
        if (!sHasKeepAliveBgTask) {
            UIBackgroundTaskIdentifier taskId = [UIApplication.sharedApplication beginBackgroundTaskWithName:@"WOSLCControlCenterHost" expirationHandler:^{
                if (sHasKeepAliveBgTask) {
                    UIBackgroundTaskIdentifier expired = sKeepAliveBgTask;
                    sHasKeepAliveBgTask = NO;
                    sKeepAliveBgTask = 0;
                    [UIApplication.sharedApplication endBackgroundTask:expired];
                }
            }];
            if (taskId != UIBackgroundTaskInvalid) {
                sKeepAliveBgTask = taskId;
                sHasKeepAliveBgTask = YES;
            }
        }
    };
    if (NSThread.isMainThread) {
        work();
    } else {
        dispatch_async(dispatch_get_main_queue(), work);
    }
}

+ (void)endBackgroundKeepAlive {
    void (^work)(void) = ^{
        if (sKeepAliveAssertion) {
            SEL invSel = NSSelectorFromString(@"invalidate");
            if ([sKeepAliveAssertion respondsToSelector:invSel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                [sKeepAliveAssertion performSelector:invSel];
#pragma clang diagnostic pop
            }
            sKeepAliveAssertion = nil;
        }
        if (sHasKeepAliveBgTask) {
            UIBackgroundTaskIdentifier taskId = sKeepAliveBgTask;
            sHasKeepAliveBgTask = NO;
            sKeepAliveBgTask = 0;
            [UIApplication.sharedApplication endBackgroundTask:taskId];
        }
    };
    if (NSThread.isMainThread) {
        work();
    } else {
        dispatch_async(dispatch_get_main_queue(), work);
    }
}

@end
