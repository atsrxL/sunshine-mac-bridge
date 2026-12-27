/**
 * @file src/platform/macos/bridge/Sources/DisplayNative/VirtualOutput.m
 * @brief Runtime-checked virtual display ownership and sRGB assignment.
 */
#import "DisplayNative.h"

#import <ColorSync/ColorSync.h>

// Selector declarations only. Older systems may omit the entire API.
@protocol Descriptor <NSObject>
@property (copy) NSString *name;
@property (strong) dispatch_queue_t queue;
@property uint32_t vendorID, productID, serialNum, maxPixelsWide, maxPixelsHigh;
@property CGSize sizeInMillimeters;
@property CGPoint redPrimary, greenPrimary, bluePrimary, whitePoint;
@end
@protocol Settings <NSObject>
@property uint32_t hiDPI;
@property (copy) NSArray *modes;
@end
@protocol Mode <NSObject>
- (instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height refreshRate:(double)hz;
@end
@protocol Output <NSObject>
- (instancetype)initWithDescriptor:(id<Descriptor>)descriptor;
- (BOOL)applySettings:(id<Settings>)settings;
@property (readonly) uint32_t displayID;
@end

static const uint32_t vendor = 0x5344, product = 0x4247, serialNumber = 0x53444201;
static const uint32_t maxDynamicWidth = 7680, maxDynamicHeight = 4320;
static NSString *const profile = @"/System/Library/ColorSync/Profiles/sRGB Profile.icc";

/// @brief Construct `CGVirtualDisplaySettings` for the requested pixel dimensions, refresh rate, and scaling.
/// @param width Physical width in pixels.
/// @param height Physical height in pixels.
/// @param hz Refresh rate in Hz.
/// @param hiDPI YES for 2x HiDPI scaling, NO for 1x native scaling.
/// @return Configured settings object, or nil on allocation failure.
static id<Settings> buildSettings(uint32_t width, uint32_t height, double hz, BOOL hiDPI) {
  Class mode = NSClassFromString(@"CGVirtualDisplayMode");
  id native = [(id<Mode>) [mode alloc] initWithWidth:width height:height refreshRate:hz];
  if (!native) {
    return nil;
  }
  id<Settings> settings = [NSClassFromString(@"CGVirtualDisplaySettings") new];
  if (hiDPI) {
    id logical = [(id<Mode>) [mode alloc] initWithWidth:width / 2 height:height / 2 refreshRate:hz];
    if (!logical) {
      return nil;
    }
    settings.hiDPI = 1;
    settings.modes = @[logical, native];
  } else {
    settings.hiDPI = 0;
    settings.modes = @[native];
  }
  return settings;
}

/// @brief Instantiate a `CGVirtualDisplay` with explicit maximum pixel bounds and apply initial settings.
/// @param width Initial physical width in pixels.
/// @param height Initial physical height in pixels.
/// @param maxW Maximum supported width in pixels for future in-place reconfiguration.
/// @param maxH Maximum supported height in pixels for future in-place reconfiguration.
/// @param hz Initial refresh rate in Hz.
/// @param hiDPI YES for 2x HiDPI scaling, NO for 1x native scaling.
/// @param serial One of the two bridge identities used during a handoff.
/// @param settings Pre-built `CGVirtualDisplaySettings` to apply immediately.
/// @return Owned `CGVirtualDisplay`, or nil if WindowServer rejected the configuration.
static id<Output> createVirtualOutput(uint32_t width, uint32_t height, uint32_t maxW, uint32_t maxH, double hz, BOOL hiDPI, uint32_t serial, id<Settings> settings) {
  id<Descriptor> d = [NSClassFromString(@"CGVirtualDisplayDescriptor") new];
  double ppi = hiDPI ? 220.0 : 110.0;
  d.name = hiDPI ? @"Sunshine Bridge HiDPI" : @"Sunshine Bridge";
  d.queue = dispatch_get_main_queue();
  d.vendorID = vendor;
  d.productID = product;
  d.serialNum = serial;
  d.maxPixelsWide = maxW;
  d.maxPixelsHigh = maxH;
  d.sizeInMillimeters = CGSizeMake(width * 25.4 / ppi, height * 25.4 / ppi);
  d.redPrimary = CGPointMake(0.64, 0.33);
  d.greenPrimary = CGPointMake(0.30, 0.60);
  d.bluePrimary = CGPointMake(0.15, 0.06);
  d.whitePoint = CGPointMake(0.3127, 0.3290);

  id<Output> output = [(id<Output>) [NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:d];
  if (!output || ![output applySettings:settings] || !output.displayID) {
    return nil;
  }
  return output;
}

@implementation SDBOutput {
  id<Output> _owned;
  uint32_t _serial;  ///< Exact descriptor serial for this display.
}

+ (BOOL)available {
  NSDictionary *required = @{
    @"CGVirtualDisplayDescriptor": @[@"setName:", @"setQueue:", @"setVendorID:", @"setProductID:", @"setSerialNum:", @"setMaxPixelsWide:", @"setMaxPixelsHigh:", @"setSizeInMillimeters:", @"setRedPrimary:", @"setGreenPrimary:", @"setBluePrimary:", @"setWhitePoint:"],
    @"CGVirtualDisplay": @[@"initWithDescriptor:", @"displayID", @"applySettings:"],
    @"CGVirtualDisplaySettings": @[@"setHiDPI:", @"setModes:"],
    @"CGVirtualDisplayMode": @[@"initWithWidth:height:refreshRate:"]
  };
  for (NSString *key in required) {
    Class cls = NSClassFromString(key);
    for (NSString *name in required[key]) {
      if (![cls instancesRespondToSelector:NSSelectorFromString(name)]) {
        return NO;
      }
    }
  }
  return YES;
}

- (instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height hz:(double)hz {
  return [self initWithWidth:width height:height hz:hz hiDPI:YES];
}

- (instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height hz:(double)hz hiDPI:(BOOL)hiDPI {
  return [self initWithWidth:width height:height hz:hz hiDPI:hiDPI replacing:nil];
}

- (instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height hz:(double)hz hiDPI:(BOOL)hiDPI replacing:(SDBOutput *)previous {
  self = [super init];
  if (!self || ![SDBOutput available] || width == 0 || height == 0 || hz <= 0 || (hiDPI && (width < 2 || height < 2))) {
    return nil;
  }
  @try {
    id<Settings> settings = buildSettings(width, height, hz, hiDPI);
    if (!settings) {
      return nil;
    }
    // Prefer wide descriptor bounds so in-place applySettings: can handle
    // arbitrary resolutions and portrait/landscape orientation changes.
    _serial = previous && previous->_serial == serialNumber ? serialNumber + 1 : serialNumber;
    uint32_t squareBound = width > height ? width : height;
    const uint32_t candidates[3][2] = {
      {width > maxDynamicWidth ? width : maxDynamicWidth, height > maxDynamicHeight ? height : maxDynamicHeight},
      {squareBound, squareBound},
      {width, height},
    };
    for (int i = 0; i < 3; ++i) {
      if (i > 0 && candidates[i][0] == candidates[i - 1][0] && candidates[i][1] == candidates[i - 1][1]) {
        continue;
      }
      _owned = createVirtualOutput(width, height, candidates[i][0], candidates[i][1], hz, hiDPI, _serial, settings);
      if (_owned) {
        break;
      }
    }
    if (!_owned) {
      return nil;
    }
  } @catch (NSException *exception) {
    return nil;
  }
  return self;
}

- (BOOL)applyWidth:(uint32_t)width height:(uint32_t)height hz:(double)hz hiDPI:(BOOL)hiDPI {
  if (!_owned || width == 0 || height == 0 || hz <= 0 || (hiDPI && (width < 2 || height < 2))) {
    return NO;
  }
  @try {
    id<Settings> settings = buildSettings(width, height, hz, hiDPI);
    if (!settings) {
      return NO;
    }
    return [_owned applySettings:settings];
  } @catch (NSException *exception) {
    return NO;
  }
}

- (void)invalidate {
  _owned = nil;
}

- (uint32_t)displayID {
  return _owned.displayID;
}

- (BOOL)useSRGB {
  uint32_t did = self.displayID;
  if (!did || !CGDisplayIsOnline(did) || CGDisplayVendorNumber(did) != vendor || CGDisplayModelNumber(did) != product || CGDisplaySerialNumber(did) != _serial) {
    return NO;
  }
  if ([SDBProfile(did) isEqualToString:profile]) {
    return YES;
  }
  CFUUIDRef uuid = CGDisplayCreateUUIDFromDisplayID(did);
  if (!uuid) {
    return NO;
  }
  NSDictionary *mapping = @{(__bridge NSString *) kColorSyncDeviceDefaultProfileID:
                              [NSURL fileURLWithPath:profile]};
  BOOL ok = ColorSyncDeviceSetCustomProfiles(kColorSyncDisplayDeviceClass, uuid, (__bridge CFDictionaryRef) mapping);
  CFRelease(uuid);
  return ok;
}

@end

NSString *SDBUUID(uint32_t display) {
  CFUUIDRef uuid = CGDisplayCreateUUIDFromDisplayID(display);
  if (!uuid) {
    return @"";
  }
  NSString *value = CFBridgingRelease(CFUUIDCreateString(NULL, uuid));
  CFRelease(uuid);
  return value;
}

typedef struct {
  CFUUIDRef uuid;
  CFURLRef url;
} ProfileSearch;

static bool findProfile(CFDictionaryRef data, void *context) {
  ProfileSearch *search = context;
  CFUUIDRef device = CFDictionaryGetValue(data, kColorSyncDeviceID);
  if (device && CFEqual(device, search->uuid) && CFDictionaryGetValue(data, kColorSyncDeviceProfileIsCurrent) == kCFBooleanTrue && CFDictionaryGetValue(data, kColorSyncDeviceProfileIsDefault) == kCFBooleanTrue) {
    CFTypeRef url = CFDictionaryGetValue(data, kColorSyncDeviceProfileURL);
    if (url && CFGetTypeID(url) == CFURLGetTypeID()) {
      search->url = CFRetain(url);
      return false;
    }
  }
  return true;
}

NSString *SDBProfile(uint32_t display) {
  ProfileSearch search = {CGDisplayCreateUUIDFromDisplayID(display), NULL};
  if (!search.uuid) {
    return @"";
  }
  ColorSyncIterateDeviceProfiles(findProfile, &search);
  CFRelease(search.uuid);
  NSURL *url = CFBridgingRelease(search.url);
  return url.path ?: @"";
}
