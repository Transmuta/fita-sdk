// The app's start, for the device traces: see FitaStarts.mm.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface FitaStarts : NSObject
// The next start that ends goes to `resolve`, as JSON. Only the last one to ask gets it.
+ (void)next:(void (^)(NSString *start))resolve;
@end

NS_ASSUME_NONNULL_END
