/* iOS frontend for Super3DX+: UIApplication + CADisplayLink + EAGLContext (GLES2),
 * AudioUnit (RemoteIO 44.1 kHz stereo PCM), AVPlayer attract movies, CoreMotion tilt,
 * multi-touch forwarding, and optional GCController gamepad support. */
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreMotion/CoreMotion.h>
#import <GameController/GameController.h>
#import <OpenGLES/ES2/gl.h>
#import <OpenGLES/ES2/glext.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>

#include <mach/mach_time.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "app.h"
#include "bgm.h"
#include "bind.h"
#include "sound.h"

static const char *const MOVIES[3] = { "intro.mp4", "playdemo.mp4", "tutorial.mp4" };

static double now_s(void) {
  static mach_timebase_info_data_t tb;
  if (!tb.denom) mach_timebase_info(&tb);
  return (double)mach_absolute_time() * tb.numer / tb.denom * 1e-9;
}

/* ---- AudioUnit (44.1 kHz stereo int16) ---- */

static AudioUnit g_audio_unit = NULL;

static OSStatus audio_render_cb(void *inRefCon, AudioUnitRenderActionFlags *ioActionFlags,
                                const AudioTimeStamp *inTimeStamp, UInt32 inBusNumber,
                                UInt32 inNumberFrames, AudioBufferList *ioData) {
  (void)inRefCon; (void)ioActionFlags; (void)inTimeStamp; (void)inBusNumber;
  short *out = (short *)ioData->mBuffers[0].mData;
  snd_mix(out, (int)inNumberFrames);
  bgm_mix(out, (int)inNumberFrames);
  return noErr;
}

static void audio_start(void) {
  AVAudioSession *sess = [AVAudioSession sharedInstance];
  [sess setCategory:AVAudioSessionCategoryPlayback error:nil];
  [sess setPreferredSampleRate:SND_RATE error:nil];
  [sess setPreferredIOBufferDuration:0.01 error:nil];
  [sess setActive:YES error:nil];

  AudioComponentDescription desc = {
    .componentType = kAudioUnitType_Output,
    .componentSubType = kAudioUnitSubType_RemoteIO,
    .componentManufacturer = kAudioUnitManufacturer_Apple,
  };
  AudioComponent comp = AudioComponentFindNext(NULL, &desc);
  if (!comp || AudioComponentInstanceNew(comp, &g_audio_unit) != noErr) return;

  UInt32 one = 1;
  AudioUnitSetProperty(g_audio_unit, kAudioOutputUnitProperty_EnableIO,
                       kAudioUnitScope_Output, 0, &one, sizeof(one));

  AudioStreamBasicDescription fmt = {
    .mSampleRate = SND_RATE,
    .mFormatID = kAudioFormatLinearPCM,
    .mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
    .mFramesPerPacket = 1,
    .mChannelsPerFrame = 2,
    .mBitsPerChannel = 16,
    .mBytesPerFrame = 4,
    .mBytesPerPacket = 4,
  };
  AudioUnitSetProperty(g_audio_unit, kAudioUnitProperty_StreamFormat,
                       kAudioUnitScope_Input, 0, &fmt, sizeof(fmt));

  AURenderCallbackStruct cb = { .inputProc = audio_render_cb, .inputProcRefCon = NULL };
  AudioUnitSetProperty(g_audio_unit, kAudioUnitProperty_SetRenderCallback,
                       kAudioUnitScope_Input, 0, &cb, sizeof(cb));

  if (AudioUnitInitialize(g_audio_unit) == noErr) {
    AudioOutputUnitStart(g_audio_unit);
  }
}

/* ---- GL View ---- */

@interface WMMTView : UIView
@property (nonatomic, strong) EAGLContext *context;
@property (nonatomic, assign) GLuint fbo;
@property (nonatomic, assign) GLuint colorRB;
@property (nonatomic, assign) GLuint depthStencilRB;
@property (nonatomic, assign) GLint fbWidth;
@property (nonatomic, assign) GLint fbHeight;
@end

