#import "ReactViews.h"

#import <React/RCTViewComponentView.h>
#import <react/renderer/components/view/ViewProps.h>

using namespace facebook::react;
using YogaEdge = facebook::yoga::Edge;

/// The numbers FitaReplayHost.swift knows.
typedef NS_ENUM(NSInteger, FitaKind) {
  FitaKindUsual = 0,
  FitaKindPicked = 1,
  FitaKindQuiet = 2,
  FitaKindText = 3,
  FitaKindTab = 4,
};

static NSString *const kShow = @"fita-show";
static NSString *const kCover = @"fita-cover";
static NSString *const kParagraph = @"RCTParagraphComponentView";
static NSString *const kImage = @"RCTImageComponentView";
/// react-native-screens puts the screens one over the other, and draws nothing of its own. Not the whole RNS, which is also
/// how the views of react-native-svg start.
static NSString *const kScreens = @"RNSScreen";

static const int kMaxAlike = 40;
static const int kMaxWraps = 3;
/// Up to this many points, a box inside something to press is a mark: of a radio, of a check box.
static const CGFloat kMark = 32;
static const YogaEdge kEdges[] = {YogaEdge::All,   YogaEdge::Horizontal, YogaEdge::Vertical, YogaEdge::Left, YogaEdge::Top,
                                  YogaEdge::Right, YogaEdge::Bottom,     YogaEdge::Start,    YogaEdge::End};

/// Only from React Native's: the paragraph view has it in every version so far, and without it the text is a single bar.
@protocol FitaParagraph
- (NSAttributedString *)attributedText;
@end

#pragma mark - what React Native keeps of a view

/// The props of a view of React Native's, which all start with the ones of a `View`. The pointer is good while the shared one is.
namespace {
struct Said {
  explicit Said(UIView *view)
  {
    if (![view isKindOfClass:[RCTViewComponentView class]]) return;
    isReact = true;
    if ([view respondsToSelector:@selector(props)]) kept = [(RCTViewComponentView *)view props];
  }
  const ViewProps *props() const { return static_cast<const ViewProps *>(kept.get()); }

  bool isReact = false;
  Props::Shared kept;
};
} // namespace

static BOOL isBox(UIView *view)
{
  return [view isMemberOfClass:[RCTViewComponentView class]] || [NSStringFromClass([view class]) isEqualToString:kImage];
}

/// React Native puts what is in some views (with a border and `overflow: 'hidden'`) in a view between them, which is nobody's.
static BOOL isBetween(UIView *view)
{
  return [view isMemberOfClass:[UIView class]] && [view.superview isKindOfClass:[RCTViewComponentView class]];
}

static UIView *parentOf(UIView *view)
{
  UIView *parent = view.superview;
  return parent != nil && isBetween(parent) ? parent.superview : parent;
}

static NSArray<UIView *> *childrenOf(UIView *view)
{
  NSArray<UIView *> *inside = view.subviews;
  return inside.count == 1 && isBetween(inside[0]) ? inside[0].subviews : inside;
}

#pragma mark - what the app says of it

static bool isAnswerRole(Role role)
{
  switch (role) {
    case Role::Checkbox:
    case Role::Combobox:
    case Role::Meter:
    case Role::Option:
    case Role::Progressbar:
    case Role::Radio:
    case Role::Slider:
    case Role::Spinbutton:
    case Role::Switch:
      return true;
    default:
      return false;
  }
}

/// What these have is always an answer, by the names `accessibilityRole` uses.
static bool isAnswerName(const std::string &role)
{
  static const char *const answers[] = {"checkbox", "radio", "switch", "togglebutton", "combobox", "dropdownlist",
                                        "spinbutton", "adjustable", "slider", "progressbar", "option", "meter"};
  for (const char *answer : answers) {
    if (role == answer) return true;
  }
  return false;
}

static bool isAnswer(const ViewProps &props)
{
  const auto &state = props.accessibilityState;
  return (state.has_value() && state->checked != AccessibilityState::None) || isAnswerRole(props.role) ||
      isAnswerName(props.accessibilityRole);
}

static bool isTabRole(const ViewProps &props)
{
  return props.role == Role::Tab || props.accessibilityRole == "tab";
}

/// React Native does not keep a `selected: false` on iOS: it is the same as saying nothing.
static bool isSelected(const ViewProps &props)
{
  return props.accessibilityState.has_value() && props.accessibilityState->selected;
}

