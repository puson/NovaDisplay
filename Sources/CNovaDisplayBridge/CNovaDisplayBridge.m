#import "CNovaDisplayBridge.h"
#import <IOKit/IOKitLib.h>
#import <ColorSync/ColorSync.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#import <stdatomic.h>
#import <math.h>
#import <dlfcn.h>
#import <unistd.h>
#import <mach/mach.h>
#import <mach/mach_time.h>
#import <pthread.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>

// MARK: - Private CGVirtualDisplay Runtime Interfaces

@protocol NDCGVirtualDisplayModeProto <NSObject>
- (instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height refreshRate:(double)refreshRate;
@optional
- (instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height refreshRate:(double)refreshRate transferFunction:(uint32_t)transferFunction;
@end

@protocol NDCGVirtualDisplaySettingsProto <NSObject>
- (instancetype)init;
- (void)setHiDPI:(unsigned int)hiDPI;
- (void)setModes:(NSArray *)modes;
- (void)setRotation:(unsigned int)rotation;
@optional
- (void)setIsReference:(BOOL)isReference;
@end

@protocol NDCGVirtualDisplayDescriptorProto <NSObject>
- (instancetype)init;
- (void)setDispatchQueue:(dispatch_queue_t)queue;
- (void)setName:(NSString *)name;
- (void)setVendorID:(uint32_t)vendorID;
- (void)setProductID:(uint32_t)productID;
- (void)setSerialNum:(uint32_t)serialNum;
- (void)setMaxPixelsWide:(uint32_t)maxPixelsWide;
- (void)setMaxPixelsHigh:(uint32_t)maxPixelsHigh;
- (void)setSizeInMillimeters:(CGSize)size;
- (void)setRedPrimary:(CGPoint)point;
- (void)setGreenPrimary:(CGPoint)point;
- (void)setBluePrimary:(CGPoint)point;
- (void)setWhitePoint:(CGPoint)point;
- (void)setTerminationHandler:(void (^ _Nullable)(id, id))handler;
@end

@protocol NDCGVirtualDisplayProto <NSObject>
- (nullable instancetype)initWithDescriptor:(id)descriptor;
- (BOOL)applySettings:(id)settings;
- (CGDirectDisplayID)displayID;
@end

// MARK: - Private MonitorPanel Runtime Interface

@protocol NDMPDisplayProto <NSObject>
- (nullable instancetype)initWithCGSDisplayID:(int)displayID;
- (BOOL)hasHDRModes;
- (BOOL)preferHDRModes;
- (void)setPreferHDRModes:(BOOL)prefer;
@end

@protocol NDMPDisplayMgrProto <NSObject>
- (instancetype)init;
- (nullable id<NDMPDisplayProto>)displayWithID:(int)displayID;
@end

// MARK: - Native DisplayServices Brightness

typedef int (*NDDisplayServicesGetBrightnessFn)(CGDirectDisplayID display, float *brightness);
typedef int (*NDDisplayServicesSetBrightnessFn)(CGDirectDisplayID display, float brightness);

static NDDisplayServicesGetBrightnessFn sGetBrightnessFn = NULL;
static NDDisplayServicesSetBrightnessFn sSetBrightnessFn = NULL;

static void NDEnsureDisplayServicesLoaded(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        void *handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY);
        if (handle) {
            sGetBrightnessFn = (NDDisplayServicesGetBrightnessFn)dlsym(handle, "DisplayServicesGetBrightness");
            sSetBrightnessFn = (NDDisplayServicesSetBrightnessFn)dlsym(handle, "DisplayServicesSetBrightness");
        }
    });
}

BOOL NDGetNativeBrightness(CGDirectDisplayID displayID, float *outBrightness) {
    if (!outBrightness) return NO;
    NDEnsureDisplayServicesLoaded();
    if (!sGetBrightnessFn) return NO;
    float val = 0.0f;
    int err = sGetBrightnessFn(displayID, &val);
    if (err == 0 && val >= 0.0f && val <= 1.0f) {
        *outBrightness = val;
        return YES;
    }
    return NO;
}

BOOL NDSetNativeBrightness(CGDirectDisplayID displayID, float brightness) {
    NDEnsureDisplayServicesLoaded();
    if (!sSetBrightnessFn) return NO;
    float clamped = fminf(1.0f, fmaxf(0.0f, brightness));
    int err = sSetBrightnessFn(displayID, clamped);
    return (err == 0);
}

// MARK: - SkyLight, CoreDisplay, MonitorPanel & IOMobileFramebuffer HDR Loader

typedef bool (*NDBoolDisplayFn)(uint32_t displayID);
typedef void (*NDSetDisplayBoolFn)(uint32_t displayID, bool enabled);
typedef void (*NDEnableGlobalHDRFn)(bool enabled);
typedef int  (*NDSetDisplayColorSpaceFn)(uint32_t displayID, CGColorSpaceRef colorSpace);

typedef struct {
    uint32_t depth;          // 8, 10, 12
    uint32_t isFullRange;    // 1 = Full, 0 = Limited
    uint32_t eotf;           // 0 = SDR, 1 = HDR Gamma, 2 = HDR10 PQ, 3 = HLG
    uint32_t pixelEncoding;  // 0 = RGB, 1 = YCbCr 4:4:4, 2 = YCbCr 4:2:2, 3 = YCbCr 4:2:0
} NDSLSLinkDescription;

typedef CGError (*NDSLSGetCurrentDisplayModeFn)(CGDirectDisplayID display, int32_t *outModeNum);
typedef CGError (*NDSLSGetDisplayOutputModeCountFn)(CGDirectDisplayID display, int32_t modeNum, int32_t *outCount);
typedef CGError (*NDSLSGetDisplayOutputModeLinkDescsFn)(
    CGDirectDisplayID display,
    int32_t modeNum,
    NDSLSLinkDescription *outDescs,
    int32_t *ioCount,
    int32_t * _Nullable outCurrentOutputIndex
);
typedef CGError (*NDSLSSetDisplayOutputModeFn)(CGDirectDisplayID display, int32_t modeNum, int32_t outputModeIndex);

typedef CFTypeRef NDIOMFBRef;
typedef IOReturn (*NDIOMFBOpenFn)(io_service_t service, mach_port_t owningTask, uint32_t type, NDIOMFBRef _Nullable * _Nonnull outFB);
typedef IOReturn (*NDIOMFBGetDigitalOutModeFn)(NDIOMFBRef fb, uint32_t *outColorModeID, uint32_t *outTimingModeID);
typedef IOReturn (*NDIOMFBSetDigitalOutModeFn)(NDIOMFBRef fb, uint32_t colorModeID, uint32_t timingModeID);

static NDBoolDisplayFn sSLSSupportsHDR = NULL;
static NDBoolDisplayFn sSLSIsHDREnabled = NULL;
static NDSetDisplayBoolFn sSLSSetHDREnabled = NULL;
static NDEnableGlobalHDRFn sSLSEnableHDR = NULL;
static NDSetDisplayColorSpaceFn sSLSSetColorSpace = NULL;
static NDSLSGetCurrentDisplayModeFn sSLSGetCurMode = NULL;
static NDSLSGetDisplayOutputModeCountFn sSLSGetOutModeCount = NULL;
static NDSLSGetDisplayOutputModeLinkDescsFn sSLSGetOutModeDescs = NULL;
static NDSLSSetDisplayOutputModeFn sSLSSetOutMode = NULL;

static NDBoolDisplayFn sCDSupportsHDR = NULL;
static NDBoolDisplayFn sCDIsHDREnabled = NULL;
static NDSetDisplayBoolFn sCDSetHDREnabled = NULL;

static NDIOMFBOpenFn sIOMFBOpen = NULL;
static NDIOMFBGetDigitalOutModeFn sIOMFBGetOutMode = NULL;
static NDIOMFBSetDigitalOutModeFn sIOMFBSetOutMode = NULL;

static void NDEnsureHDRFrameworksLoaded(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dlopen("/System/Library/PrivateFrameworks/MonitorPanel.framework/MonitorPanel", RTLD_LAZY);

        void *sl = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
        if (sl) {
            sSLSSupportsHDR     = (NDBoolDisplayFn)dlsym(sl, "SLSDisplaySupportsHDRMode");
            sSLSIsHDREnabled    = (NDBoolDisplayFn)dlsym(sl, "SLSDisplayIsHDRModeEnabled");
            sSLSSetHDREnabled   = (NDSetDisplayBoolFn)dlsym(sl, "SLSDisplaySetHDRModeEnabled");
            sSLSEnableHDR       = (NDEnableGlobalHDRFn)dlsym(sl, "SLSEnableHDR");
            sSLSSetColorSpace   = (NDSetDisplayColorSpaceFn)dlsym(sl, "SLSSetDisplayColorSpace");
            sSLSGetCurMode      = (NDSLSGetCurrentDisplayModeFn)dlsym(sl, "SLSGetCurrentDisplayMode");
            sSLSGetOutModeCount = (NDSLSGetDisplayOutputModeCountFn)dlsym(sl, "SLSGetDisplayOutputModeCount");
            sSLSGetOutModeDescs = (NDSLSGetDisplayOutputModeLinkDescsFn)dlsym(sl, "SLSGetDisplayOutputModeLinkDescriptions");
            sSLSSetOutMode      = (NDSLSSetDisplayOutputModeFn)dlsym(sl, "SLSSetDisplayOutputMode");
        }

        void *cd = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY);
        if (cd) {
            sCDSupportsHDR    = (NDBoolDisplayFn)dlsym(cd, "CoreDisplay_Display_SupportsHDRMode");
            sCDIsHDREnabled   = (NDBoolDisplayFn)dlsym(cd, "CoreDisplay_Display_IsHDRModeEnabled");
            sCDSetHDREnabled  = (NDSetDisplayBoolFn)dlsym(cd, "CoreDisplay_Display_SetHDRModeEnabled");
        }

        void *mfb = dlopen("/System/Library/PrivateFrameworks/IOMobileFramebuffer.framework/IOMobileFramebuffer", RTLD_LAZY);
        if (mfb) {
            sIOMFBOpen       = (NDIOMFBOpenFn)dlsym(mfb, "IOMobileFramebufferOpen");
            sIOMFBGetOutMode = (NDIOMFBGetDigitalOutModeFn)dlsym(mfb, "IOMobileFramebufferGetDigitalOutMode");
            sIOMFBSetOutMode = (NDIOMFBSetDigitalOutModeFn)dlsym(mfb, "IOMobileFramebufferSetDigitalOutMode");
        }
    });
}

/// Finds the matching IOMobileFramebuffer io_service_t for a physical CGDirectDisplayID. Caller must IOObjectRelease.
static io_service_t NDCopyIOMFBServiceForDisplay(CGDirectDisplayID displayID) {
    if (CGDisplayVendorNumber(displayID) == 0xF0F0) {
        return IO_OBJECT_NULL;
    }
    uint32_t targetVendor = CGDisplayVendorNumber(displayID);
    uint32_t targetModel  = CGDisplayModelNumber(displayID);
    BOOL isBuiltin = (CGDisplayIsBuiltin(displayID) != 0);

    io_iterator_t iter = IO_OBJECT_NULL;
    CFMutableDictionaryRef matching = IOServiceMatching("IOMobileFramebuffer");
    if (!matching) return IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter) != KERN_SUCCESS) {
        return IO_OBJECT_NULL;
    }

    io_service_t matched = IO_OBJECT_NULL;
    io_service_t fallbackExternal = IO_OBJECT_NULL;

    io_service_t svc = IO_OBJECT_NULL;
    while ((svc = IOIteratorNext(iter)) != IO_OBJECT_NULL) {
        CFTypeRef attrsRef = IORegistryEntryCreateCFProperty(svc, CFSTR("DisplayAttributes"), kCFAllocatorDefault, 0);
        if (attrsRef && CFGetTypeID(attrsRef) == CFDictionaryGetTypeID()) {
            NSDictionary *attrs = (__bridge NSDictionary *)attrsRef;
            NSDictionary *prod = attrs[@"ProductAttributes"];
            if ([prod isKindOfClass:[NSDictionary class]]) {
                uint32_t mfg = [prod[@"LegacyManufacturerID"] unsignedIntValue];
                uint32_t pid = [prod[@"ProductID"] unsignedIntValue];
                if (mfg == targetVendor && pid == targetModel) {
                    matched = svc;
                    IOObjectRetain(matched);
                } else if (!isBuiltin && fallbackExternal == IO_OBJECT_NULL) {
                    CFTypeRef extRef = IORegistryEntryCreateCFProperty(svc, CFSTR("external"), kCFAllocatorDefault, 0);
                    if (!extRef || (CFGetTypeID(extRef) == CFBooleanGetTypeID() && CFBooleanGetValue((CFBooleanRef)extRef))) {
                        fallbackExternal = svc;
                        IOObjectRetain(fallbackExternal);
                    }
                    if (extRef) CFRelease(extRef);
                }
            }
        }
        if (attrsRef) CFRelease(attrsRef);
        IOObjectRelease(svc);
        if (matched != IO_OBJECT_NULL) break;
    }
    IOObjectRelease(iter);

    if (matched != IO_OBJECT_NULL) {
        if (fallbackExternal != IO_OBJECT_NULL) IOObjectRelease(fallbackExternal);
        return matched;
    }
    return fallbackExternal;
}

@implementation NDColorModeInfo
@end

static id<NDMPDisplayProto> _Nullable NDCopyMPDisplay(CGDirectDisplayID displayID) {
    @try {
        Class mgrCls = NSClassFromString(@"MPDisplayMgr");
        if (mgrCls && [mgrCls instancesRespondToSelector:@selector(displayWithID:)]) {
            id<NDMPDisplayMgrProto> mgr = [(id<NDMPDisplayMgrProto>)[mgrCls alloc] init];
            id<NDMPDisplayProto> d = [mgr displayWithID:(int)displayID];
            if (d) return d;
        }
        Class mpCls = NSClassFromString(@"MPDisplay");
        if (mpCls && [mpCls instancesRespondToSelector:@selector(initWithCGSDisplayID:)]) {
            return [(id<NDMPDisplayProto>)[mpCls alloc] initWithCGSDisplayID:(int)displayID];
        }
    } @catch (NSException *exception) {
        return nil;
    }
    return nil;
}