@implementation WMMTView

+ (Class)layerClass {
  return [CAEAGLLayer class];
}

- (instancetype)initWithFrame:(CGRect)frame {
  self = [super initWithFrame:frame];
  if (!self) return nil;
  self.multipleTouchEnabled = YES;
  self.contentScaleFactor = [UIScreen mainScreen].nativeScale;

  CAEAGLLayer *layer = (CAEAGLLayer *)self.layer;
  layer.opaque = YES;
  layer.drawableProperties = @{
    kEAGLDrawablePropertyRetainedBacking : @NO,
    kEAGLDrawablePropertyColorFormat : kEAGLColorFormatRGBA8,
  };

  _context = [[EAGLContext alloc] initWithAPI:kEAGLRenderingAPIOpenGLES2];
  if (!_context || ![EAGLContext setCurrentContext:_context]) return nil;

  glGenFramebuffers(1, &_fbo);
  glGenRenderbuffers(1, &_colorRB);
  glGenRenderbuffers(1, &_depthStencilRB);
  [self resizeBuffers];
  return self;
}

- (void)resizeBuffers {
  [EAGLContext setCurrentContext:_context];
  glBindFramebuffer(GL_FRAMEBUFFER, _fbo);
  glBindRenderbuffer(GL_RENDERBUFFER, _colorRB);
  [_context renderbufferStorage:GL_RENDERBUFFER fromDrawable:(CAEAGLLayer *)self.layer];
  glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_WIDTH, &_fbWidth);
  glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_HEIGHT, &_fbHeight);
  glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, _colorRB);

  glBindRenderbuffer(GL_RENDERBUFFER, _depthStencilRB);
  glRenderbufferStorage(GL_RENDERBUFFER, GL_DEPTH24_STENCIL8_OES, _fbWidth, _fbHeight);
  glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_DEPTH_ATTACHMENT, GL_RENDERBUFFER, _depthStencilRB);
  glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_STENCIL_ATTACHMENT, GL_RENDERBUFFER, _depthStencilRB);

  glBindRenderbuffer(GL_RENDERBUFFER, _colorRB);
}

- (void)layoutSubviews {
  [super layoutSubviews];
  if (_context && (_fbWidth == 0 || _fbHeight == 0)) {
    [self resizeBuffers];
  }
}

- (void)dealloc {
  if ([EAGLContext currentContext] == _context) [EAGLContext setCurrentContext:nil];
}

@end

/* ---- ViewController & AppDelegate ---- */

@interface WMMTViewController : UIViewController
@property (nonatomic, strong) WMMTView *glView;
@property (nonatomic, strong) CADisplayLink *displayLink;
@property (nonatomic, strong) CMMotionManager *motion;
@property (nonatomic, strong) AVPlayer *moviePlayer;
@property (nonatomic, strong) AVPlayerLayer *movieLayer;
@property (nonatomic, copy) NSString *dataDir;
@property (nonatomic, copy) NSString *saveDir;
@property (nonatomic, assign) double lastFrameTime;
@property (nonatomic, assign) float touchK;
@property (nonatomic, assign) float touchEdge;
@property (nonatomic, assign) int currentMovie;
@property (nonatomic, assign) const char *currentBgm;
@property (nonatomic, assign) float currentBgmLevel;
@property (nonatomic, assign) BOOL gameStarted;
@property (nonatomic, assign) BOOL suspended;
@end

static EAGLSharegroup *g_sharegroup = nil;

static void *loader_thread(void *arg) {
  (void)arg;
  @autoreleasepool {
    EAGLContext *ctx = [[EAGLContext alloc] initWithAPI:kEAGLRenderingAPIOpenGLES2 sharegroup:g_sharegroup];
    if (ctx && [EAGLContext setCurrentContext:ctx]) {
      app_loader();
    }
  }
  return NULL;
}

