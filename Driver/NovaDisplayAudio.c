#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdatomic.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <unistd.h>
#include <string.h>
#include <math.h>

// MARK: - Constants & Object IDs

#define kNovaVirtualAudioUID        "com.puson.novadisplay.virtualaudio"
#define kNovaVirtualAudioModelUID   "com.puson.novadisplay.virtualaudio.model"
#define kNovaLoopbackUDPPort        49328
#define kNovaPacketMagic            0x4E564441U // 'NVDA'

#define kZeroTimeStampPeriodFrames  16384U
#define kSenderRingCapacityFrames   65536U      // Power of 2 (65536 stereo frames)
#define kSenderMaxChunkFrames       512U        // 512 * 8 + 16 = 4112 bytes (< lo0 16384 MTU)

enum {
    kObjectID_PlugIn            = kAudioObjectPlugInObject, // 1
    kObjectID_Device            = 2,
    kObjectID_Stream_Output     = 3,
    kObjectID_Volume_Output     = 4,
    kObjectID_Mute_Output       = 5
};

enum {
    kCustomProp_DeviceName      = 'ndnm',
    kCustomProp_DeviceHidden    = 'ndhd'
};

enum {
    kConfigChange_SampleRate    = 1,
    kConfigChange_Hidden        = 2
};

typedef struct __attribute__((packed)) {
    uint32_t magic;
    uint32_t seq;
    uint32_t sampleRate;
    uint16_t frames;
    uint16_t flags;
} NDAudioPacketHeader;

// MARK: - Global Driver State

static pthread_mutex_t              gStateMutex = PTHREAD_MUTEX_INITIALIZER;
static AudioServerPlugInHostRef     gPlugInHost = NULL;
static _Atomic uint32_t             gRefCount = 0;

static CFStringRef                  gDeviceName = NULL;
static Float64                      gSampleRate = 48000.0;
static Float64                      gPendingSampleRate = 48000.0;
static UInt32                       gIsHidden = 0;
static UInt32                       gPendingHidden = 0;

static _Atomic float                gVolumeScalar = 0.65f;
static _Atomic uint32_t             gMuteValue = 0;
static float                        gCurrentGain = 0.4225f;

static _Atomic uint32_t             gIOClientCount = 0;
static UInt64                       gAnchorHostTime = 0;
static UInt64                       gClockSeed = 1;
static Float64                      gHostTicksPerFrame = 0.0;
static mach_timebase_info_data_t    gTimebaseInfo = { 1, 1 };

// Lock-free SPSC Ring Buffer (RT WriteMix -> Sender Thread -> 127.0.0.1 UDP)
static float                        gRingBuffer[kSenderRingCapacityFrames * 2];
static _Atomic uint64_t             gRingWriteFrames = 0;
static _Atomic uint64_t             gRingReadFrames = 0;
static _Atomic uint32_t             gSenderWakePending = 0;
static uint64_t                     gConsecutiveSilentFrames = 0;

static dispatch_semaphore_t         gSenderSem = NULL;
static int                          gUDPSock = -1;
static struct sockaddr_in           gDestAddr;
static uint32_t                     gPacketSeq = 0;
static pthread_once_t               gOnceInit = PTHREAD_ONCE_INIT;

// MARK: - Helpers

static float NDScalarToGain(float scalar, uint32_t muted) {
    if (muted != 0 || scalar <= 0.0005f) return 0.0f;
    if (scalar >= 0.999f) return 1.0f;
    return powf(scalar, 2.0f);
}

static float NDScalarToDecibels(float scalar) {
    float clamped = fminf(1.0f, fmaxf(0.0f, scalar));
    if (clamped <= 0.0005f) return -96.0f;
    float gain = powf(clamped, 2.0f);
    float db = 20.0f * log10f(gain);
    return fmaxf(-96.0f, fminf(0.0f, db));
}

static float NDDecibelsToScalar(float db) {
    if (db <= -95.9f) return 0.0f;
    if (db >= 0.0f) return 1.0f;
    float gain = powf(10.0f, db / 20.0f);
    return fminf(1.0f, fmaxf(0.0f, sqrtf(gain)));
}

static void NDUpdateHostTicksPerFrame(void) {
    if (gTimebaseInfo.denom == 0) {
        mach_timebase_info(&gTimebaseInfo);
    }
    Float64 nsPerFrame = 1000000000.0 / (gSampleRate > 0 ? gSampleRate : 48000.0);
    gHostTicksPerFrame = nsPerFrame * ((Float64)gTimebaseInfo.denom / (Float64)gTimebaseInfo.numer);
}

static void *NDSenderThreadMain(void *arg) {
    (void)arg;
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);

    uint8_t packetBuf[sizeof(NDAudioPacketHeader) + kSenderMaxChunkFrames * 2 * sizeof(float)];

    while (1) {
        dispatch_semaphore_wait(gSenderSem, DISPATCH_TIME_FOREVER);
        atomic_store_explicit(&gSenderWakePending, 0, memory_order_relaxed);

        while (1) {
            uint64_t w = atomic_load_explicit(&gRingWriteFrames, memory_order_acquire);
            uint64_t r = atomic_load_explicit(&gRingReadFrames, memory_order_relaxed);
            if (w <= r) break;

            uint64_t avail = w - r;
            if (avail > kSenderRingCapacityFrames) {
                r = w - kSenderMaxChunkFrames;
                avail = kSenderMaxChunkFrames;
            }

            uint32_t chunk = (avail > kSenderMaxChunkFrames) ? kSenderMaxChunkFrames : (uint32_t)avail;
            NDAudioPacketHeader *hdr = (NDAudioPacketHeader *)packetBuf;
            hdr->magic = kNovaPacketMagic;
            hdr->seq = ++gPacketSeq;
            hdr->sampleRate = (uint32_t)(gSampleRate + 0.5);
            hdr->frames = (uint16_t)chunk;
            hdr->flags = 0;

            float *dst = (float *)(packetBuf + sizeof(NDAudioPacketHeader));
            uint32_t idx = (uint32_t)(r & (kSenderRingCapacityFrames - 1));
            uint32_t firstPart = kSenderRingCapacityFrames - idx;
            if (chunk <= firstPart) {
                memcpy(dst, &gRingBuffer[idx * 2], chunk * 2 * sizeof(float));
            } else {
                memcpy(dst, &gRingBuffer[idx * 2], firstPart * 2 * sizeof(float));
                memcpy(dst + firstPart * 2, &gRingBuffer[0], (chunk - firstPart) * 2 * sizeof(float));
            }

            atomic_store_explicit(&gRingReadFrames, r + chunk, memory_order_release);

            if (gUDPSock >= 0) {
                size_t totalBytes = sizeof(NDAudioPacketHeader) + chunk * 2 * sizeof(float);
                sendto(gUDPSock, packetBuf, totalBytes, MSG_DONTWAIT, (const struct sockaddr *)&gDestAddr, sizeof(gDestAddr));
            }
        }
    }
    return NULL;
}

