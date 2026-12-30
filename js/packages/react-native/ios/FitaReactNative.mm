// The native module of @fita-sh/react-native on iOS (https://fita.sh/docs/sdk):
//
//   - storage: small files in Library/Application Support/sh.fita.react-native, outside iCloud backups.
//     Writing is synchronous and atomic: the error that brings the app down reaches the disk whole;
//   - sending: through URLSession, off the JavaScript thread, without following redirects and only under the
//     host given in init;
//   - the device: the app's bundle id and version, the system, when the process was born and bytes from
//     SecRandomCopyBytes;
//   - the app's start: what FitaStarts measured, for the device traces;
//   - native crashes: Fita's iOS SDK (Fita, in Swift), through the FitaNativeBridge bridge.
//
// Nothing here throws in the app: a failure becomes nil, @NO or status 0.
#import "FitaReactNative.h"
#import "FitaStarts.h"

#import <Security/Security.h>
#import <UIKit/UIKit.h>
#import <sys/sysctl.h>
#import <sys/utsname.h>

#if __has_include(<FitaReactNative/FitaReactNative-Swift.h>)
#import <FitaReactNative/FitaReactNative-Swift.h>
#else
#import "FitaReactNative-Swift.h"
#endif

static const NSUInteger kMaxFile = 8 * 1024 * 1024;
static NSString *gAllowedHost = nil;
static BOOL gFirstStart = YES;

// Refuses redirects: the key does not go to another address.
@interface FitaNoRedirect : NSObject <NSURLSessionTaskDelegate>
@end

@implementation FitaNoRedirect
- (void)URLSession:(NSURLSession *)session
                          task:(NSURLSessionTask *)task
    willPerformHTTPRedirection:(NSHTTPURLResponse *)response
                    newRequest:(NSURLRequest *)request
             completionHandler:(void (^)(NSURLRequest *_Nullable))completionHandler
{
  completionHandler(nil);
}
@end

@implementation FitaReactNative

RCT_EXPORT_MODULE(FitaReactNative)

+ (BOOL)requiresMainQueueSetup
{
  return NO;
}

- (std::shared_ptr<facebook::react::TurboModule>)getTurboModule:
    (const facebook::react::ObjCTurboModule::InitParams &)params
{
  return std::make_shared<facebook::react::NativeFitaReactNativeSpecJSI>(params);
}

#pragma mark - storage

+ (NSURL *_Nullable)folder
{
  NSURL *base = [[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory
                                                      inDomains:NSUserDomainMask].firstObject;
  if (base == nil) return nil;
  NSURL *dir = [base URLByAppendingPathComponent:@"sh.fita.react-native" isDirectory:YES];
  if (![[NSFileManager defaultManager] fileExistsAtPath:dir.path]) {
    [[NSFileManager defaultManager] createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil];
    // outside backups: a backup restored on another device does not take this one's id or queue
    [dir setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
  }
  return dir;
}

+ (NSURL *_Nullable)fileNamed:(NSString *)name
{
  static NSRegularExpression *valid;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    valid = [NSRegularExpression regularExpressionWithPattern:@"^[a-z0-9-]{1,64}$" options:0 error:nil];
  });
  if (name.length == 0 || [valid numberOfMatchesInString:name options:0 range:NSMakeRange(0, name.length)] != 1) {
    return nil;
  }
  return [[self folder] URLByAppendingPathComponent:name isDirectory:NO];
}

- (NSString *_Nullable)read:(NSString *)name
{
  NSURL *url = [FitaReactNative fileNamed:name];
  if (url == nil) return nil;
  NSData *data = [NSData dataWithContentsOfURL:url options:0 error:nil];
  if (data == nil || data.length > kMaxFile) return nil;
  return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}

- (NSNumber *)write:(NSString *)name text:(NSString *)text
{
  NSURL *url = [FitaReactNative fileNamed:name];
  NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
  if (url == nil || data == nil || data.length > kMaxFile) return @NO;
  return @([data writeToURL:url options:NSDataWritingAtomic error:nil]);
}

- (NSNumber *)remove:(NSString *)name
{
  NSURL *url = [FitaReactNative fileNamed:name];
  if (url == nil) return @NO;
  if (![[NSFileManager defaultManager] fileExistsAtPath:url.path]) return @YES;
  return @([[NSFileManager defaultManager] removeItemAtURL:url error:nil]);
}

#pragma mark - the device

// when the process was born, in ms since 1970
+ (double)processStart
{
  struct kinfo_proc info;
  size_t size = sizeof(info);
  int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
  if (sysctl(mib, 4, &info, &size, NULL, 0) != 0) return 0;
  struct timeval start = info.kp_proc.p_starttime;
  return start.tv_sec * 1000.0 + start.tv_usec / 1000.0;
}

