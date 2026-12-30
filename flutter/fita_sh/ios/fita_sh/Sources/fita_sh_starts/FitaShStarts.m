// The app's start on iOS (docs/new-language.md, "The app's start"). It begins to listen in +load, before main, which
// Swift does not have: by the time Dart runs, most of the start is over, and iOS has already taken `ActivePrewarm` out
// of the environment.
//
//   - cold: the process was born for the person to open the app. From its birth to the first frame Flutter puts on the
//     screen, once per process. A process iOS prewarmed, or born for something else (a silent push, a location: more
//     than 2 s between the end of the launch and the foreground), has no cold start;
//     The first content in the app's windows has to be Flutter's: behind a native screen, the engine can be ready long
//     before the person gets to it, and its first frame would count the time they took;
//   - warm: the app had already been drawn, went to the background and comes back. From willEnterForeground to the
//     first drawing;
//   - coming back from the notification or control center is no start: the app never left the foreground.
//
// It sends nothing and stores nothing: a start that ends before Dart asks for it is thrown away. Everything happens on
// the main thread, where UIKit posts its notifications and Flutter calls the plugin.
#import "FitaShStarts.h"

#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <math.h>
#import <stdlib.h>
#import <string.h>
#import <sys/sysctl.h>
#import <time.h>
#import <unistd.h>

typedef NS_ENUM(NSInteger, FitaShStartKind) { FitaShStartNone, FitaShStartCold, FitaShStartWarm };
typedef void (^FitaShStartResolve)(BOOL cold, int64_t at, int64_t ms);

// Past these, something else was in the way.
static const double kMaxColdMs = 60000;
static const double kMaxWarmMs = 10000;
// Between the end of the launch and the foreground: past this, the process was born for something else.
static const double kMaxGapMs = 2000;

static BOOL gPrewarmed = NO;
static double gBorn = -1;
static double gLaunched = -1;
static double gForegroundAt = -1;
static BOOL gDrawnOnce = NO;
static BOOL gInBackground = NO;
static FitaShStartKind gKind = FitaShStartNone;
static double gFrom = 0;
static CADisplayLink *gLink = nil;
static int gFrames = 0;
// looks, frame by frame, for the first content of a cold start, which has to be Flutter's
static CADisplayLink *gLook = nil;
static BOOL gFlutterFirst = NO;
static NSHashTable<UIWindow *> *gWindows = nil;
// the engine that was on the screen last, and the one waiting in each
static __weak id gOwner = nil;
static NSMapTable<id, FitaShStartResolve> *gWaiting = nil;

// ms of a clock that never goes back, and that counts while the device sleeps
static double FitaShNow(void)
{
  return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1e6;
}

static double FitaShWallNow(void)
{
  return [[NSDate date] timeIntervalSince1970] * 1000.0;
}

// how long ago the process was born, in ms, or -1
static double FitaShProcessAge(void)
{
  struct kinfo_proc info;
  size_t size = sizeof(info);
  int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
  if (sysctl(mib, 4, &info, &size, NULL, 0) != 0) return -1;
  struct timeval start = info.kp_proc.p_starttime;
  double age = FitaShWallNow() - (start.tv_sec * 1000.0 + start.tv_usec / 1000.0);
  return age >= 0 && age <= kMaxColdMs ? age : -1;
}

static BOOL FitaShHasFlutter(UIView *view)
{
  if (view.hidden || view.alpha < 0.01) return NO;
  Class flutter = NSClassFromString(@"FlutterView");
  if (flutter != Nil && [view isKindOfClass:flutter]) return YES;
  for (UIView *inside in view.subviews) {
    if (FitaShHasFlutter(inside)) return YES;
  }
  return NO;
}

@implementation FitaShStarts

+ (void)load
{
  const char *prewarm = getenv("ActivePrewarm");
  gPrewarmed = prewarm != NULL && strcmp(prewarm, "1") == 0;
  double age = FitaShProcessAge();
  if (age >= 0) gBorn = FitaShNow() - age;

  NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
  gWindows = [NSHashTable weakObjectsHashTable];
  [center addObserver:self selector:@selector(windowShown:) name:UIWindowDidBecomeVisibleNotification object:nil];
  [center addObserver:self selector:@selector(launched) name:UIApplicationDidFinishLaunchingNotification object:nil];
  // an app with scenes and one without them say it in different ways: the first one counts
  [center addObserver:self selector:@selector(foreground) name:UISceneWillEnterForegroundNotification object:nil];
  [center addObserver:self selector:@selector(foreground) name:UIApplicationWillEnterForegroundNotification object:nil];
  [center addObserver:self selector:@selector(foreground) name:UIApplicationDidBecomeActiveNotification object:nil];
  [center addObserver:self selector:@selector(background) name:UIApplicationDidEnterBackgroundNotification object:nil];
}