static void NDOneTimeGlobalInit(void) {
    mach_timebase_info(&gTimebaseInfo);
    NDUpdateHostTicksPerFrame();
    gDeviceName = CFStringCreateWithCString(kCFAllocatorDefault, "32X3A (NovaDisplay)", kCFStringEncodingUTF8);

    gUDPSock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (gUDPSock >= 0) {
        int sndBuf = 262144;
        setsockopt(gUDPSock, SOL_SOCKET, SO_SNDBUF, &sndBuf, sizeof(sndBuf));
        int noSigPipe = 1;
        setsockopt(gUDPSock, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, sizeof(noSigPipe));
    }
    memset(&gDestAddr, 0, sizeof(gDestAddr));
    gDestAddr.sin_len = sizeof(gDestAddr);
    gDestAddr.sin_family = AF_INET;
    gDestAddr.sin_port = htons(kNovaLoopbackUDPPort);
    gDestAddr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

    gSenderSem = dispatch_semaphore_create(0);
    pthread_t tid;
    pthread_create(&tid, NULL, NDSenderThreadMain, NULL);
    pthread_detach(tid);
}

static void NDFillStreamBasicDesc(AudioStreamBasicDescription *outDesc, Float64 sampleRate) {
    memset(outDesc, 0, sizeof(*outDesc));
    outDesc->mSampleRate       = sampleRate;
    outDesc->mFormatID         = kAudioFormatLinearPCM;
    outDesc->mFormatFlags      = kAudioFormatFlagsNativeFloatPacked;
    outDesc->mBytesPerPacket   = 8;
    outDesc->mFramesPerPacket  = 1;
    outDesc->mBytesPerFrame    = 8;
    outDesc->mChannelsPerFrame = 2;
    outDesc->mBitsPerChannel   = 32;
}

// MARK: - Forward Declarations

static HRESULT ND_QueryInterface(void *inDriver, REFIID inUUID, LPVOID *outInterface);
static ULONG   ND_AddRef(void *inDriver);
static ULONG   ND_Release(void *inDriver);
static OSStatus ND_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost);
static OSStatus ND_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription, const AudioServerPlugInClientInfo *inClientInfo, AudioObjectID *outDeviceObjectID);
static OSStatus ND_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID);
static OSStatus ND_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo *inClientInfo);
static OSStatus ND_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo *inClientInfo);
static OSStatus ND_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void *inChangeInfo);
static OSStatus ND_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void *inChangeInfo);
static Boolean  ND_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress);
static OSStatus ND_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, Boolean *outIsSettable);
static OSStatus ND_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 *outDataSize);
static OSStatus ND_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 inDataSize, UInt32 *outDataSize, void *outData);
static OSStatus ND_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 inDataSize, const void *inData);
static OSStatus ND_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus ND_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus ND_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, Float64 *outSampleTime, UInt64 *outHostTime, UInt64 *outSeed);
static OSStatus ND_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, Boolean *outWillDo, Boolean *outWillDoInPlace);
static OSStatus ND_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo);
static OSStatus ND_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo, void *ioMainBuffer, void *ioSecondaryBuffer);
static OSStatus ND_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo);

static AudioServerPlugInDriverInterface gDriverInterface = {
    NULL,
    ND_QueryInterface,
    ND_AddRef,
    ND_Release,
    ND_Initialize,
    ND_CreateDevice,
    ND_DestroyDevice,
    ND_AddDeviceClient,
    ND_RemoveDeviceClient,
    ND_PerformDeviceConfigurationChange,
    ND_AbortDeviceConfigurationChange,
    ND_HasProperty,
    ND_IsPropertySettable,
    ND_GetPropertyDataSize,
    ND_GetPropertyData,
    ND_SetPropertyData,
    ND_StartIO,
    ND_StopIO,
    ND_GetZeroTimeStamp,
    ND_WillDoIOOperation,
    ND_BeginIOOperation,
    ND_DoIOOperation,
    ND_EndIOOperation
};

static AudioServerPlugInDriverInterface *gDriverInterfacePtr = &gDriverInterface;

// MARK: - Factory Entry Point

__attribute__((visibility("default")))
void *NovaDisplayAudio_Create(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID) {
    (void)inAllocator;
    if (!CFEqual(inRequestedTypeUUID, kAudioServerPlugInTypeUUID)) {
        return NULL;
    }
    pthread_once(&gOnceInit, NDOneTimeGlobalInit);
    ND_AddRef(&gDriverInterfacePtr);
    return &gDriverInterfacePtr;
}

static HRESULT ND_QueryInterface(void *inDriver, REFIID inUUID, LPVOID *outInterface) {
    if (inDriver != &gDriverInterfacePtr || !outInterface) {
        return E_POINTER;
    }
    CFUUIDRef reqUUID = CFUUIDCreateFromUUIDBytes(NULL, inUUID);
    if (!reqUUID) return E_OUTOFMEMORY;

    Boolean matched = CFEqual(reqUUID, IUnknownUUID) || CFEqual(reqUUID, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(reqUUID);

    if (matched) {
        ND_AddRef(inDriver);
        *outInterface = &gDriverInterfacePtr;
        return S_OK;
    }
    *outInterface = NULL;
    return E_NOINTERFACE;
}

static ULONG ND_AddRef(void *inDriver) {
    if (inDriver != &gDriverInterfacePtr) return 0;
    return atomic_fetch_add_explicit(&gRefCount, 1, memory_order_relaxed) + 1;
}

static ULONG ND_Release(void *inDriver) {
    if (inDriver != &gDriverInterfacePtr) return 0;
    uint32_t prev = atomic_load_explicit(&gRefCount, memory_order_relaxed);
    if (prev > 0) {
        return atomic_fetch_sub_explicit(&gRefCount, 1, memory_order_relaxed) - 1;
    }
    return 0;
}

// MARK: - Basic Operations & Persistence

static OSStatus ND_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost) {
    if (inDriver != &gDriverInterfacePtr) return kAudioHardwareBadObjectError;
    pthread_once(&gOnceInit, NDOneTimeGlobalInit);

    pthread_mutex_lock(&gStateMutex);
    gPlugInHost = inHost;

    if (inHost && inHost->CopyFromStorage) {
        CFPropertyListRef savedName = NULL;
        if (inHost->CopyFromStorage(inHost, CFSTR("NovaDisplay.DeviceName"), &savedName) == noErr && savedName) {
            if (CFGetTypeID(savedName) == CFStringGetTypeID() && CFStringGetLength((CFStringRef)savedName) > 0) {
                if (gDeviceName) CFRelease(gDeviceName);
                gDeviceName = CFStringCreateCopy(kCFAllocatorDefault, (CFStringRef)savedName);
            }
            CFRelease(savedName);
        }

        CFPropertyListRef savedVol = NULL;
        if (inHost->CopyFromStorage(inHost, CFSTR("NovaDisplay.VolumeScalar"), &savedVol) == noErr && savedVol) {
            if (CFGetTypeID(savedVol) == CFNumberGetTypeID()) {
                float v = 0.65f;
                if (CFNumberGetValue((CFNumberRef)savedVol, kCFNumberFloatType, &v)) {
                    v = fminf(1.0f, fmaxf(0.0f, v));
                    atomic_store_explicit(&gVolumeScalar, v, memory_order_relaxed);
                }
            }
            CFRelease(savedVol);
        }

        CFPropertyListRef savedMute = NULL;
        if (inHost->CopyFromStorage(inHost, CFSTR("NovaDisplay.Mute"), &savedMute) == noErr && savedMute) {
            if (CFGetTypeID(savedMute) == CFNumberGetTypeID()) {
                int m = 0;
                if (CFNumberGetValue((CFNumberRef)savedMute, kCFNumberIntType, &m)) {
                    atomic_store_explicit(&gMuteValue, m ? 1U : 0U, memory_order_relaxed);
                }
            }
            CFRelease(savedMute);
        }
    }

    gCurrentGain = NDScalarToGain(
        atomic_load_explicit(&gVolumeScalar, memory_order_relaxed),
        atomic_load_explicit(&gMuteValue, memory_order_relaxed)
    );
    pthread_mutex_unlock(&gStateMutex);
    return noErr;
}

