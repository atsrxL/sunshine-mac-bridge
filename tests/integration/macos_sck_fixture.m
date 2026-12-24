/**
 * @file tests/integration/macos_sck_fixture.m
 * @brief ScreenCaptureKit transport doubles without window enumeration or live display input.
 */
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import "sck_video.h"
#import <assert.h>

static int scenario;
static BOOL opened, stopped;
static id<SCStreamOutput> output;
static id<SCStreamDelegate> delegate;

@interface FixtureDisplay: NSObject
@property uint32_t displayID;
@end
@implementation FixtureDisplay
@end

@interface FixtureContent: NSObject
@property NSArray *displays;
@end
@implementation FixtureContent

+ (void)getShareableContentExcludingDesktopWindows:(BOOL)desktop onScreenWindowsOnly:(BOOL)windows
                                 completionHandler:(void (^)(id, NSError *))done {
  assert(!desktop && !windows);
  FixtureContent *content = [FixtureContent new];
  FixtureDisplay *first = [FixtureDisplay new], *target = [FixtureDisplay new];
  first.displayID = 7;
  target.displayID = 591;
  content.displays = scenario == 1 ? @[first] : @[first, target];
  done(content, nil);
}

@end

@interface FixtureFilter: NSObject
@end
@implementation FixtureFilter

- (instancetype)initWithDisplay:(FixtureDisplay *)display excludingWindows:(NSArray *)windows {
  assert(display.displayID == 591 && !windows.count);
  return [super init];
}

@end

@interface FixtureStream: NSObject
@end
@implementation FixtureStream

- (instancetype)initWithFilter:(id)filter configuration:(SCStreamConfiguration *)cfg delegate:(id)d {
  assert(filter && cfg.pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
  assert(cfg.width == 16 && cfg.height == 8 && cfg.showsCursor && !cfg.capturesAudio && !cfg.captureMicrophone);
  assert(CFEqual(cfg.colorMatrix, kCGDisplayStreamYCbCrMatrix_ITU_R_709_2) && CFEqual(cfg.colorSpaceName, kCGColorSpaceSRGB));
  assert(!CMTimeCompare(cfg.minimumFrameInterval, kCMTimeZero) && cfg.captureDynamicRange == SCCaptureDynamicRangeSDR);
  opened = YES;
  delegate = d;
  return [super init];
}

- (BOOL)addStreamOutput:(id)o type:(NSInteger)t sampleHandlerQueue:(dispatch_queue_t)queue error:(NSError **)err {
  assert(t == SCStreamOutputTypeScreen && queue && !output);
  output = o;
  return YES;
}

- (BOOL)removeStreamOutput:(id)o type:(NSInteger)t error:(NSError **)err {
  assert(t == SCStreamOutputTypeScreen && output == o);
  output = nil;
  return YES;
}

- (void)startCaptureWithCompletionHandler:(void (^)(NSError *))done {
  done(nil);
  if (scenario == 4) {
    [delegate stream:(SCStream *) self didStopWithError:[NSError errorWithDomain:@"fixture" code:1 userInfo:nil]];
    return;
  }
  if (scenario == 5) {
    return;
  }
  CVPixelBufferRef pb;
  CMVideoFormatDescriptionRef fmt;
  CMSampleBufferRef sb;
  CMSampleTimingInfo timing = {CMTimeMake(1, 60), kCMTimeZero, kCMTimeInvalid};
  assert(!CVPixelBufferCreate(NULL, scenario == 2 ? 32 : 16, 8, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, NULL, &pb));
  assert(!CMVideoFormatDescriptionCreateForImageBuffer(NULL, pb, &fmt));
  assert(!CMSampleBufferCreateReadyWithImageBuffer(NULL, pb, fmt, &timing, &sb));
  NSArray *atts = (__bridge NSArray *) CMSampleBufferGetSampleAttachmentsArray(sb, true);
  atts[0][SCStreamFrameInfoStatus] = @(SCFrameStatusComplete);
  [output stream:(SCStream *) self didOutputSampleBuffer:sb ofType:SCStreamOutputTypeScreen];
  CFRelease(sb);
  CFRelease(fmt);
  CFRelease(pb);
}

- (void)stopCaptureWithCompletionHandler:(void (^)(NSError *))done {
  stopped = YES;
  delegate = nil;
  if (done) {
    done(nil);
  }
}

@end

int main(void) {
  @autoreleasepool {
    SDBScreenVideo *v = [SDBScreenVideo new];
    v.displayID = 591;
    v.frameWidth = 16;
    v.frameHeight = 8;
    v.minFrameDuration = kCMTimeZero;
    v.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    for (scenario = 0; scenario <= 5; ++scenario) {
      opened = stopped = NO;
      __block int frames = 0, idle = 0;
      BOOL ok = [v
        readFrames:^bool(CMSampleBufferRef sample) {
          if (sample) {
            ++frames;
            return true;
          }
          ++idle;
          return false;
        }
        whileValid:^bool { return scenario != 3 || !frames; }];
      assert(ok == (scenario == 0));
      assert(opened == (scenario != 1) && opened == stopped);
      assert(frames == (scenario == 0 || scenario == 3));
      assert(idle == (scenario == 0));
    }
  }
  puts("PASS: exact ID, NV12 SDR dimensions, idle exit, removed target, wrong size, delegate stop, no first frame.");
}
