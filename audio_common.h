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
#include "output_dsp.h"
#include "fir.h"

typedef struct FIRSwap {
    struct fir_stream *stream;
    size_t warmup, fadeLength, faded;
    struct FIRSwap *next;
} FIRSwap;

typedef struct {
    double rate;
    atomic_bool hardwarePassthrough;
    _Atomic double passthroughTrim;
    atomic_bool badLayout;
    atomic_uint inputGapBlocks;
    size_t mismatchedFrames;
    struct fir_stream *fir;
    _Atomic(FIRSwap *) pending, retired;
    FIRSwap *transition;
    atomic_bool eqEnabled;
    _Atomic double bypassMultiplier;
} Engine;

static inline void renderEQPath(struct fir_stream *fir, const float *input, float *output,
                                size_t frames, bool enabled, double trim)
{
    if (fir) fir_process(fir,input,output,frames,enabled,trim);
    else memcpy(output,input,2*frames*sizeof(*output));
}

// Only the audio callback owns transition and fir while playback is running.
static inline void renderEQ(Engine *engine, const float *input, float *output, size_t frames)
{
    if (!engine->transition && atomic_load(&engine->pending)) {
        engine->transition=atomic_exchange(&engine->pending,NULL);
    }
    FIRSwap *swap=engine->transition;
    bool enabled=atomic_load(&engine->eqEnabled);
    double trim=atomic_load(&engine->bypassMultiplier);
    while (swap && frames) {
        float incoming[2*512];
        size_t n=MIN(frames,512);
        if (swap->stream || engine->fir)
            renderEQPath(swap->stream,input,incoming,n,enabled,trim);
        renderEQPath(engine->fir,input,output,n,enabled,trim);
        // A rapid reversal can cancel an unstarted FIR.
        if (!swap->stream && !engine->fir) swap->faded=swap->fadeLength;
        for (size_t i=0;(swap->stream || engine->fir) && i<n;i++) {
            if (swap->warmup) { --swap->warmup; continue; }
            if (swap->faded<swap->fadeLength) ++swap->faded;
            double mix=(double)swap->faded/swap->fadeLength;
            for (size_t ch=0;ch<2;ch++) {
                size_t j=2*i+ch;
                output[j]+=(incoming[j]-output[j])*mix;
            }
        }
        input+=2*n; output+=2*n; frames-=n;
        if (swap->faded==swap->fadeLength) {
            struct fir_stream *previous=engine->fir;
            engine->fir=swap->stream;
            swap->stream=previous;
            engine->transition=NULL;
            // The control queue frees completed swaps outside the callback.
            swap->next=atomic_load(&engine->retired);
            while (!atomic_compare_exchange_weak(&engine->retired,&swap->next,swap)) {}
            swap=NULL;
        }
    }
    if (frames) renderEQPath(engine->fir,input,output,frames,enabled,trim);
}

static inline OSStatus render(AudioObjectID device, const AudioTimeStamp *now,
                       const AudioBufferList *in, const AudioTimeStamp *inputTime,
                       AudioBufferList *out, const AudioTimeStamp *outputTime, void *context)
{
    (void)device; (void)now; (void)inputTime; (void)outputTime;
    Engine *engine = context;
    const size_t stride=2*sizeof(float);
    AudioBuffer *dst=out && out->mNumberBuffers==1 ? &out->mBuffers[0] : NULL;
    if (dst && dst->mNumberChannels==2 && dst->mDataByteSize%stride==0) {
        size_t frames=dst->mDataByteSize/stride;
        if (!frames || !dst->mData) return noErr;
        // The stereo tap is last, after any aggregate subdevice inputs.
        const AudioBuffer *src=in && in->mNumberBuffers ? &in->mBuffers[in->mNumberBuffers-1] : NULL;
        bool present=src && src->mData && src->mDataByteSize;
        bool stereo=present && src->mNumberChannels==2 && src->mDataByteSize%stride==0;
        size_t available=stereo ? MIN(frames,src->mDataByteSize/stride) : 0;
        // Idle taps may supply no input indefinitely. Recover only from a
        // sustained mismatch in nonempty buffers (one second of DAC time).
        if (present && (!stereo || src->mDataByteSize!=dst->mDataByteSize)) {
            engine->mismatchedFrames+=frames;
            if (engine->mismatchedFrames>=engine->rate) atomic_store(&engine->badLayout,true);
        } else engine->mismatchedFrames=0;
        float *output=dst->mData;
        if (atomic_load(&engine->hardwarePassthrough)) {
            if (available) memmove(output,src->mData,available*stride);
            memset(output+2*available,0,(frames-available)*stride);
            double trim=atomic_load(&engine->passthroughTrim);
            if (trim!=1) for (size_t i=0;i<2*available;i++) output[i]*=trim;
            output_volume_apply(output,frames,engine->rate);
            return noErr;
        }
        if (available) renderEQ(engine,src->mData,output,available);
        if (available<frames) {
            static const float silence[512*2]={0};
            atomic_fetch_add_explicit(&engine->inputGapBlocks,1,memory_order_relaxed);
            for (size_t offset=available;offset<frames;) {
                size_t n=MIN(frames-offset,512);
                renderEQ(engine,silence,output+2*offset,n);
                offset+=n;
            }
        }
        parametric_eq_process(output,output,frames,engine->rate);
        output_volume_apply(output,frames,engine->rate);
        return noErr;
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
