//
//  LCWorkerBridge.m
//  LiveContainerSwiftUI
//
//  Dynamic bridge invoking LaunchServices / BackBoardServices APIs available under TrollStore entitlements.
//

#import "LCWorkerBridge.h"
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <dlfcn.h>
#import <errno.h>
#import <objc/message.h>
#import <signal.h>
#import <spawn.h>
#import <sys/wait.h>
#import <unistd.h>

extern char **environ;

#ifndef POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE
#define POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE 1
#endif
extern int posix_spawnattr_set_persona_np(const posix_spawnattr_t * __restrict, uid_t, uint32_t);
extern int posix_spawnattr_set_persona_uid_np(const posix_spawnattr_t * __restrict, uid_t);
extern int posix_spawnattr_set_persona_gid_np(const posix_spawnattr_t * __restrict, gid_t);

typedef void (*BKSTerminateFn)(NSString *bundleID, int reasonID, BOOL reportOtherClients, NSString *description);
typedef BOOL (*LSOpenBoolURLFn)(id, SEL, NSURL *, NSDictionary *);
typedef BOOL (*LSOpenAppFn)(id, SEL, NSString *);
typedef BOOL (*LSAppInstalledFn)(id, SEL, NSString *);
typedef id (*BKSAssertionInitFn)(id, SEL, int, unsigned int, unsigned int, NSString *);

static id sKeepAliveAssertion = nil;
static BOOL sHasKeepAliveBgTask = NO;
static UIBackgroundTaskIdentifier sKeepAliveBgTask = 0;
static AVAudioPlayer *sSilentAudioPlayer = nil;

static NSData *LCCreateSilentWAVData(void) {
    const uint32_t sampleRate = 8000;
    const uint16_t numChannels = 1;
    const uint16_t bitsPerSample = 8;
    const uint32_t dataSize = sampleRate; // 1 second
    const uint32_t byteRate = sampleRate * numChannels * (bitsPerSample / 8);
    const uint16_t blockAlign = numChannels * (bitsPerSample / 8);
    const uint32_t riffChunkSize = 36 + dataSize;
    const uint32_t fmtChunkSize = 16;
    const uint16_t audioFormat = 1; // PCM

    NSMutableData *wav = [NSMutableData dataWithCapacity:44 + dataSize];
    [wav appendBytes:"RIFF" length:4];
    [wav appendBytes:&riffChunkSize length:4];
    [wav appendBytes:"WAVE" length:4];
    [wav appendBytes:"fmt " length:4];
    [wav appendBytes:&fmtChunkSize length:4];
    [wav appendBytes:&audioFormat length:2];
    [wav appendBytes:&numChannels length:2];
    [wav appendBytes:&sampleRate length:4];
    [wav appendBytes:&byteRate length:4];
    [wav appendBytes:&blockAlign length:2];
    [wav appendBytes:&bitsPerSample length:2];
    [wav appendBytes:"data" length:4];
    [wav appendBytes:&dataSize length:4];

    uint8_t *samples = malloc(dataSize);
    if (samples) {
        memset(samples, 0x80, dataSize); // unsigned 8-bit PCM silence midpoint
        [wav appendBytes:samples length:dataSize];
        free(samples);
    }
    return wav;
}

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

+ (BOOL)hasRootJITHelper {
    NSString *helperPath = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"wos-jit-helper"];
    return access(helperPath.fileSystemRepresentation, X_OK) == 0;
}

+ (int32_t)enableJITForPID:(int32_t)pid {
    if (pid <= 1) {
        return -EINVAL;
    }
    NSString *helperPath = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"wos-jit-helper"];
    const char *execPath = helperPath.fileSystemRepresentation;
    if (!execPath || access(execPath, X_OK) != 0) {
        NSLog(@"[LCWorker] wos-jit-helper missing or not executable: %@", helperPath);
        return -ENOENT;
    }

    char pidStr[32];
    snprintf(pidStr, sizeof(pidStr), "%d", pid);
    char *argv[] = { (char *)execPath, pidStr, NULL };

    posix_spawnattr_t attr;
    if (posix_spawnattr_init(&attr) != 0) {
        return -errno;
    }
    posix_spawnattr_set_persona_np(&attr, 99, POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE);
    posix_spawnattr_set_persona_uid_np(&attr, 0);
    posix_spawnattr_set_persona_gid_np(&attr, 0);

    pid_t childPid = 0;
    int spawnErr = posix_spawn(&childPid, execPath, NULL, &attr, argv, environ);
    posix_spawnattr_destroy(&attr);
    if (spawnErr != 0) {
        NSLog(@"[LCWorker] wos-jit-helper spawn failed targetPid=%d err=%d", pid, spawnErr);
        return -spawnErr;
    }

    int status = 0;
    while (waitpid(childPid, &status, 0) < 0 && errno == EINTR) {}
    int32_t rc = -1;
    if (WIFEXITED(status)) {
        rc = (int32_t)WEXITSTATUS(status);
    } else if (WIFSIGNALED(status)) {
        rc = (int32_t)(128 + WTERMSIG(status));
    }
    NSLog(@"[LCWorker] wos-jit-helper targetPid=%d rc=%d", pid, rc);
    return rc;
}

+ (void)bringHostToForeground {
    NSString *hostBundleId = NSBundle.mainBundle.bundleIdentifier;
    if (hostBundleId.length == 0) return;
    [self launchApplicationWithBundleId:hostBundleId viaTrollStoreJIT:NO];
}

+ (void)beginBackgroundKeepAlive {
    void (^work)(void) = ^{
        // 1. Mix-with-others silent playback keeps host WS alive under iOS 15 runningboardd without muting game audio.
        if (!sSilentAudioPlayer) {
            NSError *sessionErr = nil;
            AVAudioSession *session = [AVAudioSession sharedInstance];
            [session setCategory:AVAudioSessionCategoryPlayback
                     withOptions:AVAudioSessionCategoryOptionMixWithOthers
                           error:&sessionErr];
            if (!sessionErr) {
                [session setActive:YES error:&sessionErr];
            }
            if (sessionErr) {
                NSLog(@"[LCWorker] AVAudioSession keep-alive setup error: %@", sessionErr.localizedDescription);
            }
            NSError *playerErr = nil;
            AVAudioPlayer *player = [[AVAudioPlayer alloc] initWithData:LCCreateSilentWAVData() error:&playerErr];
            if (player && !playerErr) {
                player.numberOfLoops = -1;
                player.volume = 0.0f;
                [player prepareToPlay];
                BOOL started = [player play];
                sSilentAudioPlayer = player;
                NSLog(@"[LCWorker] silent audio keep-alive started=%d", started ? 1 : 0);
            } else {
                NSLog(@"[LCWorker] AVAudioPlayer init error: %@", playerErr.localizedDescription);
            }
        } else if (!sSilentAudioPlayer.isPlaying) {
            [[AVAudioSession sharedInstance] setActive:YES error:nil];
            [sSilentAudioPlayer play];
        }

        // 2. BackBoard assertion + UIKit background task as secondary safeguard.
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
        if (sSilentAudioPlayer) {
            [sSilentAudioPlayer stop];
            sSilentAudioPlayer = nil;
            [[AVAudioSession sharedInstance] setActive:NO
                                           withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                                                 error:nil];
            NSLog(@"[LCWorker] silent audio keep-alive stopped");
        }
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
