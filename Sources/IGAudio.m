#import "IGAudio.h"
#import "IGUSB.h"
#import "IGVideo.h"
#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudio/CoreAudio.h>

enum { PCMChannels = 2, BytesPerSampleFrame = PCMChannels * sizeof(int16_t) };

typedef struct {
    AudioUnit unit;
    IGPacketQueue packets;
    IGAudioStats stats;
    UInt32 maxFrames;
    BOOL haveSampleTime;
    double firstSampleTime;
    double nextSampleTime;
} AudioInput;

static OSStatus receiveAudio(void *context, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time,
                             __unused UInt32 bus, UInt32 frames, __unused AudioBufferList *output) {
    AudioInput *input = context;
    IGPacket *packet = IGPacketQueueReserve(&input->packets);
    if (!packet || frames > input->maxFrames) {
        input->stats.droppedSamples += frames;
        return noErr;
    }

    AudioBufferList buffers = {
        .mNumberBuffers = 1,
        .mBuffers = {{PCMChannels, frames * BytesPerSampleFrame, packet->bytes}},
    };
    OSStatus status = AudioUnitRender(input->unit, flags, time, 1, frames, &buffers);
    if (status != noErr || buffers.mBuffers[0].mDataByteSize != frames * BytesPerSampleFrame) {
        ++input->stats.renderErrors;
        input->stats.droppedSamples += frames;
        return status;
    }
    if (!(time->mFlags & kAudioTimeStampHostTimeValid) || !time->mHostTime ||
        !(time->mFlags & kAudioTimeStampSampleTimeValid)) {
        ++input->stats.missingTimestamps;
        input->stats.droppedSamples += frames;
        return noErr;
    }
    if (input->haveSampleTime && fabs(time->mSampleTime - input->nextSampleTime) > 0.5) {
        ++input->stats.timestampDiscontinuities;
    }
    if (!input->haveSampleTime) {
        input->firstSampleTime = time->mSampleTime;
    }
    input->haveSampleTime = YES;
    input->nextSampleTime = time->mSampleTime + frames;
    input->stats.samples += frames;
    packet->size = frames * BytesPerSampleFrame;
    packet->samples = frames;
    packet->samplePosition = llround(time->mSampleTime - input->firstSampleTime);
    packet->timestampNS = IGHostTimeNS(time->mHostTime);
    IGPacketQueuePublish(&input->packets);
    return noErr;
}

static AudioDeviceID findIGrabberAudio(NSError **error) {
    AudioObjectPropertyAddress list = {kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal,
                                       kAudioObjectPropertyElementMain};
    UInt32 size = 0;
    OSStatus status = AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &list, 0, NULL, &size);
    NSMutableData *storage = [NSMutableData dataWithLength:size];
    if (status == noErr) {
        status = AudioObjectGetPropertyData(kAudioObjectSystemObject, &list, 0, NULL, &size, storage.mutableBytes);
    }
    if (status != noErr) {
        if (error) *error = IGError([NSString stringWithFormat:@"Could not enumerate Core Audio devices (status %d).", (int)status]);
        return kAudioObjectUnknown;
    }
    AudioDeviceID selected = kAudioObjectUnknown;
    AudioObjectPropertyAddress uidProperty = {kAudioDevicePropertyDeviceUID, kAudioObjectPropertyScopeGlobal,
                                              kAudioObjectPropertyElementMain};
    const AudioDeviceID *devices = storage.bytes;
    for (size_t i = 0; i < size / sizeof(*devices); ++i) {
        CFStringRef uid = NULL;
        UInt32 uidBytes = sizeof(uid);
        status = AudioObjectGetPropertyData(devices[i], &uidProperty, 0, NULL, &uidBytes, &uid);
        if (status != noErr || !uid) {
            continue;
        }
        NSString *deviceUID = CFBridgingRelease(uid);
        if (![deviceUID hasPrefix:@"AppleUSBAudioEngine:"] || ![deviceUID containsString:@":iGrabber Device:"]) {
            continue;
        }
        if (selected != kAudioObjectUnknown) {
            if (error) *error = IGError(@"More than one iGrabber audio input is available.");
            return kAudioObjectUnknown;
        }
        selected = devices[i];
    }
    if (selected == kAudioObjectUnknown && error) {
        *error = IGError(@"Core Audio did not expose the iGrabber Device input.");
    }
    return selected;
}

static BOOL audioOK(OSStatus status, NSString *step, NSError **error) {
    if (status != noErr && error) {
        *error = IGError([NSString stringWithFormat:@"Core Audio %@ failed (status %d).", step, (int)status]);
    }
    return status == noErr;
}

