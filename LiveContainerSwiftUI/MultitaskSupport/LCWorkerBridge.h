//
//  LCWorkerBridge.h
//  LiveContainerSwiftUI
//
//  Dynamic bridge for TrollStore multi-LC worker orchestration on iOS 15+.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface LCWorkerBridge : NSObject

+ (BOOL)isApplicationInstalledWithBundleId:(NSString *)bundleId;
+ (BOOL)launchApplicationWithBundleId:(NSString *)bundleId viaTrollStoreJIT:(BOOL)useTrollStoreJIT;
+ (BOOL)terminateApplicationWithBundleId:(NSString *)bundleId pid:(int32_t)pid;
+ (void)bringHostToForeground;
+ (void)beginBackgroundKeepAlive;
+ (void)endBackgroundKeepAlive;

@end

NS_ASSUME_NONNULL_END
