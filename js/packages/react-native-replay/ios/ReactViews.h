#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// What the recording asks about each view: the same protocol as in js/packages/react-native/ios/FitaReplayHost.swift.
@protocol FitaReplayViews <NSObject>
- (NSInteger)kindOfView:(UIView *)view;
- (nullable NSNumber *)choiceForView:(UIView *)view;
- (BOOL)isPlainClass:(Class)type;
- (nullable NSAttributedString *)wordsInView:(UIView *)view;
- (BOOL)isTouchableView:(UIView *)view;
@end

/// React Native's views, for the session recording. Almost everything in a screen is an `RCTViewComponentView`: what it is
/// comes from the accessibility props, and, in an app without them, from how the views next to it look. The rules are the
/// ones of ReactViews.java.
@interface FitaReactViews : NSObject <FitaReplayViews>
@end

NS_ASSUME_NONNULL_END
