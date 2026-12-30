// The app's start on iOS (docs/new-language.md, "The app's start"). It begins to listen in +load, before main: by the
// time JavaScript runs, most of the start is over, and iOS has already taken `ActivePrewarm` out of the environment.
//
//   - cold: the process was born for the person to open the app. From its birth to the first drawing of React
//     Native's content, once per process. A process iOS prewarmed, or born for something else (a silent push, a
//     location: more than 2 s between the end of the launch and the foreground), has no cold start;
//   - warm: the app had already been drawn, went to the background and comes back. From willEnterForeground to the
//     first drawing;
//   - coming back from the notification or control center is no start: the app never left the foreground.
//
// It sends nothing and stores nothing: a start that ends before the JavaScript SDK asks for it is thrown away. The
// state is only touched on the main thread, where UIKit posts its notifications, except for the block (under a lock).
#import "FitaStarts.h"

#import <QuartzCore/QuartzCore.h>
#import <React/RCTRootView.h>
#import <UIKit/UIKit.h>
#import <stdlib.h>
#import <sys/sysctl.h>
#import <time.h>

typedef NS_ENUM(NSInteger, FitaStartKind) { FitaStartNone, FitaStartCold, FitaStartWarm };

// Past these, something else was in the way.
static const double kMaxColdMs = 60000;
static const double kMaxWarmMs = 10000;
// Between the end of the launch and the foreground: past this, the process was born for something else.
static const double kMaxGapMs = 2000;

static BOOL gPrewarmed = NO;
static double gBorn = -1;
static double gLaunched = -1;
static BOOL gCameToForeground = NO;
static BOOL gDrawnOnce = NO;
static BOOL gInBackground = NO;
static FitaStartKind gKind = FitaStartNone;
static double gFrom = 0;
static CADisplayLink *gLink = nil;
static int gFrames = 0;
static void (^gWaiting)(NSString *) = nil;

// ms of a clock that never goes back, and that counts while the device sleeps
static double FitaNow(void)
{
  return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1e6;
}

static double FitaWallNow(void)
{
  return [[NSDate date] timeIntervalSince1970] * 1000.0;
}

// how long ago the process was born, in ms, or -1
static double FitaProcessAge(void)
{
  struct kinfo_proc info;
  size_t size = sizeof(info);
  int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
  if (sysctl(mib, 4, &info, &size, NULL, 0) != 0) return -1;
  struct timeval start = info.kp_proc.p_starttime;
  double age = FitaWallNow() - (start.tv_sec * 1000.0 + start.tv_usec / 1000.0);
  return age >= 0 && age <= kMaxColdMs ? age : -1;
}

@implementation FitaStarts

+ (void)load
{
  const char *prewarm = getenv("ActivePrewarm");
  gPrewarmed = prewarm != NULL && strcmp(prewarm, "1") == 0;
  double age = FitaProcessAge();
  if (age >= 0) gBorn = FitaNow() - age;

  NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
  [center addObserver:self selector:@selector(launched) name:UIApplicationDidFinishLaunchingNotification object:nil];
  // an app with scenes and one without them say it in different ways: the first one counts
  [center addObserver:self selector:@selector(foreground) name:UISceneWillEnterForegroundNotification object:nil];
  [center addObserver:self selector:@selector(foreground) name:UIApplicationWillEnterForegroundNotification object:nil];
  [center addObserver:self selector:@selector(foreground) name:UIApplicationDidBecomeActiveNotification object:nil];
  [center addObserver:self selector:@selector(background) name:UIApplicationDidEnterBackgroundNotification object:nil];
  [center addObserver:self selector:@selector(contentAppeared) name:RCTContentDidAppearNotification object:nil];
}

+ (void)next:(void (^)(NSString *))resolve
{
  @synchronized(self) {
    gWaiting = [resolve copy];
  }
}

+ (void)launched
{
  if (gLaunched < 0) gLaunched = FitaNow();
}

+ (void)foreground
{
  double now = FitaNow();
  if (!gCameToForeground) {
    gCameToForeground = YES;
    gInBackground = NO;
    BOOL onTime = gLaunched < 0 || now - gLaunched <= kMaxGapMs;
    if (!gPrewarmed && gBorn >= 0 && onTime) {
      gKind = FitaStartCold;
      gFrom = gBorn;
    }
    return;
  }
  if (!gInBackground) return;
  gInBackground = NO;
  if (!gDrawnOnce) return;
  gKind = FitaStartWarm;
  gFrom = now;
  // the content is already there: what is left is the drawing
  [self waitForDrawing];
}

+ (void)background
{
  gInBackground = YES;
  // the person left before the first drawing
  gKind = FitaStartNone;
}

+ (void)contentAppeared
{
  if (!gDrawnOnce) [self waitForDrawing];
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
  gDrawnOnce = YES;
  FitaStartKind kind = gKind;
  gKind = FitaStartNone;
  if (kind == FitaStartNone) return;
  double ms = FitaNow() - gFrom;
  if (ms < 0 || ms > (kind == FitaStartCold ? kMaxColdMs : kMaxWarmMs)) return;

  void (^resolve)(NSString *) = nil;
  @synchronized(self) {
    resolve = gWaiting;
    gWaiting = nil;
  }
  // without the JavaScript SDK waiting, the start is thrown away
  if (resolve == nil) return;
  resolve([NSString stringWithFormat:@"{\"start\":\"%@\",\"at\":%.0f,\"ms\":%.0f}",
                                     kind == FitaStartCold ? @"cold" : @"warm", FitaWallNow() - ms, ms]);
}

@end
