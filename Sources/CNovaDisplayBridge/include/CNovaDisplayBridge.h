#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

// MARK: - Native Apple Display Brightness (Built-in / Apple Studio / Pro Display)
BOOL NDGetNativeBrightness(CGDirectDisplayID displayID, float *outBrightness);
BOOL NDSetNativeBrightness(CGDirectDisplayID displayID, float brightness);

// MARK: - Apple Silicon External Monitor DDC/CI (IOAVService over I2C)
typedef NS_ENUM(uint8_t, NDVCPCode) {
    NDVCPCodeBrightness   = 0x10,
    NDVCPCodeContrast     = 0x12,
    NDVCPCodeInputSource  = 0x60,
    NDVCPCodeAudioVolume  = 0x62,
    NDVCPCodeAudioMute    = 0x8D,
    NDVCPCodePowerMode    = 0xD6
};

BOOL NDHasDDCService(CGDirectDisplayID displayID);
BOOL NDReadDDC(CGDirectDisplayID displayID, uint8_t vcpCode, uint16_t *outCurrent, uint16_t *outMax);
BOOL NDWriteDDC(CGDirectDisplayID displayID, uint8_t vcpCode, uint16_t value);
NSArray<NSNumber *> *NDCopyDDCSupportedInputCodes(CGDirectDisplayID displayID);
void NDSetDisplaySleepSuspended(BOOL suspended);
BOOL NDIsDisplaySleepSuspended(void);

// MARK: - Zero-Driver DP/HDMI Software Digital Audio Volume & Virtual Audio HAL Driver Bridge
BOOL NDHasDigitalAudioOutput(CGDirectDisplayID displayID);
BOOL NDIsDisplayDefaultAudioOutput(CGDirectDisplayID displayID);
BOOL NDIsExternalDisplayDefaultAudioOutput(void);
void NDRegisterAudioOutputChangeCallback(void (^callback)(void));
BOOL NDSetSoftwareAudioVolume(CGDirectDisplayID displayID, float volume, BOOL muted);
void NDStopSoftwareAudioVolume(CGDirectDisplayID displayID);
void NDStopAllSoftwareAudioVolumes(void);

BOOL NDIsVirtualAudioDriverInstalled(void);
BOOL NDConfigureVirtualAudioBridge(CGDirectDisplayID displayID, NSString * _Nullable displayName);
BOOL NDActivateVirtualAudioAsDefaultOutput(void);
void NDDeactivateVirtualAudioBridge(void);
void NDShutdownVirtualAudioBridge(void);
BOOL NDGetVirtualAudioVolume(float *outVolume, BOOL *outMuted);
BOOL NDSetVirtualAudioVolume(float volume, BOOL muted);
void NDRegisterVirtualAudioVolumeChangeCallback(void (^callback)(float volume, BOOL muted));

// MARK: - Display UUID & Hardware Name Helpers (Persistent Across Reboots & Display Sleep)
NSString * _Nullable NDGetDisplayUUIDString(CGDirectDisplayID displayID);
CGDirectDisplayID NDGetDisplayIDFromUUIDString(NSString *uuidString);
NSString * _Nullable NDGetDisplayProductName(CGDirectDisplayID displayID);

// MARK: - HDR, Forced HDR & Apple Silicon Connection Color Mode Control

@interface NDColorModeInfo : NSObject
@property (nonatomic, assign) uint32_t colorElementID;
@property (nonatomic, assign) uint32_t digitalOutColorID;
@property (nonatomic, assign) uint32_t digitalOutTimingID;
@property (nonatomic, assign) uint32_t depth;          // 8, 10, 12
@property (nonatomic, assign) uint32_t pixelEncoding;  // Normalized: 0=RGB, 1=YCbCr444, 2=YCbCr422, 3=YCbCr420
@property (nonatomic, assign) uint32_t dynamicRange;   // Normalized: 1=Full(全范围), 0=Limited(有限范围)
@property (nonatomic, assign) uint32_t colorimetry;    // 9=BT2020_RGB, 10=sRGB/P3, 7=BT2020_YCC, etc.
@property (nonatomic, assign) uint32_t eotf;           // 0=SDR, 1=HDR_Gamma, 2=ST2084_PQ(HDR10), 3=HLG
@property (nonatomic, assign) int32_t score;
@property (nonatomic, assign) BOOL usesSkyLightOutputMode;
@property (nonatomic, assign) BOOL isVirtual;
@property (nonatomic, assign) BOOL isCurrent;
@end