static OSStatus ND_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription, const AudioServerPlugInClientInfo *inClientInfo, AudioObjectID *outDeviceObjectID) {
    (void)inDriver; (void)inDescription; (void)inClientInfo; (void)outDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus ND_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID) {
    (void)inDriver; (void)inDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus ND_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo *inClientInfo) {
    (void)inClientInfo;
    if (inDriver != &gDriverInterfacePtr || inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    return noErr;
}

static OSStatus ND_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo *inClientInfo) {
    (void)inClientInfo;
    if (inDriver != &gDriverInterfacePtr || inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    return noErr;
}

static OSStatus ND_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void *inChangeInfo) {
    (void)inChangeInfo;
    if (inDriver != &gDriverInterfacePtr || inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;

    pthread_mutex_lock(&gStateMutex);
    if (inChangeAction == kConfigChange_SampleRate) {
        gSampleRate = gPendingSampleRate;
        NDUpdateHostTicksPerFrame();
        gClockSeed++;
    } else if (inChangeAction == kConfigChange_Hidden) {
        gIsHidden = gPendingHidden;
    }
    pthread_mutex_unlock(&gStateMutex);
    return noErr;
}

static OSStatus ND_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void *inChangeInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inChangeAction; (void)inChangeInfo;
    return noErr;
}

// MARK: - Property Inspection

static Boolean ND_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress) {
    (void)inClientProcessID;
    if (inDriver != &gDriverInterfacePtr || !inAddress) return false;

    const AudioObjectPropertySelector sel = inAddress->mSelector;
    const AudioObjectPropertyScope scope = inAddress->mScope;

    switch (inObjectID) {
        case kObjectID_PlugIn:
            switch (sel) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioObjectPropertyManufacturer:
                case kAudioObjectPropertyOwnedObjects:
                case kAudioPlugInPropertyDeviceList:
                case kAudioPlugInPropertyTranslateUIDToDevice:
                case kAudioPlugInPropertyResourceBundle:
                    return true;
                default:
                    return false;
            }

        case kObjectID_Device:
            switch (sel) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioObjectPropertyName:
                case kAudioObjectPropertyManufacturer:
                case kAudioObjectPropertyOwnedObjects:
                case kAudioDevicePropertyDeviceUID:
                case kAudioDevicePropertyModelUID:
                case kAudioDevicePropertyTransportType:
                case kAudioDevicePropertyRelatedDevices:
                case kAudioDevicePropertyClockDomain:
                case kAudioDevicePropertyDeviceIsAlive:
                case kAudioDevicePropertyDeviceIsRunning:
                case kAudioDevicePropertyDeviceCanBeDefaultDevice:
                case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
                case kAudioDevicePropertyLatency:
                case kAudioDevicePropertyStreams:
                case kAudioObjectPropertyControlList:
                case kAudioDevicePropertySafetyOffset:
                case kAudioDevicePropertyNominalSampleRate:
                case kAudioDevicePropertyAvailableNominalSampleRates:
                case kAudioDevicePropertyIsHidden:
                case kAudioDevicePropertyZeroTimeStampPeriod:
                case kAudioDevicePropertyClockAlgorithm:
                case kAudioDevicePropertyClockIsStable:
                case kAudioObjectPropertyCustomPropertyInfoList:
                case kCustomProp_DeviceName:
                case kCustomProp_DeviceHidden:
                    return true;
                case kAudioDevicePropertyPreferredChannelsForStereo:
                case kAudioDevicePropertyPreferredChannelLayout:
                    return (scope == kAudioObjectPropertyScopeOutput || scope == kAudioObjectPropertyScopeGlobal);
                default:
                    return false;
            }

        case kObjectID_Stream_Output:
            switch (sel) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioObjectPropertyOwnedObjects:
                case kAudioStreamPropertyIsActive:
                case kAudioStreamPropertyDirection:
                case kAudioStreamPropertyTerminalType:
                case kAudioStreamPropertyStartingChannel:
                case kAudioStreamPropertyLatency:
                case kAudioStreamPropertyVirtualFormat:
                case kAudioStreamPropertyPhysicalFormat:
                case kAudioStreamPropertyAvailableVirtualFormats:
                case kAudioStreamPropertyAvailablePhysicalFormats:
                    return true;
                default:
                    return false;
            }

        case kObjectID_Volume_Output:
            switch (sel) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioObjectPropertyOwnedObjects:
                case kAudioControlPropertyScope:
                case kAudioControlPropertyElement:
                case kAudioLevelControlPropertyScalarValue:
                case kAudioLevelControlPropertyDecibelValue:
                case kAudioLevelControlPropertyDecibelRange:
                case kAudioLevelControlPropertyConvertScalarToDecibels:
                case kAudioLevelControlPropertyConvertDecibelsToScalar:
                    return true;
                default:
                    return false;
            }

        case kObjectID_Mute_Output:
            switch (sel) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioObjectPropertyOwnedObjects:
                case kAudioControlPropertyScope:
                case kAudioControlPropertyElement:
                case kAudioBooleanControlPropertyValue:
                    return true;
                default:
                    return false;
            }

        default:
            return false;
    }
}

static OSStatus ND_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, Boolean *outIsSettable) {
    if (!ND_HasProperty(inDriver, inObjectID, inClientProcessID, inAddress)) return kAudioHardwareUnknownPropertyError;
    if (!outIsSettable) return kAudioHardwareIllegalOperationError;

    *outIsSettable = false;
    const AudioObjectPropertySelector sel = inAddress->mSelector;

    if (inObjectID == kObjectID_Device) {
        if (sel == kAudioDevicePropertyNominalSampleRate ||
            sel == kCustomProp_DeviceName ||
            sel == kCustomProp_DeviceHidden) {
            *outIsSettable = true;
        }
    } else if (inObjectID == kObjectID_Stream_Output) {
        if (sel == kAudioStreamPropertyVirtualFormat || sel == kAudioStreamPropertyPhysicalFormat) {
            *outIsSettable = true;
        }
    } else if (inObjectID == kObjectID_Volume_Output) {
        if (sel == kAudioLevelControlPropertyScalarValue || sel == kAudioLevelControlPropertyDecibelValue) {
            *outIsSettable = true;
        }
    } else if (inObjectID == kObjectID_Mute_Output) {
        if (sel == kAudioBooleanControlPropertyValue) {
            *outIsSettable = true;
        }
    }
    return noErr;
}