BOOL NDDisplaySupportsSystemHDR(CGDirectDisplayID displayID) {
    NDEnsureHDRFrameworksLoaded();
    if (sSLSSupportsHDR && sSLSSupportsHDR(displayID)) return YES;
    if (sCDSupportsHDR && sCDSupportsHDR(displayID)) return YES;

    @try {
        id<NDMPDisplayProto> mp = NDCopyMPDisplay(displayID);
        if (mp && [mp respondsToSelector:@selector(hasHDRModes)] && [mp hasHDRModes]) {
            return YES;
        }
    } @catch (NSException *exception) {}
    return NO;
}

BOOL NDDisplayModeSupportsHDR(CGDirectDisplayID displayID, int32_t cgsModeNumber) {
    NDEnsureHDRFrameworksLoaded();
    if (cgsModeNumber < 0 || !sSLSGetOutModeCount || !sSLSGetOutModeDescs) {
        return NO;
    }
    int32_t outCount = 0;
    if (sSLSGetOutModeCount(displayID, cgsModeNumber, &outCount) != kCGErrorSuccess ||
        outCount <= 0 || outCount > 64) {
        return NO;
    }
    NDSLSLinkDescription descs[64];
    memset(descs, 0, sizeof(descs));
    int32_t ioCount = outCount;
    if (sSLSGetOutModeDescs(displayID, cgsModeNumber, descs, &ioCount, NULL) != kCGErrorSuccess || ioCount <= 0) {
        return NO;
    }
    for (int32_t i = 0; i < ioCount; i++) {
        if (descs[i].eotf >= 1) {
            return YES;
        }
    }
    return NO;
}

BOOL NDDisplayHasEDIDHDRSupport(CGDirectDisplayID displayID) {
    if (NDDisplaySupportsSystemHDR(displayID)) return YES;
    io_service_t svc = NDCopyIOMFBServiceForDisplay(displayID);
    if (svc == IO_OBJECT_NULL) return NO;

    BOOL hasHDR = NO;
    CFTypeRef attrsRef = IORegistryEntryCreateCFProperty(svc, CFSTR("DisplayAttributes"), kCFAllocatorDefault, 0);
    if (attrsRef && CFGetTypeID(attrsRef) == CFDictionaryGetTypeID()) {
        NSDictionary *attrs = (__bridge NSDictionary *)attrsRef;
        if ([attrs[@"SupportsPQEOTF"] boolValue] ||
            [attrs[@"SupportsHDRStaticMetadataType1"] boolValue] ||
            [attrs[@"SupportsHLGEOTF"] boolValue] ||
            [attrs[@"SupportsHDRGammaEOTF"] boolValue]) {
            hasHDR = YES;
        }
    }
    if (attrsRef) CFRelease(attrsRef);
    IOObjectRelease(svc);
    return hasHDR;
}

NSArray<NDColorModeInfo *> *NDCopyAvailableColorModes(
    CGDirectDisplayID displayID,
    uint32_t * _Nullable outActiveDigitalColorID,
    uint32_t * _Nullable outActiveDigitalTimingID
) {
    NDEnsureHDRFrameworksLoaded();
    if (outActiveDigitalColorID) *outActiveDigitalColorID = 0;
    if (outActiveDigitalTimingID) *outActiveDigitalTimingID = 0;

    if (CGDisplayVendorNumber(displayID) == 0xF0F0 || CGDisplayIsBuiltin(displayID)) {
        return @[];
    }

    // 1. Primary Authoritative Source: SkyLight WindowServer OutputMode LinkDescriptions
    //    (Matches BetterDisplay's exact connection color mode list & supports unprivileged switching via SLSSetDisplayOutputMode)
    if (sSLSGetCurMode && sSLSGetOutModeCount && sSLSGetOutModeDescs) {
        int32_t curCGSMode = -1;
        int32_t outCount = 0;
        if (sSLSGetCurMode(displayID, &curCGSMode) == kCGErrorSuccess &&
            curCGSMode >= 0 &&
            sSLSGetOutModeCount(displayID, curCGSMode, &outCount) == kCGErrorSuccess &&
            outCount > 0 && outCount <= 64) {

            NDSLSLinkDescription descs[64];
            memset(descs, 0, sizeof(descs));
            int32_t ioCount = outCount;
            int32_t activeIdx = -1;
            if (sSLSGetOutModeDescs(displayID, curCGSMode, descs, &ioCount, &activeIdx) == kCGErrorSuccess && ioCount > 0) {
                uint32_t encodedTimingID = (uint32_t)(curCGSMode + 1); // Non-zero CGS mode handle
                uint32_t encodedActiveColorID = (activeIdx >= 0) ? (uint32_t)(1000 + activeIdx) : 0;
                if (outActiveDigitalTimingID) *outActiveDigitalTimingID = encodedTimingID;
                if (outActiveDigitalColorID) *outActiveDigitalColorID = encodedActiveColorID;

                NSMutableArray<NDColorModeInfo *> *slsResults = [NSMutableArray arrayWithCapacity:(NSUInteger)ioCount];
                for (int32_t i = 0; i < ioCount; i++) {
                    NDSLSLinkDescription d = descs[i];
                    NDColorModeInfo *info = [[NDColorModeInfo alloc] init];
                    info.colorElementID         = (uint32_t)i;
                    info.digitalOutColorID      = (uint32_t)(1000 + i);
                    info.digitalOutTimingID     = encodedTimingID;
                    info.depth                  = d.depth;
                    info.pixelEncoding          = d.pixelEncoding; // 0=RGB, 1=YCbCr444, 2=YCbCr422, 3=YCbCr420
                    info.dynamicRange           = (d.isFullRange != 0) ? 1 : 0; // 1=Full, 0=Limited
                    info.eotf                   = d.eotf; // 0=SDR, 1=HDR Gamma, 2=HDR10 PQ, 3=HLG
                    info.colorimetry            = (d.eotf >= 1) ? 9 : ((d.pixelEncoding == 0) ? 10 : 1);
                    info.score                  = 0;
                    info.usesSkyLightOutputMode = YES;
                    info.isVirtual              = NO;
                    info.isCurrent              = (i == activeIdx);
                    [slsResults addObject:info];
                }
                return slsResults;
            }
        }
    }

    // 2. Hardware Fallback: IOMobileFramebuffer TimingElements
    if (!sIOMFBOpen || !sIOMFBGetOutMode) return @[];

    io_service_t svc = NDCopyIOMFBServiceForDisplay(displayID);
    if (svc == IO_OBJECT_NULL) return @[];

    uint32_t activeColorOutID = 0;
    uint32_t activeTimingOutID = 0;
    NDIOMFBRef fb = NULL;
    if (sIOMFBOpen(svc, mach_task_self(), 0, &fb) == KERN_SUCCESS && fb != NULL) {
        if (sIOMFBGetOutMode(fb, &activeColorOutID, &activeTimingOutID) == KERN_SUCCESS) {
            if (outActiveDigitalColorID) *outActiveDigitalColorID = activeColorOutID;
            if (outActiveDigitalTimingID) *outActiveDigitalTimingID = activeTimingOutID;
        }
        CFRelease(fb);
    }

    if (activeTimingOutID == 0) {
        CFTypeRef dpTidRef = IORegistryEntryCreateCFProperty(svc, CFSTR("DPTimingModeId"), kCFAllocatorDefault, 0);
        if (dpTidRef && CFGetTypeID(dpTidRef) == CFNumberGetTypeID()) {
            activeTimingOutID = [(__bridge NSNumber *)dpTidRef unsignedIntValue];
            if (outActiveDigitalTimingID) *outActiveDigitalTimingID = activeTimingOutID;
        }
        if (dpTidRef) CFRelease(dpTidRef);
    }

    NSMutableArray<NDColorModeInfo *> *results = [NSMutableArray array];
    CFTypeRef teRef = IORegistryEntryCreateCFProperty(svc, CFSTR("TimingElements"), kCFAllocatorDefault, 0);
    if (teRef && CFGetTypeID(teRef) == CFArrayGetTypeID()) {
        NSArray *timings = (__bridge NSArray *)teRef;
        uint32_t baseOffset = (activeTimingOutID >= 10000) ? (activeTimingOutID / 10000) * 10000 : 0;
        uint32_t targetElementTimingID = (activeTimingOutID > baseOffset) ? (activeTimingOutID - baseOffset) : activeTimingOutID;

        NSDictionary *matchedTiming = nil;
        for (NSDictionary *t in timings) {
            if (![t isKindOfClass:[NSDictionary class]]) continue;
            uint32_t tid = [t[@"ID"] unsignedIntValue];
            if (tid == targetElementTimingID || tid == activeTimingOutID) {
                matchedTiming = t;
                break;
            }
        }

        NSArray *colorModes = matchedTiming[@"ColorModes"];
        if ([colorModes isKindOfClass:[NSArray class]]) {
            NSMutableSet<NSString *> *seenFormatKeys = [NSMutableSet set];
            for (NSDictionary *cm in colorModes) {
                if (![cm isKindOfClass:[NSDictionary class]]) continue;
                uint32_t cid = [cm[@"ID"] unsignedIntValue];
                uint32_t digitalColorID = baseOffset + cid;
                BOOL isCur = (digitalColorID == activeColorOutID && activeColorOutID != 0);

                uint32_t rawEnc = [cm[@"PixelEncoding"] unsignedIntValue];
                uint32_t normEnc = 0;
                if (rawEnc == 0) normEnc = 0;
                else if (rawEnc == 1 || rawEnc == 3) normEnc = 1;
                else if (rawEnc == 2) normEnc = 2;
                else normEnc = 3;

                // In IOMobileFramebuffer TimingElements: DynamicRange 0 = Full, 1 = Limited!
                uint32_t rawDyn = [cm[@"DynamicRange"] unsignedIntValue];
                uint32_t normFullRange = (rawDyn == 0) ? 1 : 0;

                uint32_t depth = [cm[@"Depth"] unsignedIntValue];
                uint32_t eotf  = [cm[@"EOTF"] unsignedIntValue];

                NSString *dedupKey = [NSString stringWithFormat:@"%u-%u-%u-%u", depth, normEnc, normFullRange, eotf];
                if (!isCur && [seenFormatKeys containsObject:dedupKey]) {
                    continue;
                }
                [seenFormatKeys addObject:dedupKey];

                NDColorModeInfo *info = [[NDColorModeInfo alloc] init];
                info.colorElementID         = cid;
                info.digitalOutColorID      = digitalColorID;
                info.digitalOutTimingID     = activeTimingOutID;
                info.depth                  = depth;
                info.pixelEncoding          = normEnc;
                info.dynamicRange           = normFullRange;
                info.colorimetry            = [cm[@"Colorimetry"] unsignedIntValue];
                info.eotf                   = eotf;
                info.score                  = [cm[@"Score"] intValue];
                info.usesSkyLightOutputMode = NO;
                info.isVirtual              = [cm[@"IsVirtual"] boolValue];
                info.isCurrent              = isCur;
                [results addObject:info];
            }
        }
    }
    if (teRef) CFRelease(teRef);
    IOObjectRelease(svc);

    return results;
}

BOOL NDIsHDRActive(CGDirectDisplayID displayID, BOOL * _Nullable outIsForcedHardwareColorMode) {
    NDEnsureHDRFrameworksLoaded();
    if (outIsForcedHardwareColorMode) *outIsForcedHardwareColorMode = NO;

    BOOL sysHDR = NO;
    if (sSLSIsHDREnabled && sSLSIsHDREnabled(displayID)) sysHDR = YES;
    if (!sysHDR && sCDIsHDREnabled && sCDIsHDREnabled(displayID)) sysHDR = YES;

    if (sysHDR) {
        return YES;
    }

    // Check if an HDR EOTF (>= 1, e.g. ST.2084 PQ EOTF == 2) is currently forced on IOMobileFramebuffer
    uint32_t curColor = 0, curTiming = 0;
    NSArray<NDColorModeInfo *> *modes = NDCopyAvailableColorModes(displayID, &curColor, &curTiming);
    for (NDColorModeInfo *m in modes) {
        if (m.isCurrent && m.eotf >= 1) {
            if (outIsForcedHardwareColorMode) *outIsForcedHardwareColorMode = YES;
            return YES;
        }
    }
    return NO;
}

