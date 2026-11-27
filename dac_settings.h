#pragma once
#import "audio_common.h"

typedef struct {
    AudioObjectID stream;
    AudioStreamBasicDescription previous;
    BOOL formatChanged;
    AudioObjectPropertyElement channels[2];
    Float32 levels[2];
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
    check(get(s->stream,kAudioStreamPropertyPhysicalFormat,kAudioObjectPropertyScopeGlobal,sizeof(s->previous),&s->previous),@"Read physical PCM format");
    if (isInt32Stereo(s->previous,rate)) return;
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
// Convert the device's own volume taper to attenuation relative to full scale.
static double gainAtLevel(AudioObjectID dev,UInt32 ch,Float32 scalar) {
    if (scalar<=0 || scalar>=1) return scalar<=0 ? 0 : 1;
    AudioObjectPropertyAddress a={kAudioDevicePropertyVolumeDecibels,kAudioDevicePropertyScopeOutput,ch};
    Float32 currentDB;
    UInt32 size=sizeof(currentDB);
    if (!AudioObjectGetPropertyData(dev,&a,0,NULL,&size,&currentDB) && !isnan(currentDB)) {
        AudioValueRange range;
        size=sizeof(range);
        a.mSelector=kAudioDevicePropertyVolumeRangeDecibels;
        if (!AudioObjectGetPropertyData(dev,&a,0,NULL,&size,&range) && isfinite(range.mMaximum))
            return fmin(1,pow(10,(currentDB-range.mMaximum)/20.0));
    }
    a.mSelector=kAudioDevicePropertyVolumeScalarToDecibels;
    Float32 db=scalar,fullDB=1;
    UInt32 bytes=sizeof(db);
    if (!AudioObjectGetPropertyData(dev,&a,0,NULL,&bytes,&db) &&
        !AudioObjectGetPropertyData(dev,&a,0,NULL,&bytes,&fullDB) && isfinite(fullDB) && !isnan(db))
        return fmin(1,pow(10,(db-fullDB)/20.0));
    [NSException raise:@"AudioError" format:@"Cannot determine the DAC attenuation in dB for channel %u.",ch];
    return 0;
}
static double captureVolume(AudioObjectID dev,DACSettings *s) {
    double gain=1;
    for (UInt32 ch=0;ch<=2;ch++) {
        AudioObjectPropertyAddress a={kAudioDevicePropertyVolumeScalar,kAudioDevicePropertyScopeOutput,ch};
        if (!AudioObjectHasProperty(dev,&a)) continue;
        Boolean writable=false;
        check(AudioObjectIsPropertySettable(dev,&a,&writable),@"Inspect DAC volume control");
        if (!writable) continue;
        Float32 value;
        UInt32 bytes=sizeof(value);
        check(AudioObjectGetPropertyData(dev,&a,0,NULL,&bytes,&value),@"Read DAC volume");
        s->channels[s->saved]=ch;
        s->levels[s->saved++]=value;
        gain=fmin(gain,gainAtLevel(dev,ch,value));
        if (!ch) break;
    }
    return gain;
}
static void setFullVolume(AudioObjectID dev,DACSettings *s) {
    for (unsigned i=0;i<s->saved;i++) {
        AudioObjectPropertyAddress a={kAudioDevicePropertyVolumeScalar,kAudioDevicePropertyScopeOutput,s->channels[i]};
        Float32 full=1, value=0;
        UInt32 bytes=sizeof(value);
        check(AudioObjectSetPropertyData(dev,&a,0,NULL,sizeof(full),&full),@"Set DAC output level");
        check(AudioObjectGetPropertyData(dev,&a,0,NULL,&bytes,&value),@"Check DAC volume");
        if (fabs(value-full)>.001) [NSException raise:@"AudioError" format:@"DAC did not accept full volume."];
    }
}
static void restoreDAC(AudioObjectID dev,DACSettings *s) {
    while (s->saved) {
        unsigned i=--s->saved;
        AudioObjectPropertyAddress a={kAudioDevicePropertyVolumeScalar,kAudioDevicePropertyScopeOutput,s->channels[i]};
        OSStatus status=AudioObjectSetPropertyData(dev,&a,0,NULL,sizeof(Float32),&s->levels[i]);
        if (status) NSLog(@"Restore DAC channel %u volume failed (%d)",a.mElement,status);
    }
    if (s->formatChanged) {
        @try { applyPhysicalFormat(s->stream,s->previous); }
        @catch(NSException *e) { NSLog(@"%@",e.reason); }
    }
    *s=(DACSettings){0};
}