static OSStatus ND_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 *outDataSize) {
    (void)inQualifierDataSize; (void)inQualifierData;
    if (!ND_HasProperty(inDriver, inObjectID, inClientProcessID, inAddress)) return kAudioHardwareUnknownPropertyError;
    if (!outDataSize) return kAudioHardwareIllegalOperationError;

    const AudioObjectPropertySelector sel = inAddress->mSelector;
    const AudioObjectPropertyScope scope = inAddress->mScope;

    switch (inObjectID) {
        case kObjectID_PlugIn:
            switch (sel) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                    *outDataSize = sizeof(AudioClassID); return noErr;
                case kAudioObjectPropertyOwner:
                case kAudioPlugInPropertyTranslateUIDToDevice:
                case kAudioObjectPropertyOwnedObjects:
                case kAudioPlugInPropertyDeviceList:
                    *outDataSize = sizeof(AudioObjectID); return noErr;
                case kAudioObjectPropertyManufacturer:
                case kAudioPlugInPropertyResourceBundle:
                    *outDataSize = sizeof(CFStringRef); return noErr;
                default: break;
            }
            break;

        case kObjectID_Device:
            switch (sel) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                    *outDataSize = sizeof(AudioClassID); return noErr;
                case kAudioObjectPropertyOwner:
                case kAudioDevicePropertyRelatedDevices:
                    *outDataSize = sizeof(AudioObjectID); return noErr;
                case kAudioObjectPropertyName:
                case kAudioObjectPropertyManufacturer:
                case kAudioDevicePropertyDeviceUID:
                case kAudioDevicePropertyModelUID:
                case kCustomProp_DeviceName:
                case kCustomProp_DeviceHidden:
                    *outDataSize = sizeof(CFStringRef); return noErr;
                case kAudioDevicePropertyTransportType:
                case kAudioDevicePropertyClockDomain:
                case kAudioDevicePropertyDeviceIsAlive:
                case kAudioDevicePropertyDeviceIsRunning:
                case kAudioDevicePropertyDeviceCanBeDefaultDevice:
                case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
                case kAudioDevicePropertyLatency:
                case kAudioDevicePropertySafetyOffset:
                case kAudioDevicePropertyIsHidden:
                case kAudioDevicePropertyZeroTimeStampPeriod:
                case kAudioDevicePropertyClockAlgorithm:
                case kAudioDevicePropertyClockIsStable:
                    *outDataSize = sizeof(UInt32); return noErr;
                case kAudioDevicePropertyStreams:
                    *outDataSize = (scope == kAudioObjectPropertyScopeInput) ? 0 : sizeof(AudioObjectID);
                    return noErr;
                case kAudioObjectPropertyControlList:
                    *outDataSize = 2 * sizeof(AudioObjectID);
                    return noErr;
                case kAudioObjectPropertyOwnedObjects:
                    *outDataSize = (scope == kAudioObjectPropertyScopeInput) ? 0 : 3 * sizeof(AudioObjectID);
                    return noErr;
                case kAudioDevicePropertyNominalSampleRate:
                    *outDataSize = sizeof(Float64); return noErr;
                case kAudioDevicePropertyAvailableNominalSampleRates:
                    *outDataSize = 2 * sizeof(AudioValueRange); return noErr;
                case kAudioDevicePropertyPreferredChannelsForStereo:
                    *outDataSize = 2 * sizeof(UInt32); return noErr;
                case kAudioDevicePropertyPreferredChannelLayout:
                    *outDataSize = offsetof(AudioChannelLayout, mChannelDescriptions) + 2 * sizeof(AudioChannelDescription);
                    return noErr;
                case kAudioObjectPropertyCustomPropertyInfoList:
                    *outDataSize = 2 * sizeof(AudioServerPlugInCustomPropertyInfo); return noErr;
                default: break;
            }
            break;

        case kObjectID_Stream_Output:
            switch (sel) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                    *outDataSize = sizeof(AudioClassID); return noErr;
                case kAudioObjectPropertyOwner:
                    *outDataSize = sizeof(AudioObjectID); return noErr;
                case kAudioObjectPropertyOwnedObjects:
                    *outDataSize = 0; return noErr;
                case kAudioStreamPropertyIsActive:
                case kAudioStreamPropertyDirection:
                case kAudioStreamPropertyTerminalType:
                case kAudioStreamPropertyStartingChannel:
                case kAudioStreamPropertyLatency:
                    *outDataSize = sizeof(UInt32); return noErr;
                case kAudioStreamPropertyVirtualFormat:
                case kAudioStreamPropertyPhysicalFormat:
                    *outDataSize = sizeof(AudioStreamBasicDescription); return noErr;
                case kAudioStreamPropertyAvailableVirtualFormats:
                case kAudioStreamPropertyAvailablePhysicalFormats:
                    *outDataSize = 2 * sizeof(AudioStreamRangedDescription); return noErr;
                default: break;
            }
            break;

        case kObjectID_Volume_Output:
            switch (sel) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                    *outDataSize = sizeof(AudioClassID); return noErr;
                case kAudioObjectPropertyOwner:
                    *outDataSize = sizeof(AudioObjectID); return noErr;
                case kAudioObjectPropertyOwnedObjects:
                    *outDataSize = 0; return noErr;
                case kAudioControlPropertyScope:
                case kAudioControlPropertyElement:
                    *outDataSize = sizeof(UInt32); return noErr;
                case kAudioLevelControlPropertyScalarValue:
                case kAudioLevelControlPropertyDecibelValue:
                case kAudioLevelControlPropertyConvertScalarToDecibels:
                case kAudioLevelControlPropertyConvertDecibelsToScalar:
                    *outDataSize = sizeof(Float32); return noErr;
                case kAudioLevelControlPropertyDecibelRange:
                    *outDataSize = sizeof(AudioValueRange); return noErr;
                default: break;
            }
            break;

        case kObjectID_Mute_Output:
            switch (sel) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                    *outDataSize = sizeof(AudioClassID); return noErr;
                case kAudioObjectPropertyOwner:
                    *outDataSize = sizeof(AudioObjectID); return noErr;
                case kAudioObjectPropertyOwnedObjects:
                    *outDataSize = 0; return noErr;
                case kAudioControlPropertyScope:
                case kAudioControlPropertyElement:
                case kAudioBooleanControlPropertyValue:
                    *outDataSize = sizeof(UInt32); return noErr;
                default: break;
            }
            break;
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus ND_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    if (!ND_HasProperty(inDriver, inObjectID, inClientProcessID, inAddress)) return kAudioHardwareUnknownPropertyError;
    if (!outDataSize || !outData) return kAudioHardwareIllegalOperationError;

    const AudioObjectPropertySelector sel = inAddress->mSelector;
    const AudioObjectPropertyScope scope = inAddress->mScope;

    switch (inObjectID) {
        case kObjectID_PlugIn:
            switch (sel) {
                case kAudioObjectPropertyBaseClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioClassID *)outData = kAudioObjectClassID;
                    *outDataSize = sizeof(AudioClassID); return noErr;
                case kAudioObjectPropertyClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioClassID *)outData = kAudioPlugInClassID;
                    *outDataSize = sizeof(AudioClassID); return noErr;
                case kAudioObjectPropertyOwner:
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioObjectID *)outData = kAudioObjectUnknown;
                    *outDataSize = sizeof(AudioObjectID); return noErr;
                case kAudioObjectPropertyManufacturer:
                    if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                    *(CFStringRef *)outData = CFSTR("NovaDisplay");
                    *outDataSize = sizeof(CFStringRef); return noErr;
                case kAudioPlugInPropertyResourceBundle:
                    if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                    *(CFStringRef *)outData = CFSTR("");
                    *outDataSize = sizeof(CFStringRef); return noErr;
                case kAudioObjectPropertyOwnedObjects:
                case kAudioPlugInPropertyDeviceList:
                    if (inDataSize < sizeof(AudioObjectID)) { *outDataSize = 0; return noErr; }
                    *(AudioObjectID *)outData = kObjectID_Device;
                    *outDataSize = sizeof(AudioObjectID); return noErr;
                case kAudioPlugInPropertyTranslateUIDToDevice: {
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    if (inQualifierDataSize < sizeof(CFStringRef) || !inQualifierData) return kAudioHardwareBadPropertySizeError;
                    CFStringRef reqUID = *(const CFStringRef *)inQualifierData;
                    *(AudioObjectID *)outData = (reqUID && CFEqual(reqUID, CFSTR(kNovaVirtualAudioUID))) ? kObjectID_Device : kAudioObjectUnknown;
                    *outDataSize = sizeof(AudioObjectID); return noErr;
                }
                default: break;
            }
            break;

        case kObjectID_Device:
            switch (sel) {
                case kAudioObjectPropertyBaseClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioClassID *)outData = kAudioObjectClassID;
                    *outDataSize = sizeof(AudioClassID); return noErr;
                case kAudioObjectPropertyClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioClassID *)outData = kAudioDeviceClassID;
                    *outDataSize = sizeof(AudioClassID); return noErr;
                case kAudioObjectPropertyOwner:
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioObjectID *)outData = kObjectID_PlugIn;
                    *outDataSize = sizeof(AudioObjectID); return noErr;
                case kAudioObjectPropertyName:
                case kCustomProp_DeviceName: {
                    if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                    pthread_mutex_lock(&gStateMutex);
                    CFStringRef copy = gDeviceName ? CFStringCreateCopy(kCFAllocatorDefault, gDeviceName) : CFSTR("32X3A (NovaDisplay)");
                    pthread_mutex_unlock(&gStateMutex);
                    *(CFStringRef *)outData = copy;
                    *outDataSize = sizeof(CFStringRef); return noErr;
                }
                case kCustomProp_DeviceHidden: {
                    if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                    pthread_mutex_lock(&gStateMutex);
                    UInt32 h = gIsHidden;
                    pthread_mutex_unlock(&gStateMutex);
                    *(CFStringRef *)outData = h ? CFSTR("1") : CFSTR("0");
                    *outDataSize = sizeof(CFStringRef); return noErr;
                }
                case kAudioObjectPropertyManufacturer:
                    if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                    *(CFStringRef *)outData = CFSTR("NovaDisplay");
                    *outDataSize = sizeof(CFStringRef); return noErr;
                case kAudioDevicePropertyDeviceUID:
                    if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                    *(CFStringRef *)outData = CFSTR(kNovaVirtualAudioUID);
                    *outDataSize = sizeof(CFStringRef); return noErr;
                case kAudioDevicePropertyModelUID:
                    if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                    *(CFStringRef *)outData = CFSTR(kNovaVirtualAudioModelUID);
                    *outDataSize = sizeof(CFStringRef); return noErr;
                case kAudioDevicePropertyTransportType:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *(UInt32 *)outData = kAudioDeviceTransportTypeDisplayPort;
                    *outDataSize = sizeof(UInt32); return noErr;
                case kAudioDevicePropertyRelatedDevices:
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioObjectID *)outData = kObjectID_Device;
                    *outDataSize = sizeof(AudioObjectID); return noErr;
                case kAudioDevicePropertyClockDomain:
                case kAudioDevicePropertyLatency:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *(UInt32 *)outData = 0;
                    *outDataSize = sizeof(UInt32); return noErr;
                case kAudioDevicePropertySafetyOffset:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *(UInt32 *)outData = 128;
                    *outDataSize = sizeof(UInt32); return noErr;
                case kAudioDevicePropertyDeviceIsAlive:
                case kAudioDevicePropertyClockIsStable:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *(UInt32 *)outData = 1;
                    *outDataSize = sizeof(UInt32); return noErr;
                case kAudioDevicePropertyDeviceIsRunning:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *(UInt32 *)outData = (atomic_load_explicit(&gIOClientCount, memory_order_relaxed) > 0) ? 1 : 0;
                    *outDataSize = sizeof(UInt32); return noErr;
                case kAudioDevicePropertyDeviceCanBeDefaultDevice:
                case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *(UInt32 *)outData = (scope == kAudioObjectPropertyScopeInput) ? 0 : 1;
                    *outDataSize = sizeof(UInt32); return noErr;
                case kAudioDevicePropertyIsHidden:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    pthread_mutex_lock(&gStateMutex);
                    *(UInt32 *)outData = gIsHidden;
                    pthread_mutex_unlock(&gStateMutex);
                    *outDataSize = sizeof(UInt32); return noErr;
                case kAudioDevicePropertyZeroTimeStampPeriod:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *(UInt32 *)outData = kZeroTimeStampPeriodFrames;
                    *outDataSize = sizeof(UInt32); return noErr;
                case kAudioDevicePropertyClockAlgorithm:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *(UInt32 *)outData = kAudioDeviceClockAlgorithmSimpleIIR;
                    *outDataSize = sizeof(UInt32); return noErr;
                case kAudioDevicePropertyStreams:
                    if (scope == kAudioObjectPropertyScopeInput) { *outDataSize = 0; return noErr; }
                    if (inDataSize < sizeof(AudioObjectID)) { *outDataSize = 0; return noErr; }
                    *(AudioObjectID *)outData = kObjectID_Stream_Output;
                    *outDataSize = sizeof(AudioObjectID); return noErr;
                case kAudioObjectPropertyControlList: {
                    AudioObjectID ctrls[2] = { kObjectID_Volume_Output, kObjectID_Mute_Output };
                    UInt32 cnt = inDataSize / sizeof(AudioObjectID);
                    if (cnt > 2) cnt = 2;
                    memcpy(outData, ctrls, cnt * sizeof(AudioObjectID));
                    *outDataSize = cnt * sizeof(AudioObjectID); return noErr;
                }
                case kAudioObjectPropertyOwnedObjects: {
                    if (scope == kAudioObjectPropertyScopeInput) { *outDataSize = 0; return noErr; }
                    AudioObjectID objs[3] = { kObjectID_Stream_Output, kObjectID_Volume_Output, kObjectID_Mute_Output };
                    UInt32 cnt = inDataSize / sizeof(AudioObjectID);
                    if (cnt > 3) cnt = 3;
                    memcpy(outData, objs, cnt * sizeof(AudioObjectID));
                    *outDataSize = cnt * sizeof(AudioObjectID); return noErr;
                }
                case kAudioDevicePropertyNominalSampleRate:
                    if (inDataSize < sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
                    pthread_mutex_lock(&gStateMutex);
                    *(Float64 *)outData = gSampleRate;
                    pthread_mutex_unlock(&gStateMutex);
                    *outDataSize = sizeof(Float64); return noErr;
                case kAudioDevicePropertyAvailableNominalSampleRates: {
                    AudioValueRange ranges[2] = { { 44100.0, 44100.0 }, { 48000.0, 48000.0 } };
                    UInt32 cnt = inDataSize / sizeof(AudioValueRange);
                    if (cnt > 2) cnt = 2;
                    memcpy(outData, ranges, cnt * sizeof(AudioValueRange));
                    *outDataSize = cnt * sizeof(AudioValueRange); return noErr;
                }
                case kAudioDevicePropertyPreferredChannelsForStereo:
                    if (inDataSize < 2 * sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    ((UInt32 *)outData)[0] = 1;
                    ((UInt32 *)outData)[1] = 2;
                    *outDataSize = 2 * sizeof(UInt32); return noErr;
                case kAudioDevicePropertyPreferredChannelLayout: {
                    UInt32 reqSize = (UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) + 2 * sizeof(AudioChannelDescription));
                    if (inDataSize < reqSize) return kAudioHardwareBadPropertySizeError;
                    memset(outData, 0, reqSize);
                    AudioChannelLayout *acl = (AudioChannelLayout *)outData;
                    acl->mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
                    acl->mNumberChannelDescriptions = 2;
                    acl->mChannelDescriptions[0].mChannelLabel = kAudioChannelLabel_Left;
                    acl->mChannelDescriptions[1].mChannelLabel = kAudioChannelLabel_Right;
                    *outDataSize = reqSize; return noErr;
                }
                case kAudioObjectPropertyCustomPropertyInfoList: {
                    AudioServerPlugInCustomPropertyInfo infos[2] = {
                        { kCustomProp_DeviceName,   kAudioServerPlugInCustomPropertyDataTypeCFString, kAudioServerPlugInCustomPropertyDataTypeNone },
                        { kCustomProp_DeviceHidden, kAudioServerPlugInCustomPropertyDataTypeCFString, kAudioServerPlugInCustomPropertyDataTypeNone }
                    };
                    UInt32 cnt = inDataSize / sizeof(AudioServerPlugInCustomPropertyInfo);
                    if (cnt > 2) cnt = 2;
                    memcpy(outData, infos, cnt * sizeof(AudioServerPlugInCustomPropertyInfo));
                    *outDataSize = cnt * sizeof(AudioServerPlugInCustomPropertyInfo); return noErr;
                }
                default: break;
            }
            break;

        case kObjectID_Stream_Output:
            switch (sel) {
                case kAudioObjectPropertyBaseClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioClassID *)outData = kAudioObjectClassID;
                    *outDataSize = sizeof(AudioClassID); return noErr;
                case kAudioObjectPropertyClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioClassID *)outData = kAudioStreamClassID;
                    *outDataSize = sizeof(AudioClassID); return noErr;
                case kAudioObjectPropertyOwner:
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioObjectID *)outData = kObjectID_Device;
                    *outDataSize = sizeof(AudioObjectID); return noErr;
                case kAudioObjectPropertyOwnedObjects:
                    *outDataSize = 0; return noErr;
                case kAudioStreamPropertyIsActive:
                case kAudioStreamPropertyStartingChannel:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *(UInt32 *)outData = 1;
                    *outDataSize = sizeof(UInt32); return noErr;
                case kAudioStreamPropertyDirection:
                case kAudioStreamPropertyLatency:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *(UInt32 *)outData = 0; // 0 = Output stream
                    *outDataSize = sizeof(UInt32); return noErr;
                case kAudioStreamPropertyTerminalType:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *(UInt32 *)outData = kAudioStreamTerminalTypeSpeaker;
                    *outDataSize = sizeof(UInt32); return noErr;
                case kAudioStreamPropertyVirtualFormat:
                case kAudioStreamPropertyPhysicalFormat:
                    if (inDataSize < sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
                    pthread_mutex_lock(&gStateMutex);
                    NDFillStreamBasicDesc((AudioStreamBasicDescription *)outData, gSampleRate);
                    pthread_mutex_unlock(&gStateMutex);
                    *outDataSize = sizeof(AudioStreamBasicDescription); return noErr;
                case kAudioStreamPropertyAvailableVirtualFormats:
                case kAudioStreamPropertyAvailablePhysicalFormats: {
                    AudioStreamRangedDescription descs[2];
                    NDFillStreamBasicDesc(&descs[0].mFormat, 44100.0);
                    descs[0].mSampleRateRange.mMinimum = 44100.0;
                    descs[0].mSampleRateRange.mMaximum = 44100.0;
                    NDFillStreamBasicDesc(&descs[1].mFormat, 48000.0);
                    descs[1].mSampleRateRange.mMinimum = 48000.0;
                    descs[1].mSampleRateRange.mMaximum = 48000.0;
                    UInt32 cnt = inDataSize / sizeof(AudioStreamRangedDescription);
                    if (cnt > 2) cnt = 2;
                    memcpy(outData, descs, cnt * sizeof(AudioStreamRangedDescription));
                    *outDataSize = cnt * sizeof(AudioStreamRangedDescription); return noErr;
                }
                default: break;
            }
            break;

        case kObjectID_Volume_Output:
            switch (sel) {
                case kAudioObjectPropertyBaseClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioClassID *)outData = kAudioLevelControlClassID;
                    *outDataSize = sizeof(AudioClassID); return noErr;
                case kAudioObjectPropertyClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioClassID *)outData = kAudioVolumeControlClassID;
                    *outDataSize = sizeof(AudioClassID); return noErr;
                case kAudioObjectPropertyOwner:
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioObjectID *)outData = kObjectID_Device;
                    *outDataSize = sizeof(AudioObjectID); return noErr;
                case kAudioObjectPropertyOwnedObjects:
                    *outDataSize = 0; return noErr;
                case kAudioControlPropertyScope:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *(UInt32 *)outData = kAudioObjectPropertyScopeOutput;
                    *outDataSize = sizeof(UInt32); return noErr;
                case kAudioControlPropertyElement:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *(UInt32 *)outData = kAudioObjectPropertyElementMain;
                    *outDataSize = sizeof(UInt32); return noErr;
                case kAudioLevelControlPropertyScalarValue:
                    if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
                    *(Float32 *)outData = atomic_load_explicit(&gVolumeScalar, memory_order_relaxed);
                    *outDataSize = sizeof(Float32); return noErr;
                case kAudioLevelControlPropertyDecibelValue:
                    if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
                    *(Float32 *)outData = NDScalarToDecibels(atomic_load_explicit(&gVolumeScalar, memory_order_relaxed));
                    *outDataSize = sizeof(Float32); return noErr;
                case kAudioLevelControlPropertyDecibelRange:
                    if (inDataSize < sizeof(AudioValueRange)) return kAudioHardwareBadPropertySizeError;
                    ((AudioValueRange *)outData)->mMinimum = -96.0;
                    ((AudioValueRange *)outData)->mMaximum = 0.0;
                    *outDataSize = sizeof(AudioValueRange); return noErr;
                case kAudioLevelControlPropertyConvertScalarToDecibels:
                    if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
                    *(Float32 *)outData = NDScalarToDecibels(*(Float32 *)outData);
                    *outDataSize = sizeof(Float32); return noErr;
                case kAudioLevelControlPropertyConvertDecibelsToScalar:
                    if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
                    *(Float32 *)outData = NDDecibelsToScalar(*(Float32 *)outData);
                    *outDataSize = sizeof(Float32); return noErr;
                default: break;
            }
            break;

        case kObjectID_Mute_Output:
            switch (sel) {
                case kAudioObjectPropertyBaseClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioClassID *)outData = kAudioBooleanControlClassID;
                    *outDataSize = sizeof(AudioClassID); return noErr;
                case kAudioObjectPropertyClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioClassID *)outData = kAudioMuteControlClassID;
                    *outDataSize = sizeof(AudioClassID); return noErr;
                case kAudioObjectPropertyOwner:
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioObjectID *)outData = kObjectID_Device;
                    *outDataSize = sizeof(AudioObjectID); return noErr;
                case kAudioObjectPropertyOwnedObjects:
                    *outDataSize = 0; return noErr;
                case kAudioControlPropertyScope:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *(UInt32 *)outData = kAudioObjectPropertyScopeOutput;
                    *outDataSize = sizeof(UInt32); return noErr;
                case kAudioControlPropertyElement:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *(UInt32 *)outData = kAudioObjectPropertyElementMain;
                    *outDataSize = sizeof(UInt32); return noErr;
                case kAudioBooleanControlPropertyValue:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *(UInt32 *)outData = atomic_load_explicit(&gMuteValue, memory_order_relaxed);
                    *outDataSize = sizeof(UInt32); return noErr;
                default: break;
            }
            break;
    }
    return kAudioHardwareUnknownPropertyError;
}