BOOL NDSetSystemHDREnabled(CGDirectDisplayID displayID, BOOL enabled) {
    NDEnsureHDRFrameworksLoaded();
    BOOL invoked = NO;
    BOOL isVirtual = (CGDisplayVendorNumber(displayID) == 0xF0F0);

    @try {
        id<NDMPDisplayProto> mp = NDCopyMPDisplay(displayID);
        if (mp && [mp respondsToSelector:@selector(setPreferHDRModes:)]) {
            [mp setPreferHDRModes:enabled];
            invoked = YES;
        }
    } @catch (NSException *exception) {}

    if (sSLSSetHDREnabled) {
        sSLSSetHDREnabled(displayID, (bool)enabled);
        invoked = YES;
    }
    if (sCDSetHDREnabled) {
        sCDSetHDREnabled(displayID, (bool)enabled);
        invoked = YES;
    }
    if (enabled && sSLSEnableHDR) {
        sSLSEnableHDR(true);
    }

    if (isVirtual) {
        return invoked;
    }

    if (enabled) {
        if (NDIsHDRActive(displayID, NULL)) {
            return YES;
        }

        // Check if current CGSDisplayMode exposes an HDR LinkDescription in SkyLight and select it if needed
        BOOL modeHasHDRLink = NO;
        if (sSLSGetCurMode && sSLSGetOutModeCount && sSLSGetOutModeDescs && sSLSSetOutMode) {
            int32_t curMode = -1;
            int32_t outCount = 0;
            if (sSLSGetCurMode(displayID, &curMode) == kCGErrorSuccess &&
                curMode >= 0 &&
                sSLSGetOutModeCount(displayID, curMode, &outCount) == kCGErrorSuccess &&
                outCount > 0 && outCount <= 64) {
                NDSLSLinkDescription descs[64];
                memset(descs, 0, sizeof(descs));
                int32_t ioCount = outCount;
                int32_t activeIdx = -1;
                if (sSLSGetOutModeDescs(displayID, curMode, descs, &ioCount, &activeIdx) == kCGErrorSuccess) {
                    int32_t bestHDRIdx = -1;
                    int bestScore = -1;
                    for (int32_t i = 0; i < ioCount; i++) {
                        if (descs[i].eotf >= 1) {
                            modeHasHDRLink = YES;
                            int score = 0;
                            if (descs[i].eotf == 2) score += 100;
                            if (descs[i].pixelEncoding == 0) score += 40;
                            score += (int)descs[i].depth;
                            if (descs[i].isFullRange != 0) score += 5;
                            if (score > bestScore) {
                                bestScore = score;
                                bestHDRIdx = i;
                            }
                        }
                    }
                    if (bestHDRIdx >= 0 && bestHDRIdx != activeIdx) {
                        sSLSSetOutMode(displayID, curMode, bestHDRIdx);
                        if (sSLSSetHDREnabled) sSLSSetHDREnabled(displayID, true);
                        if (sCDSetHDREnabled) sCDSetHDREnabled(displayID, true);
                    }
                }
            }
        }

        if (!modeHasHDRLink && !NDDisplaySupportsSystemHDR(displayID)) {
            return NO;
        }

        for (int attempt = 0; attempt < 3; attempt++) {
            usleep(25000);
            if (NDIsHDRActive(displayID, NULL)) {
                return YES;
            }
        }
        return NDIsHDRActive(displayID, NULL);
    } else {
        // Ensure SkyLight output mode also returns to SDR if an HDR link mode remained selected
        if (sSLSGetCurMode && sSLSGetOutModeCount && sSLSGetOutModeDescs && sSLSSetOutMode) {
            int32_t curMode = -1;
            int32_t outCount = 0;
            if (sSLSGetCurMode(displayID, &curMode) == kCGErrorSuccess &&
                curMode >= 0 &&
                sSLSGetOutModeCount(displayID, curMode, &outCount) == kCGErrorSuccess &&
                outCount > 0 && outCount <= 64) {
                NDSLSLinkDescription descs[64];
                memset(descs, 0, sizeof(descs));
                int32_t ioCount = outCount;
                int32_t activeIdx = -1;
                if (sSLSGetOutModeDescs(displayID, curMode, descs, &ioCount, &activeIdx) == kCGErrorSuccess &&
                    activeIdx >= 0 && activeIdx < ioCount && descs[activeIdx].eotf >= 1) {
                    int32_t bestSDRIdx = -1;
                    int bestScore = -1;
                    for (int32_t i = 0; i < ioCount; i++) {
                        if (descs[i].eotf == 0) {
                            int score = 0;
                            if (descs[i].pixelEncoding == 0) score += 40;
                            score += (int)descs[i].depth;
                            if (descs[i].isFullRange != 0) score += 5;
                            if (score > bestScore) {
                                bestScore = score;
                                bestSDRIdx = i;
                            }
                        }
                    }
                    if (bestSDRIdx >= 0) {
                        sSLSSetOutMode(displayID, curMode, bestSDRIdx);
                    }
                }
            }
        }
        CGDisplayRestoreColorSyncSettings();
        return invoked;
    }
}

BOOL NDApplyDigitalOutColorMode(
    CGDirectDisplayID displayID,
    uint32_t digitalOutColorID,
    uint32_t digitalOutTimingID,
    BOOL enableWindowServerHDR
) {
    NDEnsureHDRFrameworksLoaded();
    if (digitalOutColorID == 0) {
        return NO;
    }

    // 1. Primary Authoritative Path: SkyLight SLSSetDisplayOutputMode (works cleanly through WindowServer without root!)
    if (sSLSGetCurMode && sSLSGetOutModeCount && sSLSGetOutModeDescs && sSLSSetOutMode) {
        NSArray<NDColorModeInfo *> *initialModes = NDCopyAvailableColorModes(displayID, NULL, NULL);
        NDColorModeInfo *requested = nil;
        for (NDColorModeInfo *m in initialModes) {
            if (m.digitalOutColorID == digitalOutColorID || m.colorElementID == digitalOutColorID) {
                requested = m;
                break;
            }
        }

        if (requested && requested.usesSkyLightOutputMode) {
            uint32_t wantDepth = requested.depth;
            uint32_t wantRange = requested.dynamicRange;
            uint32_t wantEOTF  = requested.eotf;
            uint32_t wantEnc   = requested.pixelEncoding;

            if (enableWindowServerHDR) {
                if (NDDisplaySupportsSystemHDR(displayID)) {
                    NDSetSystemHDREnabled(displayID, YES);
                } else {
                    if (sSLSEnableHDR) sSLSEnableHDR(true);
                    if (sSLSSetHDREnabled) sSLSSetHDREnabled(displayID, true);
                    if (sCDSetHDREnabled) sCDSetHDREnabled(displayID, true);
                }
            } else {
                if ((sSLSIsHDREnabled && sSLSIsHDREnabled(displayID)) ||
                    (sCDIsHDREnabled && sCDIsHDREnabled(displayID))) {
                    NDSetSystemHDREnabled(displayID, NO);
                }
            }

            int32_t liveCGSMode = -1;
            int32_t outCount = 0;
            if (sSLSGetCurMode(displayID, &liveCGSMode) == kCGErrorSuccess &&
                liveCGSMode >= 0 &&
                sSLSGetOutModeCount(displayID, liveCGSMode, &outCount) == kCGErrorSuccess &&
                outCount > 0 && outCount <= 64) {

                NDSLSLinkDescription descs[64];
                memset(descs, 0, sizeof(descs));
                int32_t ioCount = outCount;
                int32_t activeIdx = -1;
                if (sSLSGetOutModeDescs(displayID, liveCGSMode, descs, &ioCount, &activeIdx) == kCGErrorSuccess) {
                    int32_t matchedIdx = -1;
                    for (int32_t i = 0; i < ioCount; i++) {
                        uint32_t r = (descs[i].isFullRange != 0) ? 1 : 0;
                        if (descs[i].depth == wantDepth &&
                            r == wantRange &&
                            descs[i].eotf == wantEOTF &&
                            descs[i].pixelEncoding == wantEnc) {
                            matchedIdx = i;
                            break;
                        }
                    }
                    if (matchedIdx < 0 && digitalOutColorID >= 1000 && (int32_t)(digitalOutColorID - 1000) < ioCount) {
                        matchedIdx = (int32_t)(digitalOutColorID - 1000);
                    }
                    if (matchedIdx >= 0) {
                        if (matchedIdx == activeIdx) {
                            return YES;
                        }
                        CGError slsErr = sSLSSetOutMode(displayID, liveCGSMode, matchedIdx);
                        if (slsErr == kCGErrorSuccess) {
                            return YES;
                        }
                    }
                }
            }
        }
    }

    // 2. Hardware Fallback Path: Direct IOMobileFramebuffer SetDigitalOutMode
    if (!sIOMFBOpen || !sIOMFBSetOutMode || digitalOutTimingID == 0) {
        return NO;
    }

    io_service_t svc = NDCopyIOMFBServiceForDisplay(displayID);
    if (svc == IO_OBJECT_NULL) return NO;

    NDIOMFBRef fb = NULL;
    IOReturn openRet = sIOMFBOpen(svc, mach_task_self(), 0, &fb);
    IOObjectRelease(svc);

    if (openRet != KERN_SUCCESS || fb == NULL) {
        return NO;
    }

    if (enableWindowServerHDR) {
        if (sSLSEnableHDR) sSLSEnableHDR(true);
        if (sSLSSetHDREnabled) sSLSSetHDREnabled(displayID, true);
        if (sCDSetHDREnabled) sCDSetHDREnabled(displayID, true);
    }

    IOReturn setRet = sIOMFBSetOutMode(fb, digitalOutColorID, digitalOutTimingID);
    CFRelease(fb);

    if (setRet == KERN_SUCCESS) {
        if (enableWindowServerHDR) {
            if (sSLSSetColorSpace) {
                CGColorSpaceRef hdrCS = CGColorSpaceCreateWithName(kCGColorSpaceITUR_2100_PQ);
                if (!hdrCS) hdrCS = CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearDisplayP3);
                if (hdrCS) {
                    sSLSSetColorSpace(displayID, hdrCS);
                    CFRelease(hdrCS);
                }
            }
        } else {
            if (sSLSSetHDREnabled) sSLSSetHDREnabled(displayID, false);
            if (sCDSetHDREnabled) sCDSetHDREnabled(displayID, false);
            if (sSLSSetColorSpace) {
                CGColorSpaceRef sdrCS = CGColorSpaceCreateWithName(kCGColorSpaceDisplayP3);
                if (sdrCS) {
                    sSLSSetColorSpace(displayID, sdrCS);
                    CFRelease(sdrCS);
                }
            }
            CGDisplayRestoreColorSyncSettings();
        }
        return YES;
    }

    return NO;
}

// MARK: - Apple Silicon DDC/CI (IOAVService)

typedef CFTypeRef NDIOAVServiceRef;
typedef NDIOAVServiceRef (*NDIOAVServiceCreateWithServiceFn)(CFAllocatorRef allocator, io_service_t service);
typedef IOReturn (*NDIOAVServiceReadI2CFn)(NDIOAVServiceRef service, uint32_t chipAddress, uint32_t offset, void *outputBuffer, uint32_t outputBufferSize);
typedef IOReturn (*NDIOAVServiceWriteI2CFn)(NDIOAVServiceRef service, uint32_t chipAddress, uint32_t dataAddress, void *inputBuffer, uint32_t inputBufferSize);

static NDIOAVServiceCreateWithServiceFn sAVCreateWithService = NULL;
static NDIOAVServiceReadI2CFn sAVReadI2C = NULL;
static NDIOAVServiceWriteI2CFn sAVWriteI2C = NULL;

static void NDEnsureIOAVServiceLoaded(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        void *handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
        if (handle) {
            sAVCreateWithService = (NDIOAVServiceCreateWithServiceFn)dlsym(handle, "IOAVServiceCreateWithService");
            sAVReadI2C = (NDIOAVServiceReadI2CFn)dlsym(handle, "IOAVServiceReadI2C");
            sAVWriteI2C = (NDIOAVServiceWriteI2CFn)dlsym(handle, "IOAVServiceWriteI2C");
        }
    });
}

static NSLock *NDDDCLock(void) {
    static NSLock *lock = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        lock = [[NSLock alloc] init];
    });
    return lock;
}

static BOOL NDServiceMatchesDisplayID(io_service_t service, CGDirectDisplayID displayID) {
    uint32_t targetModel = CGDisplayModelNumber(displayID);
    uint32_t targetSerial = CGDisplaySerialNumber(displayID);

    io_registry_entry_t current = service;
    IOObjectRetain(current);

    BOOL matched = NO;
    for (int depth = 0; depth < 8; depth++) {
        CFTypeRef attrsRef = IORegistryEntryCreateCFProperty(current, CFSTR("DisplayAttributes"), kCFAllocatorDefault, 0);
        if (attrsRef) {
            if (CFGetTypeID(attrsRef) == CFDictionaryGetTypeID()) {
                NSDictionary *attrs = (__bridge NSDictionary *)attrsRef;
                NSDictionary *prod = attrs[@"ProductAttributes"];
                if ([prod isKindOfClass:[NSDictionary class]]) {
                    NSNumber *prodID = prod[@"ProductID"];
                    NSNumber *serialNum = prod[@"SerialNumber"];
                    if (prodID && [prodID unsignedIntValue] == targetModel) {
                        if (targetSerial == 0 || !serialNum || [serialNum unsignedIntValue] == targetSerial) {
                            matched = YES;
                        }
                    }
                }
            }
            CFRelease(attrsRef);
        }
        if (matched) break;

        io_registry_entry_t parent = IO_OBJECT_NULL;
        kern_return_t kr = IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent);
        IOObjectRelease(current);
        if (kr != KERN_SUCCESS || parent == IO_OBJECT_NULL) {
            current = IO_OBJECT_NULL;
            break;
        }
        current = parent;
    }
    if (current != IO_OBJECT_NULL) {
        IOObjectRelease(current);
    }
    return matched;
}

static NDIOAVServiceRef _Nullable NDCopyAVServiceForDisplay(CGDirectDisplayID displayID) {
    if (CGDisplayIsBuiltin(displayID)) {
        return NULL;
    }
    NDEnsureIOAVServiceLoaded();
    if (!sAVCreateWithService) {
        return NULL;
    }

    uint32_t activeDisplays[16];
    uint32_t displayCount = 0;
    int targetExternalIndex = -1;
    if (CGGetActiveDisplayList(16, activeDisplays, &displayCount) == kCGErrorSuccess) {
        int extIdx = 0;
        for (uint32_t i = 0; i < displayCount; i++) {
            CGDirectDisplayID d = activeDisplays[i];
            if (CGDisplayIsBuiltin(d)) continue;
            if (CGDisplayVendorNumber(d) == 0xF0F0) continue;
            if (d == displayID) {
                targetExternalIndex = extIdx;
                break;
            }
            extIdx++;
        }
    }

    io_iterator_t iterator = IO_OBJECT_NULL;
    CFMutableDictionaryRef matching = IOServiceMatching("DCPAVServiceProxy");
    if (!matching) return NULL;

    if (IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) != KERN_SUCCESS) {
        return NULL;
    }

    NSMutableArray<NSNumber *> *externalServices = [NSMutableArray array];
    io_service_t matchedExact = IO_OBJECT_NULL;

    io_service_t service = IO_OBJECT_NULL;
    while ((service = IOIteratorNext(iterator)) != IO_OBJECT_NULL) {
        CFTypeRef locRef = IORegistryEntryCreateCFProperty(service, CFSTR("Location"), kCFAllocatorDefault, 0);
        BOOL isExternal = NO;
        if (locRef) {
            if (CFGetTypeID(locRef) == CFStringGetTypeID()) {
                NSString *loc = (__bridge NSString *)locRef;
                isExternal = [loc isEqualToString:@"External"];
            }
            CFRelease(locRef);
        }

        if (isExternal) {
            if (matchedExact == IO_OBJECT_NULL && NDServiceMatchesDisplayID(service, displayID)) {
                matchedExact = service;
                IOObjectRetain(matchedExact);
            }
            [externalServices addObject:@(service)];
        } else {
            IOObjectRelease(service);
        }
    }
    IOObjectRelease(iterator);

    NDIOAVServiceRef resultService = NULL;
    if (matchedExact != IO_OBJECT_NULL) {
        resultService = sAVCreateWithService(kCFAllocatorDefault, matchedExact);
        IOObjectRelease(matchedExact);
    } else if (targetExternalIndex >= 0 && targetExternalIndex < (int)externalServices.count) {
        io_service_t fallbackSvc = (io_service_t)[externalServices[targetExternalIndex] unsignedIntValue];
        resultService = sAVCreateWithService(kCFAllocatorDefault, fallbackSvc);
    } else if (externalServices.count == 1) {
        io_service_t onlySvc = (io_service_t)[externalServices[0] unsignedIntValue];
        resultService = sAVCreateWithService(kCFAllocatorDefault, onlySvc);
    }

    for (NSNumber *num in externalServices) {
        IOObjectRelease((io_service_t)[num unsignedIntValue]);
    }

    return resultService;
}

