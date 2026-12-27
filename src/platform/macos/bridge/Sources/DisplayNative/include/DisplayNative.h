/**
 * @file src/platform/macos/bridge/Sources/DisplayNative/include/DisplayNative.h
 * @brief Native display and private socket interfaces for the Swift host.
 */
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
/// @brief Own a virtual output until the last strong reference is released.
@interface SDBOutput: NSObject
/// @brief Identifier assigned by WindowServer.
@property (readonly) CGDirectDisplayID displayID;
/// @brief Check whether the required runtime selectors exist.
/// @return YES when a virtual output can be created.
+ (BOOL)available;
/// @brief Create an sRGB-capable virtual output.
/// @param width Physical width in pixels.
/// @param height Physical height in pixels.
/// @param hz Refresh rate in Hz.
/// @param hiDPI YES for 2x HiDPI scaling, NO for 1x native scaling.
/// @return The owned output, or nil when configuration failed.
- (nullable instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height hz:(double)hz hiDPI:(BOOL)hiDPI;
/// @brief Create an sRGB-capable 2x HiDPI virtual output.
/// @param width Physical width in pixels.
/// @param height Physical height in pixels.
/// @param hz Refresh rate in Hz.
/// @return The owned output, or nil when configuration failed.
- (nullable instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height hz:(double)hz;
/**
 * @brief Allocate the alternate bridge identity while the previous source is still online.
 * @param width Requested physical width.
 * @param height Requested physical height.
 * @param hz Requested refresh rate.
 * @param hiDPI Whether to offer a 2x logical mode.
 * @param previous Previously owned output, or nil for the first display.
 * @return A new output or nil if unavailable.
 */
- (nullable instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height hz:(double)hz hiDPI:(BOOL)hiDPI replacing:(nullable SDBOutput *)previous;
/// @brief Drop the old CoreGraphics object even if a Swift rollback closure retains the wrapper.
- (void)invalidate;
/// @brief Reconfigure the existing virtual output's mode list and scaling in place.
/// @param width Physical width in pixels.
/// @param height Physical height in pixels.
/// @param hz Refresh rate in Hz.
/// @param hiDPI YES for 2x HiDPI scaling, NO for 1x native scaling.
/// @return YES when WindowServer accepted the updated virtual display settings.
- (BOOL)applyWidth:(uint32_t)width height:(uint32_t)height hz:(double)hz hiDPI:(BOOL)hiDPI;
/// @brief Select the system sRGB profile for this output.
/// @return YES on successful assignment.
- (BOOL)useSRGB;
@end
/// @brief Read a display’s ColorSync profile location.
/// @param display Current display ID.
/// @return Profile path or an empty string.
NSString *SDBProfile(CGDirectDisplayID display);
/// @brief Read the stable identity used by recovery.
/// @param display Current display ID.
/// @return Display UUID or an empty string.
NSString *SDBUUID(CGDirectDisplayID display);

/// @brief Find the Connect menu process owning an active local desktop proxy.
/// @param proxies Zero-initialized storage for all current desktop proxy PIDs.
/// @param capacity Maximum number of PIDs in the supplied buffer.
/// @return Agent PID, zero when idle, or -1 if enumeration failed.
pid_t SDBJumpSessionAgent(pid_t *proxies, size_t capacity);

/// @brief Listen on a private UNIX socket.
/// @param path Socket path.
/// @return Listening descriptor, or -1 on failure.
int SDBListen(const char *path);
/// @brief Connect to a same-user bridge.
/// @param path Socket path.
/// @return Connected descriptor, or -1 on failure.
int SDBConnect(const char *path);
/// @brief Validate the peer and configure bounded I/O.
/// @param fd Connected descriptor.
/// @return Peer process ID, or -1 on failure.
pid_t SDBPeer(int fd);
/// @brief Read one newline-terminated message.
/// @param fd Connected descriptor.
/// @param bytes Destination buffer.
/// @param limit Buffer size in bytes.
/// @param timeoutMS Read deadline in milliseconds.
/// @return Payload length without the delimiter, or -1 on failure.
ssize_t SDBReadLine(int fd, void *bytes, size_t limit, int timeoutMS);
/// @brief Write a complete message within the deadline.
/// @param fd Connected descriptor.
/// @param bytes Source buffer.
/// @param count Length in bytes.
/// @param timeoutMS Write deadline in milliseconds.
/// @return True when all bytes were sent.
bool SDBWrite(int fd, const void *bytes, size_t count, int timeoutMS);
NS_ASSUME_NONNULL_END
