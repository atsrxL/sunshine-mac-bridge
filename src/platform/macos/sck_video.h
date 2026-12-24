/**
 * @file src/platform/macos/sck_video.h
 * @brief ScreenCaptureKit source for a prepared bridge display.
 */
#pragma once

#import "av_video.h"

/** @brief Reuse AVVideo's format/size setters and sample callback contract. */
@interface SDBScreenVideo: AVVideo
/**
 * @brief Deliver complete samples synchronously on the caller's thread.
 * @param callback Return false to finish. A null sample signals an idle interval after the first frame.
 * @param valid Verify the bridge still owns the requested output.
 * @return YES on caller-requested completion.
 */
- (BOOL)readFrames:(FrameCallbackBlock)callback whileValid:(bool (^)(void))valid;
@end