static _Atomic bool gDisplaySleepSuspended = false;

BOOL NDIsDisplaySleepSuspended(void) {
    return atomic_load_explicit(&gDisplaySleepSuspended, memory_order_relaxed);
}

BOOL NDHasDDCService(CGDirectDisplayID displayID) {
    if (atomic_load_explicit(&gDisplaySleepSuspended, memory_order_relaxed)) {
        return NO;
    }
    if (CGDisplayIsBuiltin(displayID) || CGDisplayVendorNumber(displayID) == 0xF0F0) {
        return NO;
    }
    NDIOAVServiceRef svc = NDCopyAVServiceForDisplay(displayID);
    if (svc) {
        CFRelease(svc);
        return YES;
    }
    return NO;
}

BOOL NDWriteDDC(CGDirectDisplayID displayID, uint8_t vcpCode, uint16_t value) {
    if (atomic_load_explicit(&gDisplaySleepSuspended, memory_order_relaxed)) {
        return NO;
    }
    NDEnsureIOAVServiceLoaded();
    if (!sAVWriteI2C) return NO;

    [NDDDCLock() lock];
    @try {
        NDIOAVServiceRef avService = NDCopyAVServiceForDisplay(displayID);
        if (!avService) return NO;

        uint8_t packet[6];
        packet[0] = 0x84;
        packet[1] = 0x03;
        packet[2] = vcpCode;
        packet[3] = (uint8_t)((value >> 8) & 0xFF);
        packet[4] = (uint8_t)(value & 0xFF);
        packet[5] = 0x6E ^ 0x51 ^ packet[0] ^ packet[1] ^ packet[2] ^ packet[3] ^ packet[4];

        BOOL ok = NO;
        for (int attempt = 0; attempt < 2; attempt++) {
            IOReturn ret = sAVWriteI2C(avService, 0x37, 0x51, packet, sizeof(packet));
            if (ret == KERN_SUCCESS) {
                ok = YES;
            }
            usleep(12000);
        }
        CFRelease(avService);
        return ok;
    } @finally {
        [NDDDCLock() unlock];
    }
}

BOOL NDReadDDC(CGDirectDisplayID displayID, uint8_t vcpCode, uint16_t *outCurrent, uint16_t *outMax) {
    if (atomic_load_explicit(&gDisplaySleepSuspended, memory_order_relaxed)) {
        return NO;
    }
    NDEnsureIOAVServiceLoaded();
    if (!sAVWriteI2C || !sAVReadI2C) return NO;

    [NDDDCLock() lock];
    @try {
        NDIOAVServiceRef avService = NDCopyAVServiceForDisplay(displayID);
        if (!avService) return NO;

        uint8_t writePacket[4];
        writePacket[0] = 0x82;
        writePacket[1] = 0x01;
        writePacket[2] = vcpCode;
        writePacket[3] = 0x6E ^ 0x51 ^ writePacket[0] ^ writePacket[1] ^ writePacket[2];

        BOOL success = NO;
        for (int attempt = 0; attempt < 2; attempt++) {
            IOReturn wRet = sAVWriteI2C(avService, 0x37, 0x51, writePacket, sizeof(writePacket));
            if (wRet != KERN_SUCCESS) {
                usleep(20000);
                continue;
            }
            usleep(42000);

            uint8_t reply[11] = {0};
            IOReturn rRet = sAVReadI2C(avService, 0x37, 0x00, reply, sizeof(reply));
            if (rRet == KERN_SUCCESS) {
                if (reply[2] == 0x02 && reply[3] == 0x00 && reply[4] == vcpCode) {
                    uint16_t maxVal = ((uint16_t)reply[6] << 8) | (uint16_t)reply[7];
                    uint16_t curVal = ((uint16_t)reply[8] << 8) | (uint16_t)reply[9];
                    if (outCurrent) *outCurrent = curVal;
                    if (outMax) *outMax = (maxVal > 0) ? maxVal : 100;
                    success = YES;
                    break;
                }
            }
            usleep(20000);
        }

        CFRelease(avService);
        return success;
    } @finally {
        [NDDDCLock() unlock];
    }
}

static NSArray<NSNumber *> *NDParseVCP60FromCapabilitiesString(NSString *capStr) {
    if (!capStr || capStr.length == 0) return @[];
    NSRange vcpRange = [capStr rangeOfString:@"vcp(" options:NSCaseInsensitiveSearch];
    if (vcpRange.location == NSNotFound) return @[];

    NSUInteger start = NSMaxRange(vcpRange);
    NSInteger depth = 1;
    NSUInteger end = start;
    while (end < capStr.length && depth > 0) {
        unichar ch = [capStr characterAtIndex:end];
        if (ch == '(') depth++;
        else if (ch == ')') depth--;
        end++;
    }
    if (end <= start) return @[];

    NSString *vcpBody = [capStr substringWithRange:NSMakeRange(start, end - start - (depth == 0 ? 1 : 0))];
    // Locate token "60(" at start of vcpBody or preceded by whitespace / ')'
    NSUInteger searchPos = 0;
    while (searchPos < vcpBody.length) {
        NSRange r = [vcpBody rangeOfString:@"60(" options:NSCaseInsensitiveSearch range:NSMakeRange(searchPos, vcpBody.length - searchPos)];
        if (r.location == NSNotFound) break;
        BOOL validBoundary = (r.location == 0);
        if (!validBoundary) {
            unichar prev = [vcpBody characterAtIndex:r.location - 1];
            validBoundary = (prev == ' ' || prev == '\t' || prev == ')' || prev == '(');
        }
        if (validBoundary) {
            NSUInteger listStart = NSMaxRange(r);
            NSRange closeParen = [vcpBody rangeOfString:@")" options:0 range:NSMakeRange(listStart, vcpBody.length - listStart)];
            if (closeParen.location != NSNotFound && closeParen.location > listStart) {
                NSString *codesStr = [vcpBody substringWithRange:NSMakeRange(listStart, closeParen.location - listStart)];
                NSArray<NSString *> *tokens = [codesStr componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@" ,\t\r\n"]];
                NSMutableArray<NSNumber *> *parsed = [NSMutableArray array];
                for (NSString *tok in tokens) {
                    if (tok.length == 0) continue;
                    char *endPtr = NULL;
                    unsigned long val = strtoul(tok.UTF8String, &endPtr, 16);
                    if (endPtr != tok.UTF8String && val > 0 && val <= 0xFF) {
                        NSNumber *num = @((uint16_t)val);
                        if (![parsed containsObject:num]) {
                            [parsed addObject:num];
                        }
                    }
                }
                return parsed;
            }
            break;
        }
        searchPos = NSMaxRange(r);
    }
    return @[];
}

NSArray<NSNumber *> *NDCopyDDCSupportedInputCodes(CGDirectDisplayID displayID) {
    if (atomic_load_explicit(&gDisplaySleepSuspended, memory_order_relaxed)) {
        return @[];
    }
    NDEnsureIOAVServiceLoaded();
    if (!sAVWriteI2C || !sAVReadI2C) return @[];
    if (CGDisplayIsBuiltin(displayID) || CGDisplayVendorNumber(displayID) == 0xF0F0) return @[];

    static NSMutableDictionary<NSString *, NSArray<NSNumber *> *> *sCapsCache = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sCapsCache = [NSMutableDictionary dictionary];
    });

    NSString *uuidKey = NDGetDisplayUUIDString(displayID) ?: [NSString stringWithFormat:@"did-%u", displayID];

    [NDDDCLock() lock];
    @try {
        NSArray<NSNumber *> *cached = sCapsCache[uuidKey];
        if (cached != nil) {
            return cached;
        }

        NDIOAVServiceRef avService = NDCopyAVServiceForDisplay(displayID);
        if (!avService) return @[];

        NSMutableData *capData = [NSMutableData dataWithCapacity:320];
        uint16_t offset = 0;
        NSInteger parenBalance = 0;
        BOOL sawOpeningParen = NO;

        for (int chunk = 0; chunk < 28; chunk++) {
            uint8_t req[5];
            req[0] = 0x83;
            req[1] = 0xF3;
            req[2] = (uint8_t)((offset >> 8) & 0xFF);
            req[3] = (uint8_t)(offset & 0xFF);
            req[4] = 0x6E ^ 0x51 ^ req[0] ^ req[1] ^ req[2] ^ req[3];

            if (sAVWriteI2C(avService, 0x37, 0x51, req, sizeof(req)) != KERN_SUCCESS) {
                break;
            }
            usleep(45000);

            uint8_t reply[38] = {0};
            if (sAVReadI2C(avService, 0x37, 0x00, reply, 37) != KERN_SUCCESS) {
                break;
            }
            int len = (int)(reply[1] & 0x7F);
            if (reply[2] != 0xE3 || len <= 3) {
                break;
            }
            int payLen = len - 3;
            if (payLen > 32) payLen = 32;
            if (payLen <= 0) {
                break;
            }

            const uint8_t *payload = &reply[5];
            [capData appendBytes:payload length:(NSUInteger)payLen];
            for (int i = 0; i < payLen; i++) {
                if (payload[i] == '(') { parenBalance++; sawOpeningParen = YES; }
                else if (payload[i] == ')') { parenBalance--; }
            }
            offset += (uint16_t)payLen;

            if (sawOpeningParen && parenBalance <= 0 && capData.length >= 16) {
                break;
            }
        }

        CFRelease(avService);

        if (capData.length > 0) {
            NSString *capStr = [[NSString alloc] initWithData:capData encoding:NSISOLatin1StringEncoding];
            NSArray<NSNumber *> *codes = NDParseVCP60FromCapabilitiesString(capStr);
            if (codes.count > 0) {
                sCapsCache[uuidKey] = codes;
                return codes;
            }
        }
        return @[];
    } @finally {
        [NDDDCLock() unlock];
    }
}

// MARK: - Display UUID Helpers

NSString * _Nullable NDGetDisplayUUIDString(CGDirectDisplayID displayID) {
    CFUUIDRef uuidRef = CGDisplayCreateUUIDFromDisplayID(displayID);
    if (!uuidRef) return nil;
    CFStringRef strRef = CFUUIDCreateString(kCFAllocatorDefault, uuidRef);
    CFRelease(uuidRef);
    if (!strRef) return nil;
    return (__bridge_transfer NSString *)strRef;
}

CGDirectDisplayID NDGetDisplayIDFromUUIDString(NSString *uuidString) {
    if (!uuidString || uuidString.length == 0) return kCGNullDirectDisplay;
    CFUUIDRef uuidRef = CFUUIDCreateFromString(kCFAllocatorDefault, (__bridge CFStringRef)uuidString);
    if (!uuidRef) return kCGNullDirectDisplay;
    CGDirectDisplayID did = CGDisplayGetDisplayIDFromUUID(uuidRef);
    CFRelease(uuidRef);
    return did;
}

NSString * _Nullable NDGetDisplayProductName(CGDirectDisplayID displayID) {
    io_service_t svc = NDCopyIOMFBServiceForDisplay(displayID);
    if (svc == IO_OBJECT_NULL) return nil;

    NSString *productName = nil;
    CFTypeRef attrsRef = IORegistryEntryCreateCFProperty(svc, CFSTR("DisplayAttributes"), kCFAllocatorDefault, 0);
    if (attrsRef && CFGetTypeID(attrsRef) == CFDictionaryGetTypeID()) {
        NSDictionary *attrs = (__bridge NSDictionary *)attrsRef;
        NSDictionary *prod = attrs[@"ProductAttributes"];
        if ([prod isKindOfClass:[NSDictionary class]]) {
            NSString *raw = prod[@"ProductName"];
            if ([raw isKindOfClass:[NSString class]] && raw.length > 0) {
                productName = [raw copy];
            }
        }
    }
    if (attrsRef) CFRelease(attrsRef);
    IOObjectRelease(svc);
    return productName;
}

// MARK: - Virtual Display Implementation (Supports SDR & HDR PQ Virtual Screens)