/// True if macOS WindowServer natively allows HDR toggle at the display's current resolution & refresh rate.
BOOL NDDisplaySupportsSystemHDR(CGDirectDisplayID displayID);

/// True if a specific CGSDisplayMode (ioDisplayModeID) exposes at least one HDR output link mode in WindowServer.
BOOL NDDisplayModeSupportsHDR(CGDirectDisplayID displayID, int32_t cgsModeNumber);

/// True if the physical monitor's EDID / IOMobileFramebuffer reports PQ HDR10 / HDR metadata support
/// (even when macOS hides the native HDR toggle at high refresh rates like 240Hz).
BOOL NDDisplayHasEDIDHDRSupport(CGDirectDisplayID displayID);

/// True if either macOS system HDR or a hardware PQ/HDR DigitalOut ColorMode is currently active.
BOOL NDIsHDRActive(CGDirectDisplayID displayID, BOOL * _Nullable outIsForcedHardwareColorMode);

/// Enables or disables standard macOS system HDR (MonitorPanel + SkyLight + CoreDisplay).
BOOL NDSetSystemHDREnabled(CGDirectDisplayID displayID, BOOL enabled);

/// Enumerates all hardware ColorModes available for the display's active TimingElement on Apple Silicon.
NSArray<NDColorModeInfo *> *NDCopyAvailableColorModes(
    CGDirectDisplayID displayID,
    uint32_t * _Nullable outActiveDigitalColorID,
    uint32_t * _Nullable outActiveDigitalTimingID
);

/// Forces a specific DigitalOut ColorMode on Apple Silicon IOMobileFramebuffer (e.g. Force HDR10 PQ at 240Hz, or Force RGB Full 10-bit).
BOOL NDApplyDigitalOutColorMode(
    CGDirectDisplayID displayID,
    uint32_t digitalOutColorID,
    uint32_t digitalOutTimingID,
    BOOL enableWindowServerHDR
);

// MARK: - CGVirtualDisplay Wrapper (Virtual / Dummy Screens, Forced HiDPI & HDR Virtual Screens)
@interface NDVirtualModeSpec : NSObject
@property (nonatomic, assign) uint32_t width;
@property (nonatomic, assign) uint32_t height;
@property (nonatomic, assign) double refreshRate;

- (instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height refreshRate:(double)refreshRate;
@end

@interface NDVirtualDisplayHandle : NSObject
@property (nonatomic, readonly) CGDirectDisplayID displayID;
@property (nonatomic, readonly, copy) NSString *displayName;
@property (nonatomic, readonly) BOOL isHiDPI;
@property (nonatomic, readonly) BOOL isHDR;

+ (BOOL)isSupportedOnCurrentSystem;

- (nullable instancetype)initWithName:(NSString *)name
                             vendorID:(uint32_t)vendorID
                            productID:(uint32_t)productID
                            serialNum:(uint32_t)serialNum
                        maxPixelsWide:(uint32_t)maxPixelsWide
                        maxPixelsHigh:(uint32_t)maxPixelsHigh
                    sizeInMillimeters:(CGSize)sizeMM
                                hiDPI:(BOOL)hiDPI
                                  hdr:(BOOL)hdr
                                modes:(NSArray<NDVirtualModeSpec *> *)modes;

- (BOOL)updateModes:(NSArray<NDVirtualModeSpec *> *)modes hiDPI:(BOOL)hiDPI hdr:(BOOL)hdr rotation:(uint32_t)rotation;
- (void)invalidate;
@end

NS_ASSUME_NONNULL_END
