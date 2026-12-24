/**
 * @file src/platform/macos/bridge/Sources/DisplayNative/include/DisplayNative.h
 * @brief Native display and private socket interfaces for the Swift host.
 */
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN
// A strong reference owns the virtual output. No private class is linked.
@interface SDBOutput: NSObject
@property (readonly) CGDirectDisplayID displayID;
+ (BOOL)available;
- (nullable instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height hz:(double)hz;
- (BOOL)useSRGB;
@end
NSString *SDBProfile(CGDirectDisplayID display);
NSString *SDBUUID(CGDirectDisplayID display);

int SDBListen(const char *path);
int SDBConnect(const char *path);
pid_t SDBPeer(int fd);
ssize_t SDBReadLine(int fd, void *bytes, size_t limit, int timeoutMS);
bool SDBWrite(int fd, const void *bytes, size_t count, int timeoutMS);
NS_ASSUME_NONNULL_END
