/**
 * @file tests/integration/macos_virtual_output_fixture.m
 * @brief Validate virtual display replacement and release without registering a display with WindowServer.
 */
#import "DisplayNative.h"

#import <assert.h>
#import <ColorSync/ColorSync.h>

/// @brief Substitute the descriptor, settings, mode and output selectors used by the dynamic API.
@interface FixtureVirtual: NSObject
@property (copy) NSString *name;
@property (strong) dispatch_queue_t queue;
@property uint32_t vendorID, productID, serialNum, maxPixelsWide, maxPixelsHigh, displayID, hiDPI;
@property CGSize sizeInMillimeters;
@property CGPoint redPrimary, greenPrimary, bluePrimary, whitePoint;
@property (copy) NSArray *modes;
@end

@implementation FixtureVirtual

- (instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height refreshRate:(double)hz {
  assert(width && height && hz > 0);
  return [super init];
}

- (instancetype)initWithDescriptor:(FixtureVirtual *)descriptor {
  self = [super init];
  _displayID = descriptor.serialNum;
  return self;
}

- (BOOL)applySettings:(FixtureVirtual *)settings {
  return settings.modes.count == (settings.hiDPI ? 2 : 1);
}

@end

// Substitute only the private class lookup. The ownership wrapper runs unchanged.
#define NSClassFromString(name) [FixtureVirtual class]
#import "VirtualOutput.m"
#undef NSClassFromString

/// @brief Check that concurrent outputs have different identities and invalidation is idempotent.
int main(void) {
  @autoreleasepool {
    SDBOutput *first = [[SDBOutput alloc] initWithWidth:1920 height:1080 hz:60];
    assert(first.displayID == 0x53444201);
    SDBOutput *next = [[SDBOutput alloc] initWithWidth:1080 height:1920 hz:60 hiDPI:NO replacing:first];
    assert(next.displayID == 0x53444202 && first.displayID != next.displayID);
    [first invalidate];
    [first invalidate];
    assert(!first.displayID && ![first applyWidth:1920 height:1080 hz:60 hiDPI:YES]);
    assert([next applyWidth:1920 height:1080 hz:120 hiDPI:YES]);
    SDBOutput *third = [[SDBOutput alloc] initWithWidth:2560 height:1440 hz:60 hiDPI:YES replacing:next];
    assert(third.displayID == 0x53444201);
    assert(![third applyWidth:0 height:1440 hz:60 hiDPI:YES]);
    puts("PASS: independent replacement identities and explicit virtual display release.");
  }
  return 0;
}