@implementation WMMTViewController

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
  return UIInterfaceOrientationMaskLandscape;
}

- (BOOL)prefersStatusBarHidden {
  return YES;
}

- (BOOL)prefersHomeIndicatorAutoHidden {
  return YES;
}

- (void)viewDidLoad {
  [super viewDidLoad];
  _currentMovie = -1;
  _currentBgmLevel = 1.0f;

  _glView = [[WMMTView alloc] initWithFrame:self.view.bounds];
  _glView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
  [self.view addSubview:_glView];

  [self resolveDirectories];
  [self setupGamepad];
}

- (void)viewDidAppear:(BOOL)animated {
  [super viewDidAppear:animated];
  if (!_gameStarted) {
    [_glView resizeBuffers];
    [self startGame];
  }
}

- (void)resolveDirectories {
  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
  _saveDir = [docs stringByAppendingPathComponent:@"save"];
  [fm createDirectoryAtPath:_saveDir withIntermediateDirectories:YES attributes:nil error:nil];

  NSString *bundleData = [[[NSBundle mainBundle] bundlePath] stringByAppendingPathComponent:@"data"];
  NSString *docsData = [docs stringByAppendingPathComponent:@"data"];
  if ([fm fileExistsAtPath:[bundleData stringByAppendingPathComponent:@"c1.wpk"]]) {
    _dataDir = bundleData;
  } else if ([fm fileExistsAtPath:[docsData stringByAppendingPathComponent:@"c1.wpk"]]) {
    _dataDir = docsData;
  } else if ([fm fileExistsAtPath:[docs stringByAppendingPathComponent:@"c1.wpk"]]) {
    _dataDir = docs;
  } else {
    _dataDir = docsData;
  }
}

- (void)showMissingDataAlert {
  NSString *msg = [NSString stringWithFormat:
    @"Converted arcade data (c1.wpk, etc.) was not found.\n\n"
    @"Open the iOS Files app (or Apple Devices / iTunes on Windows) and copy your converted "
    @"'data' folder into 'On My iPhone / Super3DX+'.\n\nExpected path:\n%@", _dataDir];
  UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"Missing Game Data"
                                                              message:msg
                                                       preferredStyle:UIAlertControllerStyleAlert];
  [ac addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
  [self presentViewController:ac animated:YES completion:nil];
}

- (void)startGame {
  int fbW = _glView.fbWidth;
  int fbH = _glView.fbHeight;
  if (fbW <= 0 || fbH <= 0) return;

  app_save_dir([_saveDir UTF8String]);
  _touchK = 768.0f / (float)fbH;
  _touchEdge = ((float)fbW * _touchK - 1024.0f) * 0.5f;
  if (_touchEdge < 1.0f) _touchEdge = 0.0f;
  app_console();
  app_wide(_touchEdge, _touchEdge > 0 ? 1.2f : 1.0f);

  if (app_init([_dataDir UTF8String], fbW, fbH, 1024.0f, 768.0f) != 0) {
    NSLog(@"app_init failed: %s", app_error());
    [self showMissingDataAlert];
    return;
  }

  _gameStarted = YES;
  bgm_init([_dataDir UTF8String]);
  audio_start();

  g_sharegroup = _glView.context.sharegroup;
  pthread_t t;
  if (pthread_create(&t, NULL, loader_thread, NULL) == 0) pthread_detach(t);

  _motion = [[CMMotionManager alloc] init];
  _motion.deviceMotionUpdateInterval = 1.0 / 60.0;

  _lastFrameTime = now_s();
  _displayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(onFrame:)];
  if (@available(iOS 15.0, *)) {
    _displayLink.preferredFrameRateRange = CAFrameRateRangeMake(60, 60, 60);
  } else {
    _displayLink.preferredFramesPerSecond = 60;
  }
  [_displayLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
}