static bool isPressable(const ViewProps &props)
{
  return props.events[ViewEvents::Offset::Click] || props.events[ViewEvents::Offset::StartShouldSetResponder];
}

#pragma mark - what the ones next to it look like

static BOOL isPressableBox(UIView *view)
{
  if (!isBox(view)) return NO;
  Said said(view);
  return said.props() != nullptr && isPressable(*said.props());
}

/// The view that stands for `view` among others: the outermost one that holds only it.
static UIView *outermost(UIView *view)
{
  UIView *out = view;
  for (int i = 0; i < kMaxWraps; i++) {
    UIView *parent = parentOf(out);
    if (parent == nil || !isBox(parent) || childrenOf(parent).count != 1) break;
    out = parent;
  }
  return out;
}

/// What can be pressed in `place`, when it holds only that. A field, which hears touches too, is not that.
static UIView *pressableIn(UIView *place)
{
  UIView *view = place;
  for (int i = 0; i <= kMaxWraps && view != nil && isBox(view); i++) {
    if (isPressableBox(view)) return view;
    NSArray<UIView *> *inside = childrenOf(view);
    view = inside.count == 1 ? inside[0] : nil;
  }
  return nil;
}

static UIColor *fill(UIView *view)
{
  UIColor *colour = view.backgroundColor;
  return colour == nil || CGColorGetAlpha(colour.CGColor) == 0 ? nil : colour;
}

static BOOL isSameBorder(const ViewProps &a, const ViewProps &b)
{
  if (!(a.borderColors == b.borderColors)) return NO;
  for (YogaEdge edge : kEdges) {
    if (!(a.yogaStyle.border(edge) == b.yogaStyle.border(edge))) return NO;
  }
  return YES;
}

/// The same colours, also in what fills them?
static BOOL isSameLook(UIView *a, UIView *b)
{
  for (int i = 0; i <= kMaxWraps; i++) {
    if (a == nil || b == nil) return a == b;
    UIColor *one = fill(a);
    UIColor *two = fill(b);
    if (one != two && ![one isEqual:two]) return NO;
    if (lround(a.alpha * 20) != lround(b.alpha * 20)) return NO;
    Said first(a);
    Said second(b);
    if ((first.props() == nullptr) != (second.props() == nullptr)) return NO;
    if (first.props() != nullptr) {
      if (!isSameBorder(*first.props(), *second.props())) return NO;
      // an app may say it only of the chosen one
      if (isSelected(*first.props()) != isSelected(*second.props())) return NO;
    }
    NSArray<UIView *> *inA = isBox(a) ? childrenOf(a) : @[];
    NSArray<UIView *> *inB = isBox(b) ? childrenOf(b) : @[];
    a = inA.count == 1 ? inA[0] : nil;
    b = inB.count == 1 ? inB[0] : nil;
  }
  return YES;
}

static BOOL isNear(UIView *a, UIView *b, CGFloat gap)
{
  return CGRectIntersectsRect(CGRectInset(a.frame, -gap - 0.5, -gap - 0.5), b.frame);
}

/// Do the ones like it, next to it, not all look the same? Then the colours may say which one was chosen. Two buttons of
/// different colours are also covered: nothing tells them from two answers. React Native puts what is in several views in
/// only one, so the others count while each one is close to the next.
static BOOL isOddOneThere(UIView *view)
{
  UIView *place = outermost(view);
  CGFloat height = view.bounds.size.height;
  NSMutableArray<UIView *> *places = [NSMutableArray array];
  NSMutableArray<NSNumber *> *alike = [NSMutableArray array];
  BOOL isAnyOther = NO;
  for (UIView *each in place.superview.subviews) {
    if (places.count >= kMaxAlike) break;
    UIView *other = each == place ? nil : pressableIn(each);
    if (other == nil || other.isHidden || fabs(other.bounds.size.height - height) * 6 > height) continue;
    if (isTabRole(*Said(other).props())) continue;
    BOOL isSame = isSameLook(view, other);
    [places addObject:each];
    [alike addObject:@(isSame)];
    if (!isSame) isAnyOther = YES;
  }
  if (!isAnyOther) return NO;
  NSMutableArray<UIView *> *near = [NSMutableArray arrayWithObject:place];
  for (NSUInteger i = 0; i < near.count; i++) {
    for (NSUInteger k = places.count; k-- > 0;) {
      if (!isNear(near[i], places[k], height)) continue;
      if (!alike[k].boolValue) return YES;
      [near addObject:places[k]];
      [places removeObjectAtIndex:k];
      [alike removeObjectAtIndex:k];
    }
  }
  return NO;
}

