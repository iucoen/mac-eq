#import "WaveIR.h"
#include <float.h>
#import <AudioToolbox/AudioToolbox.h>
#import "audio_common.h"

@implementation WaveIR {
    NSData *samples;
    double sourceRate;
    BOOL nativeUnity;
}
+ (instancetype)unity {
    WaveIR *ir=[WaveIR new];
    float64x2_t taps={1,1};
    ir->samples=[NSData dataWithBytes:&taps length:sizeof(taps)];
    ir->sourceRate=48000;
    ir->nativeUnity=YES;
    return ir;
}
+ (instancetype)read:(NSURL *)url {
    ExtAudioFileRef file=NULL;
    check(ExtAudioFileOpenURL((__bridge CFURLRef)url,&file),@"Open impulse response");
    @try {
        AudioFileID audioFile=NULL;
        UInt32 size=sizeof(audioFile);
        check(ExtAudioFileGetProperty(file,kExtAudioFileProperty_AudioFile,&size,&audioFile),@"Read WAV container");
        AudioFileTypeID kind=0;
        size=sizeof(kind);
        check(AudioFileGetProperty(audioFile,kAudioFilePropertyFileFormat,&size,&kind),@"Identify WAV container");
        AudioStreamBasicDescription disk={0};
        size=sizeof(disk);
        check(ExtAudioFileGetProperty(file,kExtAudioFileProperty_FileDataFormat,&size,&disk),@"Read WAV format");
        if (kind!=kAudioFileWAVEType || (disk.mChannelsPerFrame!=1 && disk.mChannelsPerFrame!=2) ||
            (disk.mSampleRate!=44100 && disk.mSampleRate!=48000))
            [NSException raise:@"ImpulseResponse" format:@"Choose a mono or stereo WAV at 44.1 or 48 kHz."];
        SInt64 frames=0;
        size=sizeof(frames);
        check(ExtAudioFileGetProperty(file,kExtAudioFileProperty_FileLengthFrames,&size,&frames),@"Read WAV length");
        if (frames<=0 || frames>4194304) [NSException raise:@"ImpulseResponse" format:@"Impulse must contain 1–4,194,304 frames."];
        UInt32 channels=disk.mChannelsPerFrame;
        AudioStreamBasicDescription client={.mSampleRate=disk.mSampleRate,.mFormatID=kAudioFormatLinearPCM,
            .mFormatFlags=kAudioFormatFlagsNativeFloatPacked,.mBitsPerChannel=64,.mFramesPerPacket=1,
            .mChannelsPerFrame=channels,.mBytesPerFrame=channels*sizeof(double),.mBytesPerPacket=channels*sizeof(double)};
        check(ExtAudioFileSetProperty(file,kExtAudioFileProperty_ClientDataFormat,sizeof(client),&client),@"Set WAV decoder format");
        NSMutableData *data=[NSMutableData dataWithLength:(size_t)frames*sizeof(float64x2_t)];
        float64x2_t *dst=data.mutableBytes;
        double chunk[2048];
        for (SInt64 offset=0;offset<frames;) {
            UInt32 n=(UInt32)MIN(1024,frames-offset);
            AudioBufferList buffers={1,{{channels,n*client.mBytesPerFrame,chunk}}};
            check(ExtAudioFileRead(file,&n,&buffers),@"Decode WAV taps");
            if (!n) [NSException raise:@"ImpulseResponse" format:@"Unexpected end of WAV."];
            for (UInt32 i=0;i<n;i++) {
                double l=chunk[i*channels],r=chunk[i*channels+channels-1];
                if (!isfinite(l)||!isfinite(r)) [NSException raise:@"ImpulseResponse" format:@"WAV contains non-finite taps."];
                dst[offset+i]=(float64x2_t){l,r};
            }
            offset+=n;
        }
        WaveIR *ir=[WaveIR new]; ir->samples=data; ir->sourceRate=disk.mSampleRate;
        return ir;
    } @finally { ExtAudioFileDispose(file); }
}
// Store source-rate stereo pairs in native little-endian IEEE float32.
- (NSDictionary *)snapshot {
    NSUInteger count=samples.length/sizeof(double);
    const double *src=samples.bytes;
    NSMutableData *data=[NSMutableData dataWithLength:count*sizeof(float)];
    float *dst=data.mutableBytes;
    for (NSUInteger i=0;i<count;i++) {
        if (fabs(src[i])>FLT_MAX) return nil;
        dst[i]=(float)src[i];
    }
    return @{@"rate":@(sourceRate), @"f32le":data, @"nativeUnity":@(nativeUnity)};
}
+ (instancetype)fromSnapshot:(NSDictionary *)snapshot {
    if (![snapshot isKindOfClass:NSDictionary.class] ||
        ![snapshot[@"rate"] isKindOfClass:NSNumber.class]) return nil;
    double rate=[snapshot[@"rate"] doubleValue];
    NSData *data=snapshot[@"f32le"];
    size_t stride=2*sizeof(float);
    if ((rate!=44100 && rate!=48000) || ![data isKindOfClass:NSData.class] ||
        !data.length || data.length%stride || data.length/stride>4194304) return nil;
    NSMutableData *decoded=[NSMutableData dataWithLength:data.length/stride*sizeof(float64x2_t)];
    double *dst=decoded.mutableBytes;
    for (NSUInteger i=0;i<data.length/sizeof(float);i++) {
        float tap;
        memcpy(&tap,(const char *)data.bytes+i*sizeof(tap),sizeof(tap));
        if (!isfinite(tap)) return nil;
        dst[i]=tap;
    }
    if ([snapshot[@"nativeUnity"] isEqual:@YES] && data.length==stride && dst[0]==1 && dst[1]==1) return [WaveIR unity];
    WaveIR *ir=[WaveIR new]; ir->sourceRate=rate; ir->samples=decoded;
    return ir;
}
- (double)sourceRate { return sourceRate; }
- (struct fir_stream *)newStreamAtRate:(double)rate {
    struct fir_stream *s=fir_create(samples.bytes,samples.length/sizeof(float64x2_t),nativeUnity ? rate : sourceRate,rate);
    if (!s) [NSException raise:@"ImpulseResponse" format:@"Could not prepare this impulse at %.0f Hz (filter size or memory limit).",rate];
    return s;
}
@end
