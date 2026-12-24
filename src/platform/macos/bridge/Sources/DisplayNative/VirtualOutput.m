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
static NSString *const profile = @"/System/Library/ColorSync/Profiles/sRGB Profile.icc";

@implementation SDBOutput {
  id<Output> _owned;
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
  self = [super init];
  if (!self || ![SDBOutput available] || width == 0 || height == 0 || hz <= 0 || (hiDPI && (width < 2 || height < 2))) {
    return nil;
  }
  @try {
    id<Descriptor> d = [NSClassFromString(@"CGVirtualDisplayDescriptor") new];
    double ppi = hiDPI ? 220.0 : 110.0;
    d.name = hiDPI ? @"Sunshine Bridge HiDPI" : @"Sunshine Bridge";
    d.queue = dispatch_get_main_queue();
    d.vendorID = vendor;
    d.productID = product;
    d.serialNum = serialNumber;
    d.maxPixelsWide = width;
    d.maxPixelsHigh = height;
    d.sizeInMillimeters = CGSizeMake(width * 25.4 / ppi, height * 25.4 / ppi);
    d.redPrimary = CGPointMake(0.64, 0.33);
    d.greenPrimary = CGPointMake(0.30, 0.60);
    d.bluePrimary = CGPointMake(0.15, 0.06);
    d.whitePoint = CGPointMake(0.3127, 0.3290);

    Class mode = NSClassFromString(@"CGVirtualDisplayMode");
    id native = [(id<Mode>) [mode alloc] initWithWidth:width height:height refreshRate:hz];
    if (!native) {
      return nil;
    }
    id<Settings> s = [NSClassFromString(@"CGVirtualDisplaySettings") new];
    if (hiDPI) {
      id logical = [(id<Mode>) [mode alloc] initWithWidth:width / 2 height:height / 2 refreshRate:hz];
      if (!logical) {
        return nil;
      }
      s.hiDPI = 1;
      s.modes = @[logical, native];
    } else {
      s.hiDPI = 0;
      s.modes = @[native];
    }
    _owned = [(id<Output>) [NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:d];
    if (!_owned || ![_owned applySettings:s] || !_owned.displayID) {
      return nil;
    }
  } @catch (NSException *exception) {
    return nil;
  }
  return self;
}

- (uint32_t)displayID {
  return _owned.displayID;
}

- (BOOL)useSRGB {
  uint32_t did = self.displayID;
  if (!did || !CGDisplayIsOnline(did) || CGDisplayVendorNumber(did) != vendor || CGDisplayModelNumber(did) != product || CGDisplaySerialNumber(did) != serialNumber) {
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