@implementation IGAudio {
    AudioInput _input;
    unsigned _sampleRate;
    BOOL _running;
    BOOL _initialized;
}

- (instancetype)initWithError:(NSError **)error {
    self = [super init];
    if (!self) {
        return nil;
    }
    AudioDeviceID device = findIGrabberAudio(error);
    if (device == kAudioObjectUnknown) {
        return nil;
    }
    AudioComponentDescription description = {kAudioUnitType_Output, kAudioUnitSubType_HALOutput,
                                             kAudioUnitManufacturer_Apple, 0, 0};
    AudioComponent component = AudioComponentFindNext(NULL, &description);
    if (!component || !audioOK(AudioComponentInstanceNew(component, &_input.unit), @"HAL creation", error)) {
        if (!component && error) *error = IGError(@"The Core Audio HAL output unit is unavailable.");
        return nil;
    }
    UInt32 enable = 1;
    UInt32 disable = 0;
    if (!audioOK(AudioUnitSetProperty(_input.unit, kAudioOutputUnitProperty_EnableIO,
                                     kAudioUnitScope_Input, 1, &enable, sizeof(enable)), @"input enable", error) ||
        !audioOK(AudioUnitSetProperty(_input.unit, kAudioOutputUnitProperty_EnableIO,
                                     kAudioUnitScope_Output, 0, &disable, sizeof(disable)), @"output disable", error) ||
        !audioOK(AudioUnitSetProperty(_input.unit, kAudioOutputUnitProperty_CurrentDevice,
                                     kAudioUnitScope_Global, 0, &device, sizeof(device)), @"device selection", error)) {
        return nil;
    }

    AudioStreamBasicDescription format = {0};
    UInt32 length = sizeof(format);
    if (!audioOK(AudioUnitGetProperty(_input.unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input,
                                     1, &format, &length), @"format query", error)) {
        return nil;
    }
    if (format.mChannelsPerFrame != PCMChannels || format.mSampleRate < 8000 || format.mSampleRate > 48000 ||
        format.mSampleRate != floor(format.mSampleRate)) {
        if (error) *error = IGError([NSString stringWithFormat:@"Unsupported input format: %u channels at %.3f Hz.",
                                    (unsigned)format.mChannelsPerFrame, format.mSampleRate]);
        return nil;
    }
    _sampleRate = (unsigned)format.mSampleRate;
    format = (AudioStreamBasicDescription){
        .mSampleRate = _sampleRate,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
        .mBytesPerPacket = BytesPerSampleFrame,
        .mFramesPerPacket = 1,
        .mBytesPerFrame = BytesPerSampleFrame,
        .mChannelsPerFrame = PCMChannels,
        .mBitsPerChannel = 16,
    };
    AURenderCallbackStruct callback = {receiveAudio, &_input};
    if (!audioOK(AudioUnitSetProperty(_input.unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output,
                                     1, &format, sizeof(format)), @"stereo PCM format selection", error) ||
        !audioOK(AudioUnitSetProperty(_input.unit, kAudioUnitProperty_ShouldAllocateBuffer, kAudioUnitScope_Output,
                                     1, &disable, sizeof(disable)), @"input buffer selection", error) ||
        !audioOK(AudioUnitSetProperty(_input.unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global,
                                     0, &callback, sizeof(callback)), @"input callback registration", error)) {
        return nil;
    }
    length = sizeof(_input.maxFrames);
    if (!audioOK(AudioUnitGetProperty(_input.unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global,
                                     0, &_input.maxFrames, &length), @"input buffer size query", error)) {
        return nil;
    }
    if (!IGPacketQueueInit(&_input.packets, 128, _input.maxFrames * BytesPerSampleFrame)) {
        if (error) *error = IGError(@"Could not allocate the stereo input queue.");
        return nil;
    }
    _initialized = audioOK(AudioUnitInitialize(_input.unit), @"initialization", error);
    return _initialized ? self : nil;
}

- (unsigned)sampleRate {
    return _sampleRate;
}

- (IGPacketQueue *)packets {
    return &_input.packets;
}

- (IGAudioStats)stats {
    return _input.stats;
}

- (BOOL)start:(NSError **)error {
    _running = audioOK(AudioOutputUnitStart(_input.unit), @"capture start", error);
    return _running;
}

- (void)stop {
    if (_running) {
        AudioOutputUnitStop(_input.unit);
        _running = NO;
    }
}

- (void)dealloc {
    [self stop];
    if (_initialized) AudioUnitUninitialize(_input.unit);
    if (_input.unit) AudioComponentInstanceDispose(_input.unit);
    IGPacketQueueDestroy(&_input.packets);
}

@end
