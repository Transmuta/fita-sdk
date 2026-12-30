// The app's start, for the device's traces: see FitaShStarts.m.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Always on the main thread. The `owner` is the plugin of an engine: an app can have more than one.
@interface FitaShStarts : NSObject

/// The next start that ends on the screen of `owner` goes to `resolve`: whether it was a cold one, when it began (ms since
/// 1970) and how long it took (ms).
+ (void)next:(id)owner resolve:(void (^)(BOOL cold, int64_t at, int64_t ms))resolve;

/// The first frame of `owner` is on the screen, since `ago` ms. A negative one: it already was when the SDK turned on.
+ (void)drawn:(id)owner ago:(double)ago;

@end

NS_ASSUME_NONNULL_END