@implementation NDVirtualModeSpec
- (instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height refreshRate:(double)refreshRate {
    self = [super init];
    if (self) {
        _width = width;
        _height = height;
        _refreshRate = refreshRate;
    }
    return self;
}
@end

@implementation NDVirtualDisplayHandle {
    id<NDCGVirtualDisplayProto> _Nullable _virtualDisplay;
}

+ (BOOL)isSupportedOnCurrentSystem {
    return NSClassFromString(@"CGVirtualDisplay") != nil &&
           NSClassFromString(@"CGVirtualDisplayDescriptor") != nil &&
           NSClassFromString(@"CGVirtualDisplaySettings") != nil &&
           NSClassFromString(@"CGVirtualDisplayMode") != nil;
}

- (nullable instancetype)initWithName:(NSString *)name
                             vendorID:(uint32_t)vendorID
                            productID:(uint32_t)productID
                            serialNum:(uint32_t)serialNum
                        maxPixelsWide:(uint32_t)maxPixelsWide
                        maxPixelsHigh:(uint32_t)maxPixelsHigh
                    sizeInMillimeters:(CGSize)sizeMM
                                hiDPI:(BOOL)hiDPI
                                  hdr:(BOOL)hdr
                                modes:(NSArray<NDVirtualModeSpec *> *)modes {
    self = [super init];
    if (!self) return nil;

    if (![NDVirtualDisplayHandle isSupportedOnCurrentSystem]) {
        return nil;
    }

    Class descCls = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class vdCls   = NSClassFromString(@"CGVirtualDisplay");

    id<NDCGVirtualDisplayDescriptorProto> desc = [(id<NDCGVirtualDisplayDescriptorProto>)[descCls alloc] init];
    [desc setDispatchQueue:dispatch_get_main_queue()];
    [desc setName:name];
    [desc setVendorID:vendorID];
    [desc setProductID:productID];
    [desc setSerialNum:serialNum];
    [desc setMaxPixelsWide:maxPixelsWide];
    [desc setMaxPixelsHigh:maxPixelsHigh];
    [desc setSizeInMillimeters:sizeMM];

    if (hdr) {
        // BT.2020 wide-gamut primaries for HDR virtual screen
        [desc setRedPrimary:CGPointMake(0.708, 0.292)];
        [desc setGreenPrimary:CGPointMake(0.170, 0.797)];
        [desc setBluePrimary:CGPointMake(0.131, 0.046)];
        [desc setWhitePoint:CGPointMake(0.3127, 0.3290)];
    } else {
        // Display P3 primaries
        [desc setRedPrimary:CGPointMake(0.680, 0.320)];
        [desc setGreenPrimary:CGPointMake(0.265, 0.690)];
        [desc setBluePrimary:CGPointMake(0.150, 0.060)];
        [desc setWhitePoint:CGPointMake(0.3127, 0.3290)];
    }

    id<NDCGVirtualDisplayProto> vd = [(id<NDCGVirtualDisplayProto>)[vdCls alloc] initWithDescriptor:desc];
    if (!vd) {
        return nil;
    }

    _virtualDisplay = vd;
    _displayName = [name copy];
    _isHiDPI = hiDPI;
    _isHDR = hdr;

    if (![self updateModes:modes hiDPI:hiDPI hdr:hdr rotation:0]) {
        _virtualDisplay = nil;
        return nil;
    }

    _displayID = [_virtualDisplay displayID];
    if (_displayID == kCGNullDirectDisplay || _displayID == 0) {
        _virtualDisplay = nil;
        return nil;
    }

    if (hdr) {
        NDSetSystemHDREnabled(_displayID, YES);
    }

    return self;
}

- (BOOL)updateModes:(NSArray<NDVirtualModeSpec *> *)modes hiDPI:(BOOL)hiDPI hdr:(BOOL)hdr rotation:(uint32_t)rotation {
    if (!_virtualDisplay) return NO;

    Class modeCls = NSClassFromString(@"CGVirtualDisplayMode");
    Class settingsCls = NSClassFromString(@"CGVirtualDisplaySettings");
    if (!modeCls || !settingsCls) return NO;

    BOOL supportsTransferFn = [modeCls instancesRespondToSelector:@selector(initWithWidth:height:refreshRate:transferFunction:)];

    NSMutableArray *cgModes = [NSMutableArray arrayWithCapacity:modes.count];
    for (NDVirtualModeSpec *spec in modes) {
        if (spec.width < 320 || spec.height < 240) continue;
        double rate = (spec.refreshRate > 0 ? spec.refreshRate : 60.0);
        id<NDCGVirtualDisplayModeProto> m = nil;
        if (hdr && supportsTransferFn) {
            // transferFunction = 2 signals ST.2084 PQ (HDR10) in CDVirtualDisplayModeEOTF
            m = [(id<NDCGVirtualDisplayModeProto>)[modeCls alloc]
                 initWithWidth:spec.width
                 height:spec.height
                 refreshRate:rate
                 transferFunction:2];
        }
        if (!m) {
            m = [(id<NDCGVirtualDisplayModeProto>)[modeCls alloc]
                 initWithWidth:spec.width
                 height:spec.height
                 refreshRate:rate];
        }
        if (m) {
            [cgModes addObject:m];
        }
    }
    if (cgModes.count == 0) return NO;

    id<NDCGVirtualDisplaySettingsProto> settings = [(id<NDCGVirtualDisplaySettingsProto>)[settingsCls alloc] init];
    [settings setHiDPI:(hiDPI ? 1 : 0)];
    [settings setRotation:rotation];
    if ([settings respondsToSelector:@selector(setIsReference:)]) {
        [settings setIsReference:hdr];
    }
    [settings setModes:cgModes];

    BOOL ok = [_virtualDisplay applySettings:settings];
    if (ok) {
        _isHiDPI = hiDPI;
        _isHDR = hdr;
        _displayID = [_virtualDisplay displayID];
    }
    return ok;
}

- (void)invalidate {
    _virtualDisplay = nil;
    _displayID = kCGNullDirectDisplay;
}

- (void)dealloc {
    _virtualDisplay = nil;
}

@end

// MARK: - Zero-Driver DP/HDMI Software Digital Audio Volume (CoreAudio CATapDescription + Private Aggregate IOProc)

typedef struct {
    _Atomic float targetGain;
    float currentGain;
} NDAudioTapProcContext;

static OSStatus NDSoftwareVolumeIOProc(
    AudioObjectID inDevice,
    const AudioTimeStamp *inNow,
    const AudioBufferList * _Nullable inInputData,
    const AudioTimeStamp * _Nullable inInputTime,
    AudioBufferList * _Nullable outOutputData,
    const AudioTimeStamp * _Nullable inOutputTime,
    void * _Nullable inClientData
) {
    if (!outOutputData || !inClientData) return noErr;
    NDAudioTapProcContext *ctx = (NDAudioTapProcContext *)inClientData;
    const float target = atomic_load_explicit(&ctx->targetGain, memory_order_relaxed);
    float cur = ctx->currentGain;

    const UInt32 outBufCount = outOutputData->mNumberBuffers;
    const UInt32 inBufCount  = inInputData ? inInputData->mNumberBuffers : 0;

    if (inBufCount == 0 || (target <= 0.00001f && cur <= 0.00001f)) {
        for (UInt32 b = 0; b < outBufCount; b++) {
            if (outOutputData->mBuffers[b].mData && outOutputData->mBuffers[b].mDataByteSize > 0) {
                memset(outOutputData->mBuffers[b].mData, 0, outOutputData->mBuffers[b].mDataByteSize);
            }
        }
        ctx->currentGain = target;
        return noErr;
    }

    if (inBufCount == outBufCount) {
        float endGain = cur;
        for (UInt32 b = 0; b < outBufCount; b++) {
            float *outPtr = (float *)outOutputData->mBuffers[b].mData;
            const float *inPtr = (const float *)inInputData->mBuffers[b].mData;
            UInt32 outFloats = outOutputData->mBuffers[b].mDataByteSize / sizeof(float);
            UInt32 inFloats  = inInputData->mBuffers[b].mDataByteSize / sizeof(float);
            if (!outPtr || outFloats == 0) continue;
            if (!inPtr || inFloats == 0) {
                memset(outPtr, 0, outOutputData->mBuffers[b].mDataByteSize);
                continue;
            }
            UInt32 count = (outFloats < inFloats) ? outFloats : inFloats;
            UInt32 ch = outOutputData->mBuffers[b].mNumberChannels;
            if (ch == 0) ch = 1;
            float g = cur;
            for (UInt32 i = 0; i < count; i++) {
                if ((i % ch) == 0) {
                    g += (target - g) * 0.008f;
                }
                outPtr[i] = inPtr[i] * g;
            }
            if (outFloats > count) {
                memset(outPtr + count, 0, (outFloats - count) * sizeof(float));
            }
            endGain = g;
        }
        ctx->currentGain = (fabsf(target - endGain) < 0.0005f) ? target : endGain;
        return noErr;
    }

    if (inBufCount == 1 && inInputData->mBuffers[0].mNumberChannels >= 2 && outBufCount >= 2) {
        const float *inPtr = (const float *)inInputData->mBuffers[0].mData;
        UInt32 inCh = inInputData->mBuffers[0].mNumberChannels;
        UInt32 inFrames = (inInputData->mBuffers[0].mDataByteSize / sizeof(float)) / inCh;
        float *outL = (float *)outOutputData->mBuffers[0].mData;
        float *outR = (float *)outOutputData->mBuffers[1].mData;
        UInt32 outFrames = outOutputData->mBuffers[0].mDataByteSize / sizeof(float);
        UInt32 frames = (outFrames < inFrames) ? outFrames : inFrames;
        float g = cur;
        for (UInt32 f = 0; f < frames; f++) {
            g += (target - g) * 0.008f;
            if (outL) outL[f] = inPtr[f * inCh] * g;
            if (outR) outR[f] = inPtr[f * inCh + 1] * g;
        }
        ctx->currentGain = (fabsf(target - g) < 0.0005f) ? target : g;
        return noErr;
    }

    if (inBufCount >= 2 && outBufCount == 1 && outOutputData->mBuffers[0].mNumberChannels >= 2) {
        const float *inL = (const float *)inInputData->mBuffers[0].mData;
        const float *inR = (const float *)inInputData->mBuffers[1].mData;
        UInt32 inFrames = inInputData->mBuffers[0].mDataByteSize / sizeof(float);
        float *outPtr = (float *)outOutputData->mBuffers[0].mData;
        UInt32 outCh = outOutputData->mBuffers[0].mNumberChannels;
        UInt32 outFrames = (outOutputData->mBuffers[0].mDataByteSize / sizeof(float)) / outCh;
        UInt32 frames = (outFrames < inFrames) ? outFrames : inFrames;
        float g = cur;
        for (UInt32 f = 0; f < frames; f++) {
            g += (target - g) * 0.008f;
            outPtr[f * outCh]     = (inL ? inL[f] : 0.0f) * g;
            outPtr[f * outCh + 1] = (inR ? inR[f] : 0.0f) * g;
            for (UInt32 c = 2; c < outCh; c++) outPtr[f * outCh + c] = 0.0f;
        }
        ctx->currentGain = (fabsf(target - g) < 0.0005f) ? target : g;
        return noErr;
    }

    return noErr;
}

@interface NDAudioTapSession : NSObject
@property (nonatomic, copy) NSString *targetDeviceUID;
@property (nonatomic, assign) AudioObjectID targetDeviceID;
@property (nonatomic, assign) AudioObjectID tapObjectID;
@property (nonatomic, assign) AudioObjectID aggregateDeviceID;
@property (nonatomic, assign) AudioDeviceIOProcID _Nullable ioProcID;
@property (nonatomic, assign) NDAudioTapProcContext * _Nullable ctx;
- (void)teardown;
@end

@implementation NDAudioTapSession

- (instancetype)init {
    self = [super init];
    if (self) {
        _ctx = (NDAudioTapProcContext *)calloc(1, sizeof(NDAudioTapProcContext));
        if (_ctx) {
            atomic_init(&_ctx->targetGain, 1.0f);
            _ctx->currentGain = 1.0f;
        }
    }
    return self;
}

- (void)teardown {
    if (_aggregateDeviceID != kAudioObjectUnknown) {
        if (_ioProcID != NULL) {
            AudioDeviceStop(_aggregateDeviceID, _ioProcID);
            AudioDeviceDestroyIOProcID(_aggregateDeviceID, _ioProcID);
            _ioProcID = NULL;
        }
        AudioHardwareDestroyAggregateDevice(_aggregateDeviceID);
        _aggregateDeviceID = kAudioObjectUnknown;
    }
    if (_tapObjectID != kAudioObjectUnknown) {
        if (@available(macOS 14.2, *)) {
            AudioHardwareDestroyProcessTap(_tapObjectID);
        }
        _tapObjectID = kAudioObjectUnknown;
    }
    if (_ctx != NULL) {
        free(_ctx);
        _ctx = NULL;
    }
}

- (void)dealloc {
    [self teardown];
}

@end

static NSLock *NDAudioTapLock(void) {
    static NSLock *sLock = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sLock = [[NSLock alloc] init];
    });
    return sLock;
}

static NSMutableDictionary<NSNumber *, NDAudioTapSession *> *NDAudioTapSessions(void) {
    static NSMutableDictionary<NSNumber *, NDAudioTapSession *> *sDict = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sDict = [NSMutableDictionary dictionary];
    });
    return sDict;
}

static UInt32 NDGetOutputChannelCount(AudioDeviceID devID) {
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyStreamConfiguration,
        kAudioDevicePropertyScopeOutput,
        kAudioObjectPropertyElementMain
    };
    UInt32 propSize = 0;
    if (AudioObjectGetPropertyDataSize(devID, &addr, 0, NULL, &propSize) != noErr || propSize < sizeof(AudioBufferList)) {
        return 0;
    }
    AudioBufferList *abl = (AudioBufferList *)malloc(propSize);
    if (!abl) return 0;
    UInt32 totalChannels = 0;
    if (AudioObjectGetPropertyData(devID, &addr, 0, NULL, &propSize, abl) == noErr) {
        for (UInt32 i = 0; i < abl->mNumberBuffers; i++) {
            totalChannels += abl->mBuffers[i].mNumberChannels;
        }
    }
    free(abl);
    return totalChannels;
}