+ (void)windowShown:(NSNotification *)note
{
  if ([note.object isKindOfClass:[UIWindow class]]) [gWindows addObject:note.object];
}

// What the windows of the app have now. The first content decides: with Flutter in it, the start goes on; without, the
// person already has a screen of the app, and there is no start. A bare view is still an empty window.
+ (void)seeContent
{
  if (gKind != FitaShStartCold || gFlutterFirst) return;
  BOOL native = NO;
  for (UIWindow *window in gWindows.allObjects) {
    UIView *root = window.rootViewController.viewIfLoaded;
    if (window.hidden || window.windowLevel != UIWindowLevelNormal || root == nil) continue;
    if (FitaShHasFlutter(window)) {
      gFlutterFirst = YES;
      return;
    }
    if (root.subviews.count > 0 || ![root isMemberOfClass:[UIView class]]) native = YES;
  }
  if (native) gKind = FitaShStartNone;
}

+ (void)look:(CADisplayLink *)link
{
  [self seeContent];
  if (gKind == FitaShStartCold && !gFlutterFirst) return;
  [link invalidate];
  if (gLook == link) gLook = nil;
}

+ (void)next:(id)owner resolve:(FitaShStartResolve)resolve
{
  if (gWaiting == nil) gWaiting = [NSMapTable weakToStrongObjectsMapTable];
  [gWaiting setObject:[resolve copy] forKey:owner];
}

+ (void)launched
{
  if (gLaunched < 0) gLaunched = FitaShNow();
}

+ (void)foreground
{
  double now = FitaShNow();
  if (gForegroundAt < 0) {
    gForegroundAt = now;
    gInBackground = NO;
    BOOL onTime = gLaunched < 0 || now - gLaunched <= kMaxGapMs;
    if (!gPrewarmed && gBorn >= 0 && onTime) {
      gKind = FitaShStartCold;
      gFrom = gBorn;
      gLook = [CADisplayLink displayLinkWithTarget:self selector:@selector(look:)];
      [gLook addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    }
    return;
  }
  if (!gInBackground) return;
  gInBackground = NO;
  if (!gDrawnOnce) return;
  gKind = FitaShStartWarm;
  gFrom = now;
  // the content is already there: what is left is the drawing
  [self waitForDrawing];
}

+ (void)background
{
  gInBackground = YES;
  // the person left before the first drawing
  gKind = FitaShStartNone;
  [gLink invalidate];
  gLink = nil;
}

+ (void)drawn:(id)owner ago:(double)ago
{
  gOwner = owner;
  // with a warm one on its way, the frames say when it ends
  if (gKind == FitaShStartWarm) return;
  gDrawnOnce = YES;
  [self seeContent];
  // without having seen what came first, there is no telling
  if (ago < 0 || !gFlutterFirst) {
    gKind = FitaShStartNone;
    return;
  }
  [self endedAt:FitaShNow() - ago];
}

// The second frame from here: the first one puts the content on the screen. In the background there are no frames.
+ (void)waitForDrawing
{
  [gLink invalidate];
  gFrames = 0;
  gLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(frame:)];
  [gLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
}

+ (void)frame:(CADisplayLink *)link
{
  if (++gFrames < 2) return;
  [link invalidate];
  if (gLink == link) gLink = nil;
  [self endedAt:FitaShNow()];
}

+ (void)endedAt:(double)end
{
  FitaShStartKind kind = gKind;
  gKind = FitaShStartNone;
  id owner = gOwner;
  if (kind == FitaShStartNone || owner == nil) return;
  double ms = end - gFrom;
  if (ms < 0 || ms > (kind == FitaShStartCold ? kMaxColdMs : kMaxWarmMs)) return;
  FitaShStartResolve resolve = [gWaiting objectForKey:owner];
  // without Dart waiting, the start is thrown away
  if (resolve == nil) return;
  [gWaiting removeObjectForKey:owner];
  double at = FitaShWallNow() - (FitaShNow() - gFrom);
  resolve(kind == FitaShStartCold, (int64_t)llround(at), (int64_t)llround(ms));
}

@end