- (void)syncMovieAndBgm {
  int want = app_movie();
  if (want != _currentMovie) {
    _currentMovie = want;
    [self stopMoviePlayer];
    if (want >= 0 && want < 3) {
      NSString *path = [_dataDir stringByAppendingPathComponent:[NSString stringWithUTF8String:MOVIES[want]]];
      if ([[NSFileManager defaultManager] fileExistsAtPath:path]) {
        NSURL *url = [NSURL fileURLWithPath:path];
        _moviePlayer = [AVPlayer playerWithURL:url];
        _movieLayer = [AVPlayerLayer playerLayerWithPlayer:_moviePlayer];
        _movieLayer.frame = self.view.bounds;
        _movieLayer.videoGravity = AVLayerVideoGravityResizeAspect;
        [self.view.layer addSublayer:_movieLayer];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(movieDidFinish:)
                                                     name:AVPlayerItemDidPlayToEndTimeNotification
                                                   object:_moviePlayer.currentItem];
        [_moviePlayer play];
      } else {
        app_movie_done();
      }
    }
  }

  const char *track = app_bgm();
  if (track != _currentBgm) {
    _currentBgm = track;
    bgm_play(track);
  }
  bgm_next(app_bgm_next());
  float lvl = app_bgm_level();
  if (lvl != _currentBgmLevel) {
    _currentBgmLevel = lvl;
    bgm_level(lvl);
  }
}

- (void)stopMoviePlayer {
  if (_moviePlayer) {
    [[NSNotificationCenter defaultCenter] removeObserver:self
                                                    name:AVPlayerItemDidPlayToEndTimeNotification
                                                  object:_moviePlayer.currentItem];
    [_moviePlayer pause];
    _moviePlayer = nil;
  }
  if (_movieLayer) {
    [_movieLayer removeFromSuperlayer];
    _movieLayer = nil;
  }
}

- (void)movieDidFinish:(NSNotification *)note {
  (void)note;
  [self stopMoviePlayer];
  app_movie_done();
}

- (void)onFrame:(CADisplayLink *)link {
  (void)link;
  if (!_gameStarted || _suspended) return;

  double t = now_s();
  float dt = (float)(t - _lastFrameTime);
  _lastFrameTime = t;
  if (dt <= 0.0f || dt > 0.1f) dt = 1.0f / 60.0f;

  if (app_wants_tilt()) {
    if (!_motion.deviceMotionActive && _motion.deviceMotionAvailable) {
      [_motion startDeviceMotionUpdates];
    }
    CMDeviceMotion *dm = _motion.deviceMotion;
    if (dm) {
      float roll = (float)atan2(dm.gravity.y, -dm.gravity.x);
      app_tilt(roll);
    }
  } else if (_motion.deviceMotionActive) {
    [_motion stopDeviceMotionUpdates];
  }

  [self pollGamepad];

  [EAGLContext setCurrentContext:_glView.context];
  glBindFramebuffer(GL_FRAMEBUFFER, _glView.fbo);

  app_frame(dt);
  [self syncMovieAndBgm];

  double t0 = now_s();
  glBindRenderbuffer(GL_RENDERBUFFER, _glView.colorRB);
  [_glView.context presentRenderbuffer:GL_RENDERBUFFER];
  double presentMs = (now_s() - t0) * 1000.0;
  app_frame_done(presentMs);
}

/* ---- Touch Forwarding ---- */

- (void)forwardTouches:(NSSet<UITouch *> *)touches phase:(int)phase {
  if (!_gameStarted) return;
  if (_currentMovie >= 0 && phase == 0) {
    app_press_start();
    return;
  }
  CGFloat scale = _glView.contentScaleFactor;
  for (UITouch *touch in touches) {
    CGPoint pt = [touch locationInView:_glView];
    float lx = (float)(pt.x * scale) * _touchK - _touchEdge;
    float ly = (float)(pt.y * scale) * _touchK;
    app_touch((__bridge void *)touch, phase, lx, ly);
  }
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
  (void)event;
  [self forwardTouches:touches phase:0];
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
  (void)event;
  [self forwardTouches:touches phase:1];
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
  (void)event;
  [self forwardTouches:touches phase:2];
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
  (void)event;
  [self forwardTouches:touches phase:3];
}

