/**
 * @file src/platform/macos/sck_video.m
 * @brief Screen-only capture of one explicitly selected macOS display.
 */
#import "sck_video.h"

#import <ScreenCaptureKit/ScreenCaptureKit.h>

/** @brief One mailbox per capture. Framework callbacks never access the Sunshine capture stack. */
@interface SDBFrameInbox: NSObject <SCStreamOutput, SCStreamDelegate>
@property (nonatomic, strong) id latest;  ///< At most one pending CMSampleBuffer.
@property (nonatomic, strong) dispatch_semaphore_t changed;  ///< Frame or terminal event.
@property (nonatomic) BOOL closed;  ///< Set before removing the stream output.
@end

@implementation SDBFrameInbox

- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sample ofType:(SCStreamOutputType)type {
  if (type != SCStreamOutputTypeScreen || !CMSampleBufferIsValid(sample)) {
    return;
  }
  NSArray *metadata = (__bridge NSArray *) CMSampleBufferGetSampleAttachmentsArray(sample, false);
  NSNumber *status = metadata.firstObject[SCStreamFrameInfoStatus];
  if (!status || status.integerValue != SCFrameStatusComplete || !CMSampleBufferGetImageBuffer(sample)) {
    return;
  }
  @synchronized(self) {
    if (!self.closed) {
      BOOL notify = self.latest == nil;
      self.latest = (__bridge id) sample;
      if (notify) {
        dispatch_semaphore_signal(self.changed);
      }
    }
  }
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
  @synchronized(self) {
    if (!self.closed) {
      NSLog(@"Display bridge SCStream stopped (%@ %ld)", error.domain, (long) error.code);
    }
    self.closed = YES;
    dispatch_semaphore_signal(self.changed);
  }
}

@end

@implementation SDBScreenVideo

- (id)initWithDisplay:(CGDirectDisplayID)displayID frameRate:(int)frameRate {
  // AVVideo's capture initializer opens an AVCaptureScreenInput. Only reuse
  // its scalar configuration and callbacks, never its capture session.
  self = [super init];
  if (!self) {
    return nil;
  }
  CGDisplayModeRef mode = CGDisplayCopyDisplayMode(displayID);
  if (!mode) {
    return nil;
  }
  self.displayID = displayID;
  self.frameWidth = (int) CGDisplayModeGetPixelWidth(mode);
  self.frameHeight = (int) CGDisplayModeGetPixelHeight(mode);
  CGDisplayModeRelease(mode);
  self.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
  // The validated display already scans at 60 Hz. A second 1/60 filter
  // drops updates arriving just inside its boundary. Follow display events.
  self.minFrameDuration = kCMTimeZero;
  return self;
}

- (BOOL)readFrames:(FrameCallbackBlock)callback whileValid:(bool (^)(void))valid {
  @autoreleasepool {
    CGDirectDisplayID target = self.displayID;
    if (!valid() || self.pixelFormat != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) {
      return NO;
    }
    // Enumeration can complete after timeout. Only heap-owned state escapes.
    __block SCDisplay *selected = nil;
    dispatch_semaphore_t found = dispatch_semaphore_create(0);
    [SCShareableContent getShareableContentExcludingDesktopWindows:NO
                                               onScreenWindowsOnly:NO
                                                 completionHandler:^(SCShareableContent *content, NSError *error) {
                                                   if (error) {
                                                     NSLog(@"Display bridge SCDisplay enumeration failed (%@ %ld)", error.domain, (long) error.code);
                                                   }
                                                   for (SCDisplay *display in content.displays) {
                                                     if (display.displayID == target) {
                                                       selected = display;
                                                       break;
                                                     }
                                                   }
                                                   dispatch_semaphore_signal(found);
                                                 }];
    if (dispatch_semaphore_wait(found, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) || !selected || !valid()) {
      NSLog(@"Display bridge SCDisplay unavailable (%u)", target);
      return NO;
    }

    SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:selected excludingWindows:@[]];
    SCStreamConfiguration *cfg = [SCStreamConfiguration new];
    cfg.width = self.frameWidth;
    cfg.height = self.frameHeight;
    cfg.minimumFrameInterval = self.minFrameDuration;
    cfg.pixelFormat = self.pixelFormat;
    cfg.colorMatrix = kCGDisplayStreamYCbCrMatrix_ITU_R_709_2;
    cfg.colorSpaceName = kCGColorSpaceSRGB;
    cfg.showsCursor = YES;
    cfg.queueDepth = 5;
    if (@available(macOS 13.0, *)) {
      cfg.capturesAudio = NO;
    }
    if (@available(macOS 14.0, *)) {
      cfg.captureResolution = SCCaptureResolutionBest;
    }
    if (@available(macOS 15.0, *)) {
      cfg.captureDynamicRange = SCCaptureDynamicRangeSDR;
      cfg.captureMicrophone = NO;
    }

    SDBFrameInbox *inbox = [SDBFrameInbox new];
    inbox.changed = dispatch_semaphore_create(0);
    SCStream *stream = [[SCStream alloc] initWithFilter:filter configuration:cfg delegate:inbox];
    dispatch_queue_t queue = dispatch_queue_create("sunshine.display-bridge.frames", DISPATCH_QUEUE_SERIAL);
    NSError *error = nil;
    if (![stream addStreamOutput:inbox type:SCStreamOutputTypeScreen sampleHandlerQueue:queue error:&error]) {
      NSLog(@"Display bridge SCStream add output failed (%@ %ld)", error.domain, (long) error.code);
      return NO;
    }
    [stream startCaptureWithCompletionHandler:^(NSError *startError) {
      if (startError) {
        [inbox stream:stream didStopWithError:startError];
      } else {
        BOOL late;
        @synchronized(inbox) {
          late = inbox.closed;
        }
        if (late) {
          [stream stopCaptureWithCompletionHandler:nil];
        }
      }
    }];

    const dispatch_time_t firstDeadline = dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC);
    BOOL received = NO;
    BOOL finished = NO;
    while (!finished && valid()) {
      @autoreleasepool {
        dispatch_time_t until = received ? dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC) : firstDeadline;
        long timeout = dispatch_semaphore_wait(inbox.changed, until);
        __attribute__((objc_precise_lifetime)) id sample;
        @synchronized(inbox) {
          if (inbox.closed) {
            break;
          }
          sample = inbox.latest;
          inbox.latest = nil;
        }
        if (!sample && !timeout) {
          continue;  // A wakeup coalesced with a sample already consumed.
        }
        if (!sample && !received) {
          NSLog(@"Display bridge SCStream first frame timeout (%u)", target);
          break;
        }
        if (!valid()) {
          break;
        }
        CMSampleBufferRef buffer = (__bridge CMSampleBufferRef) sample;
        if (buffer) {
          CVPixelBufferRef pixels = CMSampleBufferGetImageBuffer(buffer);
          if (CVPixelBufferGetWidth(pixels) != cfg.width || CVPixelBufferGetHeight(pixels) != cfg.height || CVPixelBufferGetPixelFormatType(pixels) != cfg.pixelFormat) {
            NSLog(@"Display bridge SCStream unexpected sample format (%u)", target);
            break;
          }
          received = YES;
        }
        // Keep the strong sample reference alive throughout the callback.
        finished = !callback((__bridge CMSampleBufferRef) sample);
      }
    }
    @synchronized(inbox) {
      inbox.closed = YES;
      inbox.latest = nil;
    }
    [stream removeStreamOutput:inbox type:SCStreamOutputTypeScreen error:nil];
    [stream stopCaptureWithCompletionHandler:nil];
    return finished;
  }
}

@end
