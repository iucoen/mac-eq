#pragma once
#import <Foundation/Foundation.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#include <signal.h>
#include <sys/file.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <unistd.h>
#include "filter.h"

typedef struct {
    double rate;
    atomic_bool badLayout;
} Engine;

static inline OSStatus render(AudioObjectID device, const AudioTimeStamp *now,
                       const AudioBufferList *in, const AudioTimeStamp *inputTime,
                       AudioBufferList *out, const AudioTimeStamp *outputTime, void *context)
{
    (void)device; (void)now; (void)inputTime; (void)outputTime;
    Engine *engine = context;
    // Aggregate subdevice inputs come first. The single stereo tap is last.
    if (in && in->mNumberBuffers && out && out->mNumberBuffers == 1) {
        const AudioBuffer *src = &in->mBuffers[in->mNumberBuffers - 1];
        AudioBuffer *dst = &out->mBuffers[0];
        if (src->mData && dst->mData && src->mNumberChannels == 2 &&
            dst->mNumberChannels == 2 && src->mDataByteSize == dst->mDataByteSize &&
            dst->mDataByteSize % (2 * sizeof(float)) == 0) {
            filter(src->mData, dst->mData, dst->mDataByteSize / (2 * sizeof(float)), engine->rate);
            return noErr;
        }
    }
    for (UInt32 i = 0; out && i < out->mNumberBuffers; i++)
        if (out->mBuffers[i].mData)
            memset(out->mBuffers[i].mData, 0, out->mBuffers[i].mDataByteSize);
    atomic_store(&engine->badLayout, true);
    return noErr;
}

static inline void check(OSStatus status, NSString *operation)
{
    if (status)
        [NSException raise:@"AudioError" format:@"%@ failed (OSStatus %d)", operation, (int)status];
}

static inline OSStatus get(AudioObjectID id, AudioObjectPropertySelector selector,
                    AudioObjectPropertyScope scope, UInt32 size, void *value)
{
    AudioObjectPropertyAddress address = {selector, scope, kAudioObjectPropertyElementMain};
    return AudioObjectGetPropertyData(id, &address, 0, NULL, &size, value);
}

static inline AudioObjectID defaultOutput(void)
{
    AudioObjectID id = 0;
    check(get(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultOutputDevice,
              kAudioObjectPropertyScopeGlobal, sizeof(id), &id), @"Read default output");
    return id;
}

static inline void requireStereo(AudioStreamBasicDescription f)
{
    if (f.mFormatID != kAudioFormatLinearPCM || !(f.mFormatFlags & kAudioFormatFlagIsFloat) ||
        f.mBitsPerChannel != 32 || f.mChannelsPerFrame != 2 || f.mBytesPerFrame != 8)
        [NSException raise:@"AudioError" format:@"This skeleton requires interleaved stereo Float32 audio."];
}

static inline NSString *stringProperty(AudioObjectID id, AudioObjectPropertySelector selector)
{
    CFStringRef value = NULL;
    check(get(id, selector, kAudioObjectPropertyScopeGlobal, sizeof(value), &value),
          @"Read device identity");
    return CFBridgingRelease(value);
}

// Public aggregates can survive an interrupted launch. Serialize their ownership.
static inline int lockEndpoint(void)
{
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"local.audio.mac-eq.lock"];
    int fd = open(path.fileSystemRepresentation, O_RDWR | O_CREAT | O_NOFOLLOW, 0600);
    if (fd < 0 || flock(fd, LOCK_EX | LOCK_NB) != 0) {
        if (fd >= 0) close(fd);
        [NSException raise:@"AudioError" format:@"Cannot claim mac-eq output. Check for a running instance."];
    }
    return fd;
}

static inline void removeOldEndpoint(void)
{
    CFStringRef uid = CFSTR("local.audio.mac-eq.endpoint");
    AudioObjectPropertyAddress address = {kAudioHardwarePropertyTranslateUIDToDevice,
        kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    AudioObjectID id = 0;
    UInt32 size = sizeof(id);
    check(AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, sizeof(uid), &uid,
                                    &size, &id), @"Find previous mac-eq output");
    if (id) check(AudioHardwareDestroyAggregateDevice(id), @"Remove previous mac-eq output");
}