static void NDNotifyVolumeChanged(void) {
    if (!gPlugInHost || !gPlugInHost->PropertiesChanged) return;
    AudioObjectPropertyAddress ctrlAddrs[2] = {
        { kAudioLevelControlPropertyScalarValue,  kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
        { kAudioLevelControlPropertyDecibelValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain }
    };
    gPlugInHost->PropertiesChanged(gPlugInHost, kObjectID_Volume_Output, 2, ctrlAddrs);
}

static void NDNotifyMuteChanged(void) {
    if (!gPlugInHost || !gPlugInHost->PropertiesChanged) return;
    AudioObjectPropertyAddress ctrlAddr = {
        kAudioBooleanControlPropertyValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
    };
    gPlugInHost->PropertiesChanged(gPlugInHost, kObjectID_Mute_Output, 1, &ctrlAddr);
}

static void NDPersistVolume(float v) {
    if (!gPlugInHost || !gPlugInHost->WriteToStorage) return;
    CFNumberRef num = CFNumberCreate(kCFAllocatorDefault, kCFNumberFloatType, &v);
    if (num) {
        gPlugInHost->WriteToStorage(gPlugInHost, CFSTR("NovaDisplay.VolumeScalar"), num);
        CFRelease(num);
    }
}

static void NDPersistMute(uint32_t m) {
    if (!gPlugInHost || !gPlugInHost->WriteToStorage) return;
    int val = (int)m;
    CFNumberRef num = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &val);
    if (num) {
        gPlugInHost->WriteToStorage(gPlugInHost, CFSTR("NovaDisplay.Mute"), num);
        CFRelease(num);
    }
}