/// A small box with a look of its own, inside something to press: whether it is filled is the answer.
static BOOL isMark(UIView *view, const ViewProps &props)
{
  CGSize size = view.bounds.size;
  if (size.width > kMark || size.height > kMark || size.width == 0) return NO;
  BOOL isDrawn = ![view isMemberOfClass:[RCTViewComponentView class]] || fill(view) != nil;
  for (YogaEdge edge : kEdges) isDrawn = isDrawn || props.yogaStyle.border(edge).isDefined();
  if (!isDrawn) return NO;
  UIView *out = view;
  for (int i = 0; i <= kMaxWraps; i++) {
    out = parentOf(out);
    if (out == nil || !isBox(out)) return NO;
    if (isPressableBox(out)) return YES;
  }
  return NO;
}

/// Is it in a row that goes from side to side of the screen?
static BOOL isRow(UIView *view)
{
  UIView *place = outermost(view);
  if (view.window == nil || view.bounds.size.height > 100) return NO;
  int n = 0;
  CGFloat width = 0;
  for (UIView *each in place.superview.subviews) {
    if (fabs(CGRectGetMinY(each.frame) - CGRectGetMinY(place.frame)) >= 1 || pressableIn(each) == nil) continue;
    n++;
    width += each.frame.size.width;
  }
  return n >= 2 && n <= 7 && width * 10 >= view.window.bounds.size.width * 8;
}

static NSNumber *choice(UIView *view)
{
  if ([view.accessibilityIdentifier isEqualToString:kCover]) return @NO;
  Said said(view);
  if (said.props() == nullptr) return nil;
  const std::string &name = said.props()->nativeId;
  if (name == kCover.UTF8String) return @NO;
  // React Native takes what is in a view with only a testID out of it: there, nothing says what the app chose
  return name == kShow.UTF8String ? @YES : nil;
}

static BOOL isShown(UIView *view)
{
  for (UIView *each = view; each != nil; each = each.superview) {
    if (choice(each) != nil) return choice(each).boolValue;
  }
  return NO;
}

@implementation FitaReactViews

- (NSInteger)kindOfView:(UIView *)view
{
  Said said(view);
  if (!said.isReact) return FitaKindUsual;
  // a React Native that keeps it somewhere else: nothing says whether this is an answer
  if (said.props() == nullptr) return FitaKindPicked;
  const ViewProps &props = *said.props();
  if (isAnswer(props)) return FitaKindPicked;
  if ([NSStringFromClass([view class]) isEqualToString:kParagraph] &&
      ![view respondsToSelector:@selector(attributedText)]) {
    return FitaKindText;
  }
  BOOL isTab = isTabRole(props) && isRow(view);
  if (isSelected(props)) return isTab ? FitaKindTab : FitaKindPicked;
  if (isTab || !isBox(view)) return FitaKindUsual;
  if (isPressable(props)) return isOddOneThere(view) && !isShown(view) ? FitaKindPicked : FitaKindUsual;
  return isMark(view, props) && !isShown(view) ? FitaKindQuiet : FitaKindUsual;
}

- (NSNumber *)choiceForView:(UIView *)view
{
  return choice(view);
}

- (BOOL)isPlainClass:(Class)type
{
  static NSSet<NSString *> *plain;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    plain = [NSSet setWithArray:@[
      @"RCTViewComponentView", kImage, kParagraph,
      // it draws the text of the paragraph around it, which wordsInView: already gives
      @"RCTParagraphTextView", @"RCTScrollViewComponentView", @"RCTEnhancedScrollView", @"RCTSafeAreaViewComponentView",
      @"RCTRootComponentView", @"RCTSurfaceView", @"RCTSurfaceHostingView", @"RCTSurfaceHostingProxyRootView"
    ]];
  });
  NSString *name = NSStringFromClass(type);
  return [plain containsObject:name] || [name hasPrefix:kScreens];
}

- (NSAttributedString *)wordsInView:(UIView *)view
{
  if (![NSStringFromClass([view class]) isEqualToString:kParagraph] ||
      ![view respondsToSelector:@selector(attributedText)]) {
    return nil;
  }
  return [(id<FitaParagraph>)view attributedText];
}

- (BOOL)isTouchableView:(UIView *)view
{
  if (!isBox(view) && ![NSStringFromClass([view class]) isEqualToString:kParagraph]) return NO;
  Said said(view);
  return said.props() != nullptr && isPressable(*said.props());
}

@end