/* ---- Optional GCController Gamepad ---- */

static int g_pad_held[BP_COUNT];

static void pad_btn(int code, BOOL down) {
  int d = down ? 1 : 0;
  if (g_pad_held[code] == d) return;
  g_pad_held[code] = d;
  app_input(BIND_PAD, code, d, 0);
}

- (void)setupGamepad {
  [GCController startWirelessControllerDiscoveryWithCompletionHandler:nil];
}

- (void)pollGamepad {
  GCController *gc = [GCController controllers].firstObject;
  GCExtendedGamepad *pad = gc.extendedGamepad;
  if (!pad) return;

  pad_btn(BP_A, pad.buttonA.isPressed);
  pad_btn(BP_B, pad.buttonB.isPressed);
  pad_btn(BP_X, pad.buttonX.isPressed);
  pad_btn(BP_Y, pad.buttonY.isPressed);
  pad_btn(BP_LB, pad.leftShoulder.isPressed);
  pad_btn(BP_RB, pad.rightShoulder.isPressed);
  pad_btn(BP_DUP, pad.dpad.up.isPressed);
  pad_btn(BP_DDOWN, pad.dpad.down.isPressed);
  pad_btn(BP_DLEFT, pad.dpad.left.isPressed);
  pad_btn(BP_DRIGHT, pad.dpad.right.isPressed);
  pad_btn(BP_START, pad.buttonMenu.isPressed);
  if (@available(iOS 13.0, *)) {
    if (pad.buttonOptions) pad_btn(BP_BACK, pad.buttonOptions.isPressed);
  }

  float lx = pad.leftThumbstick.xAxis.value;
  float ly = -pad.leftThumbstick.yAxis.value;
  float lt = pad.leftTrigger.value;
  float rt = pad.rightTrigger.value;
  app_axis(AXIS_LEFTX, lx);
  app_axis(AXIS_LEFTY, ly);
  app_axis(AXIS_TRIGL, lt);
  app_axis(AXIS_TRIGR, rt);
  pad_btn(BP_STICK_LEFT, lx < -0.43f);
  pad_btn(BP_STICK_RIGHT, lx > 0.43f);
  pad_btn(BP_STICK_UP, ly < -0.43f);
  pad_btn(BP_STICK_DOWN, ly > 0.43f);
  pad_btn(BP_LT, lt > 0.5f);
  pad_btn(BP_RT, rt > 0.5f);
}

@end

@interface WMMTAppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@property (nonatomic, strong) WMMTViewController *vc;
@end

@implementation WMMTAppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
  (void)application; (void)launchOptions;
  _window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
  _vc = [[WMMTViewController alloc] init];
  _window.rootViewController = _vc;
  [_window makeKeyAndVisible];
  return YES;
}

- (void)applicationWillResignActive:(UIApplication *)application {
  (void)application;
  _vc.suspended = YES;
  if (_vc.gameStarted) app_suspend(1);
}

- (void)applicationDidBecomeActive:(UIApplication *)application {
  (void)application;
  _vc.suspended = NO;
  if (_vc.gameStarted) app_suspend(0);
}

- (void)applicationDidReceiveMemoryWarning:(UIApplication *)application {
  (void)application;
  if (_vc.gameStarted) app_memory_warning();
}

- (void)applicationWillTerminate:(UIApplication *)application {
  (void)application;
  if (_vc.gameStarted) app_vs_leave();
}

@end

int main(int argc, char *argv[]) {
  @autoreleasepool {
    return UIApplicationMain(argc, argv, nil, NSStringFromClass([WMMTAppDelegate class]));
  }
}