static OSStatus ND_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 inDataSize, const void *inData) {
    (void)inQualifierDataSize; (void)inQualifierData;
    if (!ND_HasProperty(inDriver, inObjectID, inClientProcessID, inAddress)) return kAudioHardwareUnknownPropertyError;
    if (!inData) return kAudioHardwareIllegalOperationError;

    const AudioObjectPropertySelector sel = inAddress->mSelector;

    if (inObjectID == kObjectID_Volume_Output && sel == kAudioLevelControlPropertyScalarValue) {
        if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
        float v = fminf(1.0f, fmaxf(0.0f, *(const Float32 *)inData));
        atomic_store_explicit(&gVolumeScalar, v, memory_order_relaxed);
        NDPersistVolume(v);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
            NDNotifyVolumeChanged();
        });
        return noErr;
    }

    if (inObjectID == kObjectID_Volume_Output && sel == kAudioLevelControlPropertyDecibelValue) {
        if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
        float v = NDDecibelsToScalar(*(const Float32 *)inData);
        atomic_store_explicit(&gVolumeScalar, v, memory_order_relaxed);
        NDPersistVolume(v);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
            NDNotifyVolumeChanged();
        });
        return noErr;
    }

    if (inObjectID == kObjectID_Mute_Output && sel == kAudioBooleanControlPropertyValue) {
        if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
        uint32_t m = (*(const UInt32 *)inData != 0) ? 1U : 0U;
        atomic_store_explicit(&gMuteValue, m, memory_order_relaxed);
        NDPersistMute(m);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
            NDNotifyMuteChanged();
        });
        return noErr;
    }

    if (inObjectID == kObjectID_Device && sel == kCustomProp_DeviceName) {
        if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
        CFStringRef newName = *(const CFStringRef *)inData;
        if (!newName || CFGetTypeID(newName) != CFStringGetTypeID()) return kAudioHardwareIllegalOperationError;

        pthread_mutex_lock(&gStateMutex);
        Boolean changed = (!gDeviceName || !CFEqual(gDeviceName, newName));
        if (changed) {
            if (gDeviceName) CFRelease(gDeviceName);
            gDeviceName = CFStringCreateCopy(kCFAllocatorDefault, newName);
            if (gPlugInHost && gPlugInHost->WriteToStorage) {
                gPlugInHost->WriteToStorage(gPlugInHost, CFSTR("NovaDisplay.DeviceName"), gDeviceName);
            }
        }
        pthread_mutex_unlock(&gStateMutex);

        if (changed && gPlugInHost && gPlugInHost->PropertiesChanged) {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                AudioObjectPropertyAddress addr = { kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
                gPlugInHost->PropertiesChanged(gPlugInHost, kObjectID_Device, 1, &addr);
            });
        }
        return noErr;
    }

    if (inObjectID == kObjectID_Device && sel == kCustomProp_DeviceHidden) {
        if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
        CFStringRef flagStr = *(const CFStringRef *)inData;
        if (!flagStr || CFGetTypeID(flagStr) != CFStringGetTypeID()) return kAudioHardwareIllegalOperationError;
        UInt32 wantHidden = CFEqual(flagStr, CFSTR("1")) ? 1U : 0U;

        pthread_mutex_lock(&gStateMutex);
        Boolean diff = (gIsHidden != wantHidden);
        gPendingHidden = wantHidden;
        pthread_mutex_unlock(&gStateMutex);

        if (diff && gPlugInHost && gPlugInHost->RequestDeviceConfigurationChange) {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                gPlugInHost->RequestDeviceConfigurationChange(gPlugInHost, kObjectID_Device, kConfigChange_Hidden, NULL);
            });
        }
        return noErr;
    }

    if ((inObjectID == kObjectID_Device && sel == kAudioDevicePropertyNominalSampleRate) ||
        (inObjectID == kObjectID_Stream_Output && (sel == kAudioStreamPropertyVirtualFormat || sel == kAudioStreamPropertyPhysicalFormat))) {
        Float64 reqSR = 48000.0;
        if (sel == kAudioDevicePropertyNominalSampleRate) {
            if (inDataSize < sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
            reqSR = *(const Float64 *)inData;
        } else {
            if (inDataSize < sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
            reqSR = ((const AudioStreamBasicDescription *)inData)->mSampleRate;
        }
        if (fabs(reqSR - 44100.0) > 1.0 && fabs(reqSR - 48000.0) > 1.0) {
            return kAudioDeviceUnsupportedFormatError;
        }
        pthread_mutex_lock(&gStateMutex);
        Boolean diff = (fabs(gSampleRate - reqSR) > 1.0);
        gPendingSampleRate = reqSR;
        pthread_mutex_unlock(&gStateMutex);

        if (diff && gPlugInHost && gPlugInHost->RequestDeviceConfigurationChange) {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                gPlugInHost->RequestDeviceConfigurationChange(gPlugInHost, kObjectID_Device, kConfigChange_SampleRate, NULL);
            });
        }
        return noErr;
    }

    return kAudioHardwareUnsupportedOperationError;
}