static BOOL NDFindAudioDeviceForDisplay(
    CGDirectDisplayID displayID,
    AudioDeviceID * _Nullable outDeviceID,
    NSString * _Nullable * _Nullable outDeviceUID,
    NSString * _Nullable * _Nullable outDeviceName
) {
    if (CGDisplayIsBuiltin(displayID) || CGDisplayVendorNumber(displayID) == 0xF0F0) {
        return NO;
    }

    NSString *displayUUID = NDGetDisplayUUIDString(displayID);
    NSString *displayName = NDGetDisplayProductName(displayID);

    AudioObjectPropertyAddress listAddr = {
        kAudioHardwarePropertyDevices,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    UInt32 dataSize = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &listAddr, 0, NULL, &dataSize) != noErr || dataSize == 0) {
        return NO;
    }
    UInt32 count = dataSize / sizeof(AudioDeviceID);
    AudioDeviceID *devices = (AudioDeviceID *)malloc(dataSize);
    if (!devices) return NO;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &listAddr, 0, NULL, &dataSize, devices) != noErr) {
        free(devices);
        return NO;
    }

    AudioDeviceID matchedUUIDDev = kAudioObjectUnknown;
    NSString *matchedUUIDStr = nil;
    NSString *matchedUUIDName = nil;

    AudioDeviceID matchedNameDev = kAudioObjectUnknown;
    NSString *matchedNameStr = nil;
    NSString *matchedNameLabel = nil;

    for (UInt32 i = 0; i < count; i++) {
        AudioDeviceID dev = devices[i];
        if (NDGetOutputChannelCount(dev) == 0) continue;

        UInt32 transport = 0;
        UInt32 tSize = sizeof(transport);
        AudioObjectPropertyAddress trAddr = {
            kAudioDevicePropertyTransportType,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        AudioObjectGetPropertyData(dev, &trAddr, 0, NULL, &tSize, &transport);

        BOOL isDisplayTransport = (transport == kAudioDeviceTransportTypeDisplayPort ||
                                   transport == kAudioDeviceTransportTypeHDMI ||
                                   transport == kAudioDeviceTransportTypeThunderbolt);

        CFStringRef cfUID = NULL;
        UInt32 uSize = sizeof(cfUID);
        AudioObjectPropertyAddress uidAddr = {
            kAudioDevicePropertyDeviceUID,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        if (AudioObjectGetPropertyData(dev, &uidAddr, 0, NULL, &uSize, &cfUID) != noErr || !cfUID) {
            continue;
        }
        NSString *uid = (__bridge_transfer NSString *)cfUID;
        if ([uid isEqualToString:@"com.puson.novadisplay.virtualaudio"]) {
            continue;
        }

        CFStringRef cfName = NULL;
        UInt32 nSize = sizeof(cfName);
        AudioObjectPropertyAddress nameAddr = {
            kAudioObjectPropertyName,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        AudioObjectGetPropertyData(dev, &nameAddr, 0, NULL, &nSize, &cfName);
        NSString *name = cfName ? (__bridge_transfer NSString *)cfName : @"Display Audio";

        if (displayUUID.length > 0 && [uid rangeOfString:displayUUID options:NSCaseInsensitiveSearch].location != NSNotFound) {
            matchedUUIDDev = dev;
            matchedUUIDStr = uid;
            matchedUUIDName = name;
            break;
        }

        if (isDisplayTransport && displayName.length > 0 && [name isEqualToString:displayName]) {
            matchedNameDev = dev;
            matchedNameStr = uid;
            matchedNameLabel = name;
        }
    }

    free(devices);

    if (matchedUUIDDev != kAudioObjectUnknown) {
        if (outDeviceID) *outDeviceID = matchedUUIDDev;
        if (outDeviceUID) *outDeviceUID = matchedUUIDStr;
        if (outDeviceName) *outDeviceName = matchedUUIDName;
        return YES;
    }
    if (matchedNameDev != kAudioObjectUnknown) {
        if (outDeviceID) *outDeviceID = matchedNameDev;
        if (outDeviceUID) *outDeviceUID = matchedNameStr;
        if (outDeviceName) *outDeviceName = matchedNameLabel;
        return YES;
    }
    return NO;
}

BOOL NDHasDigitalAudioOutput(CGDirectDisplayID displayID) {
    if (@available(macOS 14.2, *)) {
        return NDFindAudioDeviceForDisplay(displayID, NULL, NULL, NULL);
    }
    return NO;
}

static AudioDeviceID NDFindVirtualAudioDriverDevice(void) {
    AudioObjectPropertyAddress xlatAddr = {
        kAudioHardwarePropertyTranslateUIDToDevice,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    CFStringRef targetUID = CFSTR("com.puson.novadisplay.virtualaudio");
    AudioDeviceID devID = kAudioObjectUnknown;
    UInt32 sz = sizeof(devID);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &xlatAddr, sizeof(targetUID), &targetUID, &sz, &devID) == noErr &&
        devID != kAudioObjectUnknown) {
        return devID;
    }
    return kAudioObjectUnknown;
}

static CGDirectDisplayID gVirtualBridgeDisplayID = kCGNullDirectDisplay;

BOOL NDIsDisplayDefaultAudioOutput(CGDirectDisplayID displayID) {
    AudioDeviceID dispDev = kAudioObjectUnknown;
    if (!NDFindAudioDeviceForDisplay(displayID, &dispDev, NULL, NULL) || dispDev == kAudioObjectUnknown) {
        return NO;
    }
    AudioDeviceID defDev = kAudioObjectUnknown;
    UInt32 sz = sizeof(defDev);
    AudioObjectPropertyAddress defAddr = {
        kAudioHardwarePropertyDefaultOutputDevice,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &defAddr, 0, NULL, &sz, &defDev) != noErr) {
        return NO;
    }
    if (defDev == dispDev) return YES;

    AudioDeviceID virtDev = NDFindVirtualAudioDriverDevice();
    if (virtDev != kAudioObjectUnknown && defDev == virtDev &&
        (gVirtualBridgeDisplayID == displayID || gVirtualBridgeDisplayID == kCGNullDirectDisplay)) {
        return YES;
    }
    return NO;
}

BOOL NDIsExternalDisplayDefaultAudioOutput(void) {
    AudioDeviceID defDev = kAudioObjectUnknown;
    UInt32 sz = sizeof(defDev);
    AudioObjectPropertyAddress defAddr = {
        kAudioHardwarePropertyDefaultOutputDevice,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &defAddr, 0, NULL, &sz, &defDev) != noErr ||
        defDev == kAudioObjectUnknown) {
        return NO;
    }

    // Fast path (~10us): Built-in speakers, 3.5mm jack, USB Audio DACs, AirPods/Bluetooth immediately return NO!
    UInt32 transport = 0;
    UInt32 tSize = sizeof(transport);
    AudioObjectPropertyAddress trAddr = {
        kAudioDevicePropertyTransportType,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    if (AudioObjectGetPropertyData(defDev, &trAddr, 0, NULL, &tSize, &transport) != noErr) {
        return NO;
    }
    if (transport != kAudioDeviceTransportTypeDisplayPort &&
        transport != kAudioDeviceTransportTypeHDMI &&
        transport != kAudioDeviceTransportTypeThunderbolt) {
        return NO;
    }

    uint32_t activeDisplays[16];
    uint32_t count = 0;
    if (CGGetActiveDisplayList(16, activeDisplays, &count) != kCGErrorSuccess || count == 0) {
        return NO;
    }
    for (uint32_t i = 0; i < count; i++) {
        CGDirectDisplayID d = activeDisplays[i];
        if (CGDisplayIsBuiltin(d)) continue;
        uint32_t vendor = CGDisplayVendorNumber(d);
        if (vendor == 0xF0F0 || vendor == 0x0610) continue; // Skip virtual displays & Apple Studio/Pro displays
        AudioDeviceID dispDev = kAudioObjectUnknown;
        if (NDFindAudioDeviceForDisplay(d, &dispDev, NULL, NULL) && dispDev == defDev) {
            return YES;
        }
    }
    return NO;
}

void NDRegisterAudioOutputChangeCallback(void (^callback)(void)) {
    if (!callback) return;
    static void (^sCallback)(void) = nil;
    static dispatch_once_t onceToken;
    sCallback = [callback copy];
    dispatch_once(&onceToken, ^{
        AudioObjectPropertyAddress defAddr = {
            kAudioHardwarePropertyDefaultOutputDevice,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &defAddr, dispatch_get_main_queue(), ^(UInt32 inNumberAddresses, const AudioObjectPropertyAddress *inAddresses) {
            if (sCallback) sCallback();
        });

        AudioObjectPropertyAddress listAddr = {
            kAudioHardwarePropertyDevices,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &listAddr, dispatch_get_main_queue(), ^(UInt32 inNumberAddresses, const AudioObjectPropertyAddress *inAddresses) {
            if (sCallback) sCallback();
        });
    });
}

static BOOL NDIsAudioDeviceAlive(AudioObjectID devID) {
    if (devID == kAudioObjectUnknown) return NO;
    UInt32 alive = 0;
    UInt32 sz = sizeof(alive);
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyDeviceIsAlive,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    if (AudioObjectGetPropertyData(devID, &addr, 0, NULL, &sz, &alive) != noErr) {
        return NO;
    }
    return (alive != 0);
}

BOOL NDSetSoftwareAudioVolume(CGDirectDisplayID displayID, float volume, BOOL muted) {
    if (@available(macOS 14.2, *)) {
        AudioDeviceID targetDevID = kAudioObjectUnknown;
        NSString *targetUID = nil;
        NSString *targetName = nil;
        if (!NDFindAudioDeviceForDisplay(displayID, &targetDevID, &targetUID, &targetName) || !targetUID) {
            return NO;
        }

        float clamped = fminf(1.0f, fmaxf(0.0f, volume));
        // Perceptual loudness curve: 0% -> 0.0, 100% -> 1.0, smooth power 2.2 curve in between
        float linearGain = (muted || clamped <= 0.002f) ? 0.0f : ((clamped >= 0.995f) ? 1.0f : powf(clamped, 2.2f));

        [NDAudioTapLock() lock];
        @try {
            NSNumber *key = @(displayID);
            NDAudioTapSession *existing = NDAudioTapSessions()[key];
            if (existing) {
                if ([existing.targetDeviceUID isEqualToString:targetUID] &&
                    existing.targetDeviceID == targetDevID &&
                    NDIsAudioDeviceAlive(existing.aggregateDeviceID) &&
                    existing.ctx != NULL) {
                    atomic_store_explicit(&existing.ctx->targetGain, linearGain, memory_order_relaxed);
                    return YES;
                } else {
                    [existing teardown];
                    [NDAudioTapSessions() removeObjectForKey:key];
                }
            }

            // If unmuted at 100% and no tap is active, native passthrough already gives 100% bit-exact volume!
            if (linearGain >= 0.999f && !muted) {
                return YES;
            }

            // Translate our own PID to CoreAudio Process ObjectID so we exclude NovaDisplay's own output from the tap
            pid_t ownPID = getpid();
            AudioObjectID ownProcObj = kAudioObjectUnknown;
            UInt32 procSz = sizeof(ownProcObj);
            AudioObjectPropertyAddress procAddr = {
                kAudioHardwarePropertyTranslatePIDToProcessObject,
                kAudioObjectPropertyScopeGlobal,
                kAudioObjectPropertyElementMain
            };
            AudioObjectGetPropertyData(kAudioObjectSystemObject, &procAddr, sizeof(ownPID), &ownPID, &procSz, &ownProcObj);

            NSArray<NSNumber *> *excluded = (ownProcObj != kAudioObjectUnknown) ? @[@(ownProcObj)] : @[];
            NSUUID *tapUUID = [NSUUID UUID];
            CATapDescription *tapDesc = [[CATapDescription alloc] initExcludingProcesses:excluded
                                                                            andDeviceUID:targetUID
                                                                              withStream:0];
            tapDesc.name = [NSString stringWithFormat:@"NovaDisplay Volume Tap (%@)", targetName ?: @"Display"];
            tapDesc.UUID = tapUUID;
            tapDesc.privateTap = YES;
            tapDesc.muteBehavior = CATapMutedWhenTapped;

            AudioObjectID tapID = kAudioObjectUnknown;
            OSStatus tapErr = AudioHardwareCreateProcessTap(tapDesc, &tapID);
            if (tapErr != noErr || tapID == kAudioObjectUnknown) {
                return NO;
            }

            NSString *actualTapUID = tapUUID.UUIDString;
            CFStringRef cfTapUID = NULL;
            UInt32 tapUIDSize = sizeof(cfTapUID);
            AudioObjectPropertyAddress tapUIDAddr = {
                kAudioTapPropertyUID,
                kAudioObjectPropertyScopeGlobal,
                kAudioObjectPropertyElementMain
            };
            if (AudioObjectGetPropertyData(tapID, &tapUIDAddr, 0, NULL, &tapUIDSize, &cfTapUID) == noErr && cfTapUID != NULL) {
                actualTapUID = (__bridge_transfer NSString *)cfTapUID;
            }

            NSString *aggUID = [NSString stringWithFormat:@"com.puson.novadisplay.voltap.%u.%@", displayID, tapUUID.UUIDString];
            NSDictionary *aggDesc = @{
                @kAudioAggregateDeviceNameKey: [NSString stringWithFormat:@"NovaDisplay Audio (%@)", targetName ?: @"Display"],
                @kAudioAggregateDeviceUIDKey: aggUID,
                @kAudioAggregateDeviceMainSubDeviceKey: targetUID,
                @kAudioAggregateDeviceClockDeviceKey: targetUID,
                @kAudioAggregateDeviceIsPrivateKey: @1,
                @kAudioAggregateDeviceIsStackedKey: @0,
                @kAudioAggregateDeviceSubDeviceListKey: @[
                    @{ @kAudioSubDeviceUIDKey: targetUID }
                ],
                @kAudioAggregateDeviceTapListKey: @[
                    @{
                        @kAudioSubTapUIDKey: actualTapUID,
                        @kAudioSubTapDriftCompensationKey: @1
                    }
                ]
            };

            AudioObjectID aggDevID = kAudioObjectUnknown;
            OSStatus aggErr = AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)aggDesc, &aggDevID);
            if (aggErr != noErr || aggDevID == kAudioObjectUnknown) {
                AudioHardwareDestroyProcessTap(tapID);
                return NO;
            }

            NDAudioTapSession *session = [[NDAudioTapSession alloc] init];
            session.targetDeviceUID = targetUID;
            session.targetDeviceID = targetDevID;
            session.tapObjectID = tapID;
            session.aggregateDeviceID = aggDevID;
            atomic_store_explicit(&session.ctx->targetGain, linearGain, memory_order_relaxed);
            session.ctx->currentGain = linearGain;

            AudioDeviceIOProcID procID = NULL;
            OSStatus ioErr = AudioDeviceCreateIOProcID(aggDevID, NDSoftwareVolumeIOProc, session.ctx, &procID);
            if (ioErr != noErr || procID == NULL) {
                [session teardown];
                return NO;
            }
            session.ioProcID = procID;

            OSStatus startErr = AudioDeviceStart(aggDevID, procID);
            if (startErr != noErr) {
                [session teardown];
                return NO;
            }

            NDAudioTapSessions()[key] = session;
            return YES;
        } @finally {
            [NDAudioTapLock() unlock];
        }
    }
    return NO;
}

void NDStopSoftwareAudioVolume(CGDirectDisplayID displayID) {
    [NDAudioTapLock() lock];
    @try {
        NSNumber *key = @(displayID);
        NDAudioTapSession *existing = NDAudioTapSessions()[key];
        if (existing) {
            [existing teardown];
            [NDAudioTapSessions() removeObjectForKey:key];
        }
    } @finally {
        [NDAudioTapLock() unlock];
    }
}

void NDStopAllSoftwareAudioVolumes(void) {
    [NDAudioTapLock() lock];
    @try {
        for (NDAudioTapSession *s in NDAudioTapSessions().allValues) {
            [s teardown];
        }
        [NDAudioTapSessions() removeAllObjects];
    } @finally {
        [NDAudioTapLock() unlock];
    }
}

// MARK: - NovaDisplayAudio.driver Virtual HAL Bridge (Zero Purple Indicator, Native macOS Volume & OSD)

#define kNovaBridgePort             49328
#define kNovaBridgeMagic            0x4E564441U
#define kNovaBridgeRingFrames       32768U
#define kNovaBridgeTargetFrames     1536U

