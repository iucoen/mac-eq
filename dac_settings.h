#pragma once
#import "audio_common.h"

typedef struct {
    AudioObjectID stream;
    AudioStreamBasicDescription previous;
    BOOL formatChanged;
    AudioObjectPropertyElement channels[2];
    Float32 balance[2], originalLevels[2];
    UInt32 originalMute;
    BOOL volumeCaptured;
    BOOL hasMute;
    unsigned saved;
} DACSettings;

static BOOL isInt32Stereo(AudioStreamBasicDescription f, double rate) {
    return f.mFormatID==kAudioFormatLinearPCM && (f.mFormatFlags & kAudioFormatFlagIsSignedInteger) &&
        !(f.mFormatFlags & kAudioFormatFlagIsFloat) && f.mBitsPerChannel==32 &&
        f.mChannelsPerFrame==2 && f.mSampleRate==rate;
}
static void applyPhysicalFormat(AudioObjectID stream, AudioStreamBasicDescription f) {
    AudioObjectPropertyAddress a={kAudioStreamPropertyPhysicalFormat,kAudioObjectPropertyScopeGlobal,0};
    check(AudioObjectSetPropertyData(stream,&a,0,NULL,sizeof(f),&f),@"Set DAC physical PCM format");
    for (int i=0;i<100;i++) {
        AudioStreamBasicDescription actual={0};
        if (!get(stream,a.mSelector,a.mScope,sizeof(actual),&actual) &&
            actual.mFormatID==f.mFormatID && actual.mFormatFlags==f.mFormatFlags &&
            actual.mBitsPerChannel==f.mBitsPerChannel && actual.mSampleRate==f.mSampleRate &&
            actual.mChannelsPerFrame==f.mChannelsPerFrame) return;
        usleep(10000);
    }
    [NSException raise:@"AudioError" format:@"DAC format change timed out."];
}
static NSData *physicalFormats(AudioObjectID stream) {
    UInt32 bytes=0;
    AudioObjectPropertyAddress a=(AudioObjectPropertyAddress){kAudioStreamPropertyAvailablePhysicalFormats,kAudioObjectPropertyScopeGlobal,0};
    check(AudioObjectGetPropertyDataSize(stream,&a,0,NULL,&bytes),@"Count physical formats");
    NSMutableData *data=[NSMutableData dataWithLength:bytes];
    check(AudioObjectGetPropertyData(stream,&a,0,NULL,&bytes,data.mutableBytes),@"Read available physical formats");
    data.length=bytes;
    return data;
}
static void configureInt32(AudioObjectID dev, double rate, DACSettings *s) {
    AudioObjectPropertyAddress a={kAudioDevicePropertyStreams,kAudioDevicePropertyScopeOutput,0};
    UInt32 bytes=0;
    check(AudioObjectGetPropertyDataSize(dev,&a,0,NULL,&bytes),@"Count DAC output streams");
    if (bytes!=sizeof(AudioObjectID)) [NSException raise:@"AudioError" format:@"A single stereo DAC output stream is required."];
    check(AudioObjectGetPropertyData(dev,&a,0,NULL,&bytes,&s->stream),@"Read DAC output stream");
    AudioStreamBasicDescription current={0};
    check(get(s->stream,kAudioStreamPropertyPhysicalFormat,kAudioObjectPropertyScopeGlobal,sizeof(current),&current),@"Read physical PCM format");
    if (!s->previous.mFormatID) s->previous=current;
    if (isInt32Stereo(current,rate)) return;
    NSData *data=physicalFormats(s->stream);
    const AudioStreamRangedDescription *formats=data.bytes;
    for (unsigned i=0;i<data.length/sizeof(*formats);i++) {
        AudioStreamBasicDescription f=formats[i].mFormat;
        f.mSampleRate=rate;
        if (isInt32Stereo(f,rate) && rate>=formats[i].mSampleRateRange.mMinimum && rate<=formats[i].mSampleRateRange.mMaximum) {
            s->formatChanged=YES;
            applyPhysicalFormat(s->stream,f);
            return;
        }
    }
    [NSException raise:@"AudioError" format:@"DAC has no 32-bit signed integer stereo format at %.0f Hz.",rate];
}
static BOOL writableOutput(AudioObjectID dev, AudioObjectPropertySelector selector, UInt32 channel) {
    AudioObjectPropertyAddress a={selector,kAudioDevicePropertyScopeOutput,channel};
    Boolean writable=false;
    return AudioObjectHasProperty(dev,&a) && !AudioObjectIsPropertySettable(dev,&a,&writable) && writable;
}

static BOOL readOutputLevel(AudioObjectID dev, UInt32 channel, Float32 *level) {
    if (!writableOutput(dev,kAudioDevicePropertyVolumeScalar,channel)) return NO;
    AudioObjectPropertyAddress a={kAudioDevicePropertyVolumeScalar,kAudioDevicePropertyScopeOutput,channel};
    UInt32 bytes=sizeof(*level);
    return AudioObjectGetPropertyData(dev,&a,0,NULL,&bytes,level)==noErr &&
           bytes==sizeof(*level) && isfinite(*level) && *level>=0 && *level<=1;
}

static double captureVolume(AudioObjectID dev,DACSettings *s) {
    Float32 levels[2];
    if (readOutputLevel(dev,0,&levels[0])) {
        s->channels[0]=0;
        s->saved=1;
    } else if (readOutputLevel(dev,1,&levels[0]) && readOutputLevel(dev,2,&levels[1])) {
        s->channels[0]=1;
        s->channels[1]=2;
        s->saved=2;
    } else return 1;
    double position=s->saved==2 ? fmax(levels[0],levels[1]) : levels[0];
    for (unsigned i=0;i<s->saved;i++) {
        s->originalLevels[i]=levels[i];
        s->balance[i]=position ? levels[i]/position : 1;
    }
    UInt32 muted=0;
    s->hasMute=writableOutput(dev,kAudioDevicePropertyMute,0) &&
        !get(dev,kAudioDevicePropertyMute,kAudioDevicePropertyScopeOutput,sizeof(muted),&muted);
    if (!s->hasMute) muted=0;
    s->originalMute=muted;
    s->volumeCaptured=YES;
    return muted ? 0 : position;
}

static void restoreDAC(AudioObjectID dev,DACSettings *s) {
    if (s->formatChanged) {
        @try { applyPhysicalFormat(s->stream,s->previous); }
        @catch(NSException *e) { NSLog(@"%@",e.reason); }
    }
    if (s->volumeCaptured) {
        for (unsigned i=0;i<s->saved;i++) {
            AudioObjectPropertyAddress a={kAudioDevicePropertyVolumeScalar,kAudioDevicePropertyScopeOutput,s->channels[i]};
            OSStatus err=AudioObjectSetPropertyData(dev,&a,0,NULL,sizeof(Float32),&s->originalLevels[i]);
            if (err) NSLog(@"Restore DAC channel %u volume failed (%d)",a.mElement,err);
        }
        if (s->hasMute) {
            AudioObjectPropertyAddress a={kAudioDevicePropertyMute,kAudioDevicePropertyScopeOutput,0};
            OSStatus err=AudioObjectSetPropertyData(dev,&a,0,NULL,sizeof(UInt32),&s->originalMute);
            if (err) NSLog(@"Restore DAC mute failed (%d)",err);
        }
    }
    *s=(DACSettings){0};
}