- (NSString *)info
{
  NSBundle *bundle = [NSBundle mainBundle];
  NSString *app = bundle.bundleIdentifier ?: @"";
  NSString *version = [bundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"";
  NSString *build = [bundle objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"";
  UIDevice *device = [UIDevice currentDevice];
  struct utsname sys;
  uname(&sys);
  BOOL first = gFirstStart;
  gFirstStart = NO;
  NSDictionary *out = @{
    @"app" : app,
    @"version" : version,
    @"os" : @"ios",
    @"processStart" : @([FitaReactNative processStart]),
    @"firstStart" : @(first),
    @"contexts" : @{
      @"os" : @{@"name" : @"iOS", @"version" : device.systemVersion ?: @""},
      @"device" : @{@"family" : @"iOS", @"manufacturer" : @"Apple", @"model" : @(sys.machine)},
      @"app" : @{@"app_identifier" : app, @"app_version" : version, @"app_build" : build},
      @"runtime" : @{@"name" : @"React Native"},
    },
  };
  NSData *json = [NSJSONSerialization dataWithJSONObject:out options:0 error:nil];
  return json ? [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] : @"{}";
}

- (NSString *)random:(double)bytes
{
  NSUInteger n = (NSUInteger)MAX(1, MIN(1024, bytes));
  NSMutableData *data = [NSMutableData dataWithLength:n];
  if (SecRandomCopyBytes(kSecRandomDefault, n, data.mutableBytes) != errSecSuccess) return @"";
  const unsigned char *raw = (const unsigned char *)data.bytes;
  NSMutableString *hex = [NSMutableString stringWithCapacity:n * 2];
  for (NSUInteger i = 0; i < n; i++) [hex appendFormat:@"%02x", raw[i]];
  return hex;
}

#pragma mark - the app's start

// The next start that ends, as JSON: FitaStarts sees it from before main.
- (void)nextStart:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{
  [FitaStarts next:^(NSString *start) {
    resolve(start);
  }];
}

#pragma mark - the iOS SDK, for native crashes

// Stores the host, the only address send goes to, and starts the iOS SDK only for crashes. With
// nativeCrashes: false, the key comes empty: the iOS SDK rejects it, with a warning, and only the host applies. With the
// session recording in the app too, the key comes, and crashes is false.
- (NSNumber *)startNative:(NSString *)options
{
  NSData *data = [options dataUsingEncoding:NSUTF8StringEncoding];
  NSDictionary *o = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
  if (![o isKindOfClass:[NSDictionary class]]) return @NO;
  NSString *host = [o[@"host"] isKindOfClass:[NSString class]] ? o[@"host"] : @"";
  if (host.length == 0) return @NO;
  gAllowedHost = host;
  NSString *release = [o[@"release"] isKindOfClass:[NSString class]] ? o[@"release"] : nil;
  return @([FitaNativeBridge startWithKey:o[@"key"] ?: @""
                                     host:host
                                      env:o[@"env"] ?: @"production"
                                  service:o[@"service"] ?: @""
                                  release:release
                                  crashes:![o[@"crashes"] isEqual:@NO]]);
}

- (void)identify:(NSString *)personId
{
  [FitaNativeBridge identify:personId];
}

- (void)setContext:(NSString *)context
{
  // the variants and the screen from JavaScript, which the crash stores right away and carries on the next launch
  [FitaNativeBridge setContext:context];
}

- (void)close
{
  [FitaNativeBridge close];
}

#pragma mark - sending

- (void)send:(NSString *)url
              headers:(NSString *)headers
                 body:(NSString *)body
     maxResponseBytes:(double)maxResponseBytes
              resolve:(RCTPromiseResolveBlock)resolve
               reject:(RCTPromiseRejectBlock)reject
{
  NSString *host = gAllowedHost;
  NSURL *target = [NSURL URLWithString:url];
  if (host == nil || target == nil || ![url hasPrefix:[host stringByAppendingString:@"/"]] ||
      [url containsString:@"@"] || [url containsString:@"\\"]) {
    resolve(@"{\"status\":0}");
    return;
  }
  static NSURLSession *session;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    config.timeoutIntervalForRequest = 10;
    config.HTTPCookieStorage = nil;
    config.URLCache = nil;
    session = [NSURLSession sessionWithConfiguration:config delegate:[FitaNoRedirect new] delegateQueue:nil];
  });
  NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:target];
  request.HTTPMethod = @"POST";
  request.HTTPBody = [body dataUsingEncoding:NSUTF8StringEncoding];
  NSData *h = [headers dataUsingEncoding:NSUTF8StringEncoding];
  NSDictionary *fields = h ? [NSJSONSerialization JSONObjectWithData:h options:0 error:nil] : nil;
  if ([fields isKindOfClass:[NSDictionary class]]) {
    for (NSString *key in fields) {
      if ([fields[key] isKindOfClass:[NSString class]]) [request setValue:fields[key] forHTTPHeaderField:key];
    }
  }
  NSUInteger max = (NSUInteger)MAX(0, MIN(4 * 1024 * 1024, maxResponseBytes));
  [[session dataTaskWithRequest:request
              completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
                NSHTTPURLResponse *http = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
                if (error != nil || http == nil) {
                  resolve(@"{\"status\":0}");
                  return;
                }
                NSMutableDictionary *r = [NSMutableDictionary dictionaryWithObject:@(http.statusCode) forKey:@"status"];
                NSString *retry = [http valueForHTTPHeaderField:@"Retry-After"];
                if (retry) r[@"retryAfter"] = retry;
                if (data.length > 0 && max > 0) {
                  NSData *cut = data.length > max ? [data subdataWithRange:NSMakeRange(0, max)] : data;
                  NSString *text = [[NSString alloc] initWithData:cut encoding:NSUTF8StringEncoding];
                  if (text) r[@"body"] = text;
                }
                NSData *json = [NSJSONSerialization dataWithJSONObject:r options:0 error:nil];
                resolve(json ? [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] : @"{\"status\":0}");
              }] resume];
}

@end