typedef struct __attribute__((packed)) {
    uint32_t magic;
    uint32_t seq;
    uint32_t sampleRate;
    uint16_t frames;
    uint16_t flags;
} NDBridgePacketHeader;

static pthread_mutex_t          gBridgeMutex = PTHREAD_MUTEX_INITIALIZER;
static float                    gBridgeRing[kNovaBridgeRingFrames * 2];
static _Atomic uint64_t         gBridgeWriteFrames = 0;
static double                   gBridgeReadFramePos = 0.0;
static float                    gBridgeLastL = 0.0f;
static float                    gBridgeLastR = 0.0f;

static _Atomic uint32_t         gBridgeInSampleRate = 48000;
static _Atomic double           gBridgeOutSampleRate = 48000.0;
static _Atomic uint64_t         gBridgeLastPacketMach = 0;
static _Atomic bool             gBridgePhysRunning = false;
static _Atomic bool             gBridgeStartPending = false;
static _Atomic bool             gBridgeShutdownFlag = false;

static AudioDeviceID            gBridgePhysDeviceID = kAudioObjectUnknown;
static AudioDeviceIOProcID      gBridgePhysIOProcID = NULL;
static int                      gBridgeUDPSock = -1;
static pthread_t                gBridgeRecvThread;
static BOOL                     gBridgeThreadStarted = NO;
static dispatch_source_t        gBridgeWatchdogTimer = nil;

static AudioDeviceID            gObservedVirtDeviceID = kAudioObjectUnknown;
static AudioObjectID            gObservedVolControlID = kAudioObjectUnknown;
static AudioObjectID            gObservedMuteControlID = kAudioObjectUnknown;
static void (^gVirtVolCallback)(float volume, BOOL muted) = nil;

static OSStatus NDVirtualBridgeOutIOProc(
    AudioObjectID inDevice,
    const AudioTimeStamp *inNow,
    const AudioBufferList * _Nullable inInputData,
    const AudioTimeStamp * _Nullable inInputTime,
    AudioBufferList * _Nullable outOutputData,
    const AudioTimeStamp * _Nullable inOutputTime,
    void * _Nullable inClientData
) {
    (void)inDevice; (void)inNow; (void)inInputData; (void)inInputTime; (void)inOutputTime; (void)inClientData;
    if (!outOutputData || outOutputData->mNumberBuffers == 0) return noErr;

    const UInt32 bufCount = outOutputData->mNumberBuffers;
    UInt32 outFrames = 0;
    if (bufCount == 1) {
        UInt32 ch = outOutputData->mBuffers[0].mNumberChannels;
        if (ch == 0) ch = 2;
        outFrames = (outOutputData->mBuffers[0].mDataByteSize / sizeof(float)) / ch;
    } else {
        outFrames = outOutputData->mBuffers[0].mDataByteSize / sizeof(float);
    }
    if (outFrames == 0) return noErr;

    uint64_t w = atomic_load_explicit(&gBridgeWriteFrames, memory_order_acquire);
    double r = gBridgeReadFramePos;
    double avail = (double)w - r;

    if (avail < 4.0) {
        // Smooth 64-frame micro fade-out to zero so stopping audio never clicks
        for (UInt32 f = 0; f < outFrames; f++) {
            gBridgeLastL *= 0.90f;
            gBridgeLastR *= 0.90f;
            if (fabsf(gBridgeLastL) < 1e-6f) gBridgeLastL = 0.0f;
            if (fabsf(gBridgeLastR) < 1e-6f) gBridgeLastR = 0.0f;
            if (bufCount == 1) {
                float *dst = (float *)outOutputData->mBuffers[0].mData;
                UInt32 ch = outOutputData->mBuffers[0].mNumberChannels;
                if (dst && ch >= 2) {
                    dst[f * ch]     = gBridgeLastL;
                    dst[f * ch + 1] = gBridgeLastR;
                    for (UInt32 c = 2; c < ch; c++) dst[f * ch + c] = 0.0f;
                }
            } else {
                float *dstL = (float *)outOutputData->mBuffers[0].mData;
                float *dstR = (bufCount > 1) ? (float *)outOutputData->mBuffers[1].mData : NULL;
                if (dstL) dstL[f] = gBridgeLastL;
                if (dstR) dstR[f] = gBridgeLastR;
            }
        }
        gBridgeReadFramePos = (double)w;
        return noErr;
    }

    if (avail > 8192.0 || avail < 0.0) {
        r = (w > kNovaBridgeTargetFrames) ? (double)(w - kNovaBridgeTargetFrames) : 0.0;
        avail = (double)w - r;
    }

    double inSR = (double)atomic_load_explicit(&gBridgeInSampleRate, memory_order_relaxed);
    double outSR = atomic_load_explicit(&gBridgeOutSampleRate, memory_order_relaxed);
    double baseRatio = (inSR > 8000.0 && outSR > 8000.0) ? (inSR / outSR) : 1.0;
    double err = avail - (double)kNovaBridgeTargetFrames;
    double trim = fmin(0.0015, fmax(-0.0015, err * 0.0000015));
    double step = baseRatio * (1.0 + trim);

    for (UInt32 f = 0; f < outFrames; f++) {
        if (r + 1.0 >= (double)w) {
            r = (double)(w > 1 ? w - 1 : 0);
        }
        uint64_t idx0 = (uint64_t)r;
        float frac = (float)(r - (double)idx0);
        uint32_t p0 = (uint32_t)(idx0 & (kNovaBridgeRingFrames - 1)) * 2;
        uint32_t p1 = (uint32_t)((idx0 + 1) & (kNovaBridgeRingFrames - 1)) * 2;

        float sL = gBridgeRing[p0]     * (1.0f - frac) + gBridgeRing[p1]     * frac;
        float sR = gBridgeRing[p0 + 1] * (1.0f - frac) + gBridgeRing[p1 + 1] * frac;
        gBridgeLastL = sL;
        gBridgeLastR = sR;

        if (bufCount == 1) {
            float *dst = (float *)outOutputData->mBuffers[0].mData;
            UInt32 ch = outOutputData->mBuffers[0].mNumberChannels;
            if (dst && ch >= 2) {
                dst[f * ch]     = sL;
                dst[f * ch + 1] = sR;
                for (UInt32 c = 2; c < ch; c++) dst[f * ch + c] = 0.0f;
            }
        } else {
            float *dstL = (float *)outOutputData->mBuffers[0].mData;
            float *dstR = (bufCount > 1) ? (float *)outOutputData->mBuffers[1].mData : NULL;
            if (dstL) dstL[f] = sL;
            if (dstR) dstR[f] = sR;
        }
        r += step;
    }

    gBridgeReadFramePos = r;
    return noErr;
}

static void NDStartPhysicalBridgeOutputIfNeeded(void) {
    pthread_mutex_lock(&gBridgeMutex);
    if (atomic_load_explicit(&gDisplaySleepSuspended, memory_order_relaxed)) {
        atomic_store_explicit(&gBridgeStartPending, false, memory_order_release);
        pthread_mutex_unlock(&gBridgeMutex);
        return;
    }
    AudioDeviceID physDev = gBridgePhysDeviceID;
    if (physDev != kAudioObjectUnknown && NDIsAudioDeviceAlive(physDev)) {
        if (gBridgePhysIOProcID == NULL) {
            Float64 sr = 48000.0;
            UInt32 srSz = sizeof(sr);
            AudioObjectPropertyAddress srAddr = {
                kAudioDevicePropertyNominalSampleRate,
                kAudioObjectPropertyScopeGlobal,
                kAudioObjectPropertyElementMain
            };
            if (AudioObjectGetPropertyData(physDev, &srAddr, 0, NULL, &srSz, &sr) == noErr && sr > 8000.0) {
                atomic_store_explicit(&gBridgeOutSampleRate, sr, memory_order_relaxed);
            }
            AudioDeviceCreateIOProcID(physDev, NDVirtualBridgeOutIOProc, NULL, &gBridgePhysIOProcID);
        }
        if (gBridgePhysIOProcID != NULL && !atomic_load_explicit(&gBridgePhysRunning, memory_order_relaxed)) {
            uint64_t w = atomic_load_explicit(&gBridgeWriteFrames, memory_order_acquire);
            gBridgeReadFramePos = (w > kNovaBridgeTargetFrames) ? (double)(w - kNovaBridgeTargetFrames) : 0.0;
            if (AudioDeviceStart(physDev, gBridgePhysIOProcID) == noErr) {
                atomic_store_explicit(&gBridgePhysRunning, true, memory_order_release);
            }
        }
    }
    atomic_store_explicit(&gBridgeStartPending, false, memory_order_release);
    pthread_mutex_unlock(&gBridgeMutex);
}

static void NDStopPhysicalBridgeOutputLocked(BOOL destroyProc) {
    if (gBridgePhysDeviceID != kAudioObjectUnknown && gBridgePhysIOProcID != NULL) {
        if (atomic_load_explicit(&gBridgePhysRunning, memory_order_relaxed)) {
            AudioDeviceStop(gBridgePhysDeviceID, gBridgePhysIOProcID);
            atomic_store_explicit(&gBridgePhysRunning, false, memory_order_release);
        }
        if (destroyProc) {
            AudioDeviceDestroyIOProcID(gBridgePhysDeviceID, gBridgePhysIOProcID);
            gBridgePhysIOProcID = NULL;
        }
    }
}

static void *NDBridgeReceiverThreadMain(void *arg) {
    (void)arg;
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);

    uint8_t buf[8192];
    while (!atomic_load_explicit(&gBridgeShutdownFlag, memory_order_relaxed)) {
        int sock = gBridgeUDPSock;
        if (sock < 0) break;

        ssize_t n = recvfrom(sock, buf, sizeof(buf), 0, NULL, NULL);
        if (n < (ssize_t)sizeof(NDBridgePacketHeader)) {
            if (n < 0 && !atomic_load_explicit(&gBridgeShutdownFlag, memory_order_relaxed)) {
                usleep(10000);
            }
            continue;
        }

        const NDBridgePacketHeader *hdr = (const NDBridgePacketHeader *)buf;
        if (hdr->magic != kNovaBridgeMagic || hdr->frames == 0 || hdr->frames > 1024) {
            continue;
        }
        size_t expectedBytes = sizeof(NDBridgePacketHeader) + (size_t)hdr->frames * 2 * sizeof(float);
        if ((size_t)n < expectedBytes) continue;

        if (hdr->sampleRate >= 16000 && hdr->sampleRate <= 192000) {
            atomic_store_explicit(&gBridgeInSampleRate, hdr->sampleRate, memory_order_relaxed);
        }

        const float *pcm = (const float *)(buf + sizeof(NDBridgePacketHeader));
        BOOL hasAudibleSignal = NO;
        const uint32_t totalSamples = (uint32_t)hdr->frames * 2U;
        for (uint32_t s = 0; s < totalSamples; s++) {
            if (fabsf(pcm[s]) > 1.5e-5f) {
                hasAudibleSignal = YES;
                break;
            }
        }

        uint64_t w = atomic_load_explicit(&gBridgeWriteFrames, memory_order_relaxed);
        for (uint16_t f = 0; f < hdr->frames; f++) {
            uint32_t dstIdx = (uint32_t)((w + f) & (kNovaBridgeRingFrames - 1)) * 2;
            gBridgeRing[dstIdx]     = pcm[f * 2];
            gBridgeRing[dstIdx + 1] = pcm[f * 2 + 1];
        }
        uint64_t nextW = w + hdr->frames;
        atomic_store_explicit(&gBridgeWriteFrames, nextW, memory_order_release);

        if (hasAudibleSignal && !atomic_load_explicit(&gDisplaySleepSuspended, memory_order_relaxed)) {
            atomic_store_explicit(&gBridgeLastPacketMach, mach_absolute_time(), memory_order_relaxed);
            if (!atomic_load_explicit(&gBridgePhysRunning, memory_order_acquire) &&
                !atomic_exchange_explicit(&gBridgeStartPending, true, memory_order_acq_rel)) {
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
                    NDStartPhysicalBridgeOutputIfNeeded();
                });
            }
        }
    }
    return NULL;
}

static void NDEnsureBridgeReceiverRunningLocked(void) {
    if (gBridgeThreadStarted && gBridgeUDPSock >= 0) return;

    atomic_store_explicit(&gBridgeShutdownFlag, false, memory_order_relaxed);
    int sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (sock < 0) return;

    int yes = 1;
    setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    int rcvBuf = 262144;
    setsockopt(sock, SOL_SOCKET, SO_RCVBUF, &rcvBuf, sizeof(rcvBuf));

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_len = sizeof(addr);
    addr.sin_family = AF_INET;
    addr.sin_port = htons(kNovaBridgePort);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

    BOOL bound = NO;
    for (int attempt = 0; attempt < 10; attempt++) {
        if (bind(sock, (const struct sockaddr *)&addr, sizeof(addr)) == 0) {
            bound = YES;
            break;
        }
        usleep(50000);
    }
    if (!bound) {
        close(sock);
        return;
    }

    gBridgeUDPSock = sock;
    if (pthread_create(&gBridgeRecvThread, NULL, NDBridgeReceiverThreadMain, NULL) == 0) {
        pthread_detach(gBridgeRecvThread);
        gBridgeThreadStarted = YES;
    }

    if (!gBridgeWatchdogTimer) {
        mach_timebase_info_data_t tb = { 1, 1 };
        mach_timebase_info(&tb);
        double ticksToSec = ((double)tb.numer / (double)tb.denom) * 1e-9;

        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), NSEC_PER_SEC, NSEC_PER_SEC / 5);
        dispatch_source_set_event_handler(timer, ^{
            if (!atomic_load_explicit(&gBridgePhysRunning, memory_order_relaxed)) return;
            uint64_t lastMach = atomic_load_explicit(&gBridgeLastPacketMach, memory_order_relaxed);
            uint64_t nowMach = mach_absolute_time();
            if (nowMach > lastMach && ((double)(nowMach - lastMach) * ticksToSec) > 2.2) {
                pthread_mutex_lock(&gBridgeMutex);
                NDStopPhysicalBridgeOutputLocked(NO);
                pthread_mutex_unlock(&gBridgeMutex);
            }
        });
        dispatch_resume(timer);
        gBridgeWatchdogTimer = timer;
    }
}

