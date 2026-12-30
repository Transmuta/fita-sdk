// Hands what JavaScript says over to the recording of Fita's iOS SDK (https://fita.sh/docs/sdk). The SDK is in the pod of
// @fita-sh/react-native, whose FitaReplayHost is looked for by its name: without it, nothing is recorded, and nothing here
// throws in the app.
#import "FitaReactNativeReplay.h"
#import "ReactViews.h"

/// FitaReplayHost, of js/packages/react-native/ios/FitaReplayHost.swift.
@protocol FitaReplayHosting
+ (void)startIgnoring:(NSArray<NSString *> *)names views:(id<FitaReplayViews>)views;
+ (void)visitOf:(NSString *)visitorId session:(NSString *)sessionId startedAt:(double)startedAt;
+ (void)failed:(NSString *)message where:(NSString *)where;
+ (void)off;
@end

static Class<FitaReplayHosting> FitaHost(void)
{
  static Class host;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    host = NSClassFromString(@"FitaReplayHost");
    if (host == nil) {
      NSLog(@"[fita] the session recording is not in the app: update @fita-sh/react-native and run pod install again.");
    }
  });
  return host;
}

@implementation FitaReactNativeReplay

RCT_EXPORT_MODULE(FitaReactNativeReplay)

+ (BOOL)requiresMainQueueSetup
{
  return NO;
}

- (std::shared_ptr<facebook::react::TurboModule>)getTurboModule:
    (const facebook::react::ObjCTurboModule::InitParams &)params
{
  return std::make_shared<facebook::react::NativeFitaReactNativeReplaySpecJSI>(params);
}

- (void)start:(NSArray *)ignoreScreens
{
  NSMutableArray<NSString *> *names = [NSMutableArray array];
  for (id name in ignoreScreens) {
    if ([name isKindOfClass:[NSString class]]) [names addObject:name];
  }
  [FitaHost() startIgnoring:names views:[FitaReactViews new]];
}

- (void)visit:(NSString *)visitorId sessionId:(NSString *)sessionId startedAt:(double)startedAt
{
  [FitaHost() visitOf:visitorId ?: @"" session:sessionId ?: @"" startedAt:startedAt];
}

- (void)failed:(NSString *)message where:(NSString *)where
{
  [FitaHost() failed:message ?: @"" where:where ?: @""];
}

- (void)off
{
  [FitaHost() off];
}

@end