// MARK: - Real-Time IO Operations

static OSStatus ND_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID) {
    (void)inClientID;
    if (inDriver != &gDriverInterfacePtr || inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;

    pthread_mutex_lock(&gStateMutex);
    uint32_t prev = atomic_fetch_add_explicit(&gIOClientCount, 1, memory_order_relaxed);
    if (prev == 0) {
        NDUpdateHostTicksPerFrame();
        gAnchorHostTime = mach_absolute_time();
        gClockSeed++;
        gConsecutiveSilentFrames = 0;
        uint64_t w = atomic_load_explicit(&gRingWriteFrames, memory_order_relaxed);
        atomic_store_explicit(&gRingReadFrames, w, memory_order_relaxed);
    }
    pthread_mutex_unlock(&gStateMutex);
    return noErr;
}

static OSStatus ND_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID) {
    (void)inClientID;
    if (inDriver != &gDriverInterfacePtr || inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;

    pthread_mutex_lock(&gStateMutex);
    uint32_t prev = atomic_load_explicit(&gIOClientCount, memory_order_relaxed);
    if (prev > 0) {
        atomic_fetch_sub_explicit(&gIOClientCount, 1, memory_order_relaxed);
    }
    pthread_mutex_unlock(&gStateMutex);
    return noErr;
}

static OSStatus ND_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, Float64 *outSampleTime, UInt64 *outHostTime, UInt64 *outSeed) {
    (void)inClientID;
    if (inDriver != &gDriverInterfacePtr || inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    if (!outSampleTime || !outHostTime || !outSeed) return kAudioHardwareIllegalOperationError;

    UInt64 now = mach_absolute_time();
    Float64 ticksPerRing = gHostTicksPerFrame * (Float64)kZeroTimeStampPeriodFrames;
    UInt64 rings = (now > gAnchorHostTime && ticksPerRing > 1.0) ? (UInt64)((Float64)(now - gAnchorHostTime) / ticksPerRing) : 0;

    *outSampleTime = (Float64)(rings * (UInt64)kZeroTimeStampPeriodFrames);
    *outHostTime = gAnchorHostTime + (UInt64)((Float64)rings * ticksPerRing);
    *outSeed = gClockSeed;
    return noErr;
}

static OSStatus ND_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, Boolean *outWillDo, Boolean *outWillDoInPlace) {
    (void)inClientID;
    if (inDriver != &gDriverInterfacePtr || inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    if (!outWillDo || !outWillDoInPlace) return kAudioHardwareIllegalOperationError;

    *outWillDo = (inOperationID == kAudioServerPlugInIOOperationWriteMix);
    *outWillDoInPlace = true;
    return noErr;
}

static OSStatus ND_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientID; (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    return noErr;
}

static OSStatus ND_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo, void *ioMainBuffer, void *ioSecondaryBuffer) {
    (void)inClientID; (void)inIOCycleInfo; (void)ioSecondaryBuffer;
    if (inDriver != &gDriverInterfacePtr || inDeviceObjectID != kObjectID_Device || inStreamObjectID != kObjectID_Stream_Output) {
        return kAudioHardwareBadObjectError;
    }
    if (inOperationID != kAudioServerPlugInIOOperationWriteMix || !ioMainBuffer || inIOBufferFrameSize == 0) {
        return noErr;
    }

    const float *src = (const float *)ioMainBuffer;
    const float scalar = atomic_load_explicit(&gVolumeScalar, memory_order_relaxed);
    const uint32_t muted = atomic_load_explicit(&gMuteValue, memory_order_relaxed);
    const float targetGain = NDScalarToGain(scalar, muted);
    float g = gCurrentGain;

    // Check peak input amplitude so idle silent background streams (e.g. Remote Desktop) consume 0% CPU after 1.5s
    float peak = 0.0f;
    UInt32 totalSamples = inIOBufferFrameSize * 2;
    for (UInt32 i = 0; i < totalSamples; i++) {
        float a = fabsf(src[i]);
        if (a > peak) peak = a;
    }

    if (peak < 1.0e-6f && fabsf(g - targetGain) < 0.001f) {
        gConsecutiveSilentFrames += inIOBufferFrameSize;
        if (gConsecutiveSilentFrames > (uint64_t)(gSampleRate * 1.5)) {
            gCurrentGain = targetGain;
            return noErr;
        }
    } else {
        gConsecutiveSilentFrames = 0;
    }

    uint64_t w = atomic_load_explicit(&gRingWriteFrames, memory_order_relaxed);
    for (UInt32 f = 0; f < inIOBufferFrameSize; f++) {
        g += (targetGain - g) * 0.008f;
        uint32_t dstIdx = (uint32_t)((w + f) & (kSenderRingCapacityFrames - 1)) * 2;
        gRingBuffer[dstIdx]     = src[f * 2] * g;
        gRingBuffer[dstIdx + 1] = src[f * 2 + 1] * g;
    }
    gCurrentGain = (fabsf(targetGain - g) < 0.0004f) ? targetGain : g;

    atomic_store_explicit(&gRingWriteFrames, w + inIOBufferFrameSize, memory_order_release);

    if (atomic_exchange_explicit(&gSenderWakePending, 1, memory_order_relaxed) == 0 && gSenderSem != NULL) {
        dispatch_semaphore_signal(gSenderSem);
    }
    return noErr;
}

static OSStatus ND_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientID; (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    return noErr;
}