static BOOL NDFindVirtualDriverControls(AudioDeviceID virtDev, AudioObjectID * _Nullable outVolCtrl, AudioObjectID * _Nullable outMuteCtrl) {
    if (outVolCtrl) *outVolCtrl = kAudioObjectUnknown;
    if (outMuteCtrl) *outMuteCtrl = kAudioObjectUnknown;
    if (virtDev == kAudioObjectUnknown) return NO;

    AudioObjectPropertyAddress ctrlListAddr = {
        kAudioObjectPropertyControlList,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    UInt32 sz = 0;
    if (AudioObjectGetPropertyDataSize(virtDev, &ctrlListAddr, 0, NULL, &sz) != noErr || sz == 0) {
        return NO;
    }
    UInt32 count = sz / sizeof(AudioObjectID);
    AudioObjectID ctrls[16];
    if (count > 16) count = 16;
    sz = count * sizeof(AudioObjectID);
    if (AudioObjectGetPropertyData(virtDev, &ctrlListAddr, 0, NULL, &sz, ctrls) != noErr) {
        return NO;
    }

    for (UInt32 i = 0; i < count; i++) {
        AudioClassID clsID = 0;
        UInt32 cSz = sizeof(clsID);
        AudioObjectPropertyAddress clsAddr = {
            kAudioObjectPropertyClass,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        if (AudioObjectGetPropertyData(ctrls[i], &clsAddr, 0, NULL, &cSz, &clsID) == noErr) {
            if (clsID == kAudioVolumeControlClassID && outVolCtrl) {
                *outVolCtrl = ctrls[i];
            } else if (clsID == kAudioMuteControlClassID && outMuteCtrl) {
                *outMuteCtrl = ctrls[i];
            }
        }
    }
    return YES;
}

BOOL NDIsVirtualAudioDriverInstalled(void) {
    return (NDFindVirtualAudioDriverDevice() != kAudioObjectUnknown);
}

BOOL NDGetVirtualAudioVolume(float *outVolume, BOOL *outMuted) {
    AudioDeviceID virtDev = NDFindVirtualAudioDriverDevice();
    if (virtDev == kAudioObjectUnknown) return NO;

    AudioObjectID volCtrl = kAudioObjectUnknown;
    AudioObjectID muteCtrl = kAudioObjectUnknown;
    NDFindVirtualDriverControls(virtDev, &volCtrl, &muteCtrl);

    if (outVolume) {
        Float32 v = 0.65f;
        UInt32 sz = sizeof(v);
        AudioObjectPropertyAddress addr = {
            kAudioLevelControlPropertyScalarValue,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        if (volCtrl != kAudioObjectUnknown && AudioObjectGetPropertyData(volCtrl, &addr, 0, NULL, &sz, &v) == noErr) {
            *outVolume = fminf(1.0f, fmaxf(0.0f, v));
        } else {
            return NO;
        }
    }
    if (outMuted) {
        UInt32 m = 0;
        UInt32 sz = sizeof(m);
        AudioObjectPropertyAddress addr = {
            kAudioBooleanControlPropertyValue,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        if (muteCtrl != kAudioObjectUnknown && AudioObjectGetPropertyData(muteCtrl, &addr, 0, NULL, &sz, &m) == noErr) {
            *outMuted = (m != 0);
        } else {
            *outMuted = NO;
        }
    }
    return YES;
}

BOOL NDSetVirtualAudioVolume(float volume, BOOL muted) {
    AudioDeviceID virtDev = NDFindVirtualAudioDriverDevice();
    if (virtDev == kAudioObjectUnknown) return NO;

    AudioObjectID volCtrl = kAudioObjectUnknown;
    AudioObjectID muteCtrl = kAudioObjectUnknown;
    NDFindVirtualDriverControls(virtDev, &volCtrl, &muteCtrl);
    if (volCtrl == kAudioObjectUnknown) return NO;

    Float32 v = fminf(1.0f, fmaxf(0.0f, volume));
    AudioObjectPropertyAddress volAddr = {
        kAudioLevelControlPropertyScalarValue,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    OSStatus err1 = AudioObjectSetPropertyData(volCtrl, &volAddr, 0, NULL, sizeof(v), &v);

    if (muteCtrl != kAudioObjectUnknown) {
        UInt32 m = muted ? 1U : 0U;
        AudioObjectPropertyAddress muteAddr = {
            kAudioBooleanControlPropertyValue,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        AudioObjectSetPropertyData(muteCtrl, &muteAddr, 0, NULL, sizeof(m), &m);
    }
    return (err1 == noErr);
}

static void NDAttachVirtualControlListenersIfNeeded(AudioDeviceID virtDev) {
    if (virtDev == kAudioObjectUnknown || virtDev == gObservedVirtDeviceID) return;

    AudioObjectID volCtrl = kAudioObjectUnknown;
    AudioObjectID muteCtrl = kAudioObjectUnknown;
    NDFindVirtualDriverControls(virtDev, &volCtrl, &muteCtrl);
    if (volCtrl == kAudioObjectUnknown) return;

    gObservedVirtDeviceID = virtDev;
    gObservedVolControlID = volCtrl;
    gObservedMuteControlID = muteCtrl;

    AudioObjectPropertyAddress volAddr = {
        kAudioLevelControlPropertyScalarValue,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    AudioObjectAddPropertyListenerBlock(volCtrl, &volAddr, dispatch_get_main_queue(), ^(UInt32 inNumberAddresses, const AudioObjectPropertyAddress *inAddresses) {
        if (!gVirtVolCallback) return;
        float v = 0.65f; BOOL m = NO;
        if (NDGetVirtualAudioVolume(&v, &m)) {
            gVirtVolCallback(v, m);
        }
    });

    if (muteCtrl != kAudioObjectUnknown) {
        AudioObjectPropertyAddress muteAddr = {
            kAudioBooleanControlPropertyValue,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        AudioObjectAddPropertyListenerBlock(muteCtrl, &muteAddr, dispatch_get_main_queue(), ^(UInt32 inNumberAddresses, const AudioObjectPropertyAddress *inAddresses) {
            if (!gVirtVolCallback) return;
            float v = 0.65f; BOOL m = NO;
            if (NDGetVirtualAudioVolume(&v, &m)) {
                gVirtVolCallback(v, m);
            }
        });
    }
}

void NDRegisterVirtualAudioVolumeChangeCallback(void (^callback)(float volume, BOOL muted)) {
    gVirtVolCallback = [callback copy];
    AudioDeviceID virtDev = NDFindVirtualAudioDriverDevice();
    if (virtDev != kAudioObjectUnknown) {
        NDAttachVirtualControlListenersIfNeeded(virtDev);
    }
}

static void NDSetVirtualDriverCustomString(AudioDeviceID virtDev, AudioObjectPropertySelector selector, NSString *val) {
    if (virtDev == kAudioObjectUnknown || !val) return;
    AudioObjectPropertyAddress addr = {
        selector,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    if (!AudioObjectHasProperty(virtDev, &addr)) return;
    CFStringRef cfVal = (__bridge CFStringRef)val;
    AudioObjectSetPropertyData(virtDev, &addr, 0, NULL, sizeof(cfVal), &cfVal);
}

BOOL NDActivateVirtualAudioAsDefaultOutput(void) {
    AudioDeviceID virtDev = NDFindVirtualAudioDriverDevice();
    if (virtDev == kAudioObjectUnknown) return NO;

    AudioObjectPropertyAddress defOutAddr = {
        kAudioHardwarePropertyDefaultOutputDevice,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    OSStatus err = AudioObjectSetPropertyData(kAudioObjectSystemObject, &defOutAddr, 0, NULL, sizeof(virtDev), &virtDev);

    AudioObjectPropertyAddress sysOutAddr = {
        kAudioHardwarePropertyDefaultSystemOutputDevice,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    AudioObjectSetPropertyData(kAudioObjectSystemObject, &sysOutAddr, 0, NULL, sizeof(virtDev), &virtDev);
    return (err == noErr);
}

BOOL NDConfigureVirtualAudioBridge(CGDirectDisplayID displayID, NSString * _Nullable displayName) {
    AudioDeviceID virtDev = NDFindVirtualAudioDriverDevice();
    if (virtDev == kAudioObjectUnknown) return NO;

    AudioDeviceID physDev = kAudioObjectUnknown;
    NSString *physName = nil;
    if (!NDFindAudioDeviceForDisplay(displayID, &physDev, NULL, &physName) || physDev == kAudioObjectUnknown) {
        return NO;
    }

    // Never keep CATap running when Virtual Audio HAL Driver is installed -> ZERO purple indicator!
    NDStopAllSoftwareAudioVolumes();

    gVirtualBridgeDisplayID = displayID;
    NDAttachVirtualControlListenersIfNeeded(virtDev);

    NSString *resolvedLabel = [NSString stringWithFormat:@"%@ (NovaDisplay)", (displayName.length > 0 ? displayName : (physName ?: @"Display"))];
    NDSetVirtualDriverCustomString(virtDev, 'ndnm', resolvedLabel);
    NDSetVirtualDriverCustomString(virtDev, 'ndhd', @"0");

    pthread_mutex_lock(&gBridgeMutex);
    if (gBridgePhysDeviceID != physDev) {
        NDStopPhysicalBridgeOutputLocked(YES);
        gBridgePhysDeviceID = physDev;
    }
    NDEnsureBridgeReceiverRunningLocked();
    pthread_mutex_unlock(&gBridgeMutex);

    // If macOS Default Output is currently on the raw unadjustable physical monitor (e.g. raw "32X3A"),
    // seamlessly route Default Output to "32X3A (NovaDisplay)" so native macOS volume slider & keys work immediately!
    AudioDeviceID defDev = kAudioObjectUnknown;
    UInt32 sz = sizeof(defDev);
    AudioObjectPropertyAddress defAddr = {
        kAudioHardwarePropertyDefaultOutputDevice,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &defAddr, 0, NULL, &sz, &defDev) == noErr &&
        defDev == physDev) {
        NDActivateVirtualAudioAsDefaultOutput();
    }

    return YES;
}

void NDDeactivateVirtualAudioBridge(void) {
    AudioDeviceID virtDev = NDFindVirtualAudioDriverDevice();
    AudioDeviceID fallbackPhysDev = gBridgePhysDeviceID;

    // If no bridged physical device was cached yet, look for an active external monitor's physical DP/HDMI audio device
    if (fallbackPhysDev == kAudioObjectUnknown || !NDIsAudioDeviceAlive(fallbackPhysDev)) {
        fallbackPhysDev = kAudioObjectUnknown;
        uint32_t ids[16];
        uint32_t cnt = 0;
        if (CGGetActiveDisplayList(16, ids, &cnt) == kCGErrorSuccess) {
            for (uint32_t i = 0; i < cnt; i++) {
                AudioDeviceID cand = kAudioObjectUnknown;
                if (NDFindAudioDeviceForDisplay(ids[i], &cand, NULL, NULL) && cand != kAudioObjectUnknown && NDIsAudioDeviceAlive(cand)) {
                    fallbackPhysDev = cand;
                    break;
                }
            }
        }
    }

    // Before hiding NovaDisplayAudio, if it is currently macOS Default Output, restore physical monitor output seamlessly!
    if (virtDev != kAudioObjectUnknown && fallbackPhysDev != kAudioObjectUnknown) {
        AudioDeviceID defDev = kAudioObjectUnknown;
        UInt32 sz = sizeof(defDev);
        AudioObjectPropertyAddress defAddr = {
            kAudioHardwarePropertyDefaultOutputDevice,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &defAddr, 0, NULL, &sz, &defDev) == noErr &&
            defDev == virtDev) {
            AudioObjectSetPropertyData(kAudioObjectSystemObject, &defAddr, 0, NULL, sizeof(fallbackPhysDev), &fallbackPhysDev);
            AudioObjectPropertyAddress sysAddr = {
                kAudioHardwarePropertyDefaultSystemOutputDevice,
                kAudioObjectPropertyScopeGlobal,
                kAudioObjectPropertyElementMain
            };
            AudioObjectSetPropertyData(kAudioObjectSystemObject, &sysAddr, 0, NULL, sizeof(fallbackPhysDev), &fallbackPhysDev);
        }
    }

    gVirtualBridgeDisplayID = kCGNullDirectDisplay;
    pthread_mutex_lock(&gBridgeMutex);
    NDStopPhysicalBridgeOutputLocked(YES);
    gBridgePhysDeviceID = kAudioObjectUnknown;
    pthread_mutex_unlock(&gBridgeMutex);

    if (virtDev != kAudioObjectUnknown) {
        NDSetVirtualDriverCustomString(virtDev, 'ndhd', @"1");
    }
}

void NDShutdownVirtualAudioBridge(void) {
    // If "32X3A (NovaDisplay)" is currently active when NovaDisplay.app quits, fall back to physical "32X3A" so audio never drops!
    AudioDeviceID virtDev = NDFindVirtualAudioDriverDevice();
    AudioDeviceID physDev = gBridgePhysDeviceID;
    if (virtDev != kAudioObjectUnknown && physDev != kAudioObjectUnknown && NDIsAudioDeviceAlive(physDev)) {
        AudioDeviceID defDev = kAudioObjectUnknown;
        UInt32 sz = sizeof(defDev);
        AudioObjectPropertyAddress defAddr = {
            kAudioHardwarePropertyDefaultOutputDevice,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &defAddr, 0, NULL, &sz, &defDev) == noErr &&
            defDev == virtDev) {
            AudioObjectSetPropertyData(kAudioObjectSystemObject, &defAddr, 0, NULL, sizeof(physDev), &physDev);
        }
    }

    atomic_store_explicit(&gBridgeShutdownFlag, true, memory_order_relaxed);
    pthread_mutex_lock(&gBridgeMutex);
    NDStopPhysicalBridgeOutputLocked(YES);
    gBridgePhysDeviceID = kAudioObjectUnknown;
    if (gBridgeUDPSock >= 0) {
        close(gBridgeUDPSock);
        gBridgeUDPSock = -1;
    }
    gBridgeThreadStarted = NO;
    pthread_mutex_unlock(&gBridgeMutex);
}

void NDSetDisplaySleepSuspended(BOOL suspended) {
    atomic_store_explicit(&gDisplaySleepSuspended, suspended ? true : false, memory_order_release);
    if (suspended) {
        NDStopAllSoftwareAudioVolumes();
        pthread_mutex_lock(&gBridgeMutex);
        NDStopPhysicalBridgeOutputLocked(NO);
        pthread_mutex_unlock(&gBridgeMutex);
    }
}
