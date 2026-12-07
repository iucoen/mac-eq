#import <Foundation/Foundation.h>
#import <CoreAudio/CoreAudio.h>

@class WaveIR;
@interface Route : NSObject
+ (NSDictionary<NSNumber *,NSString *> *)outputs;
+ (AudioObjectID)systemOutput;
+ (BOOL)isSystemOutput;
- (void)prepare;
@property(atomic,copy,readonly) NSData *impulsePlot;
- (void)setToneFrequency:(double)hz;
- (void)setImpulse:(WaveIR *)candidate;
- (void)setBypassTrimDB:(double)db;
- (void)setPassthroughPreampDB:(double)db;
- (void)setHardwarePassthrough:(BOOL)enabled;
- (void)setEQEnabled:(BOOL)enabled;
- (double)start:(AudioObjectID)device;
- (double)start:(AudioObjectID)device volumeOverride:(NSNumber *)gain;
- (double)start:(AudioObjectID)device volumeOverride:(NSNumber *)gain rate:(double)rate;
- (BOOL)hasHardwareVolume;
- (void)setVolumePosition:(double)position;
- (double)volumeDecibelsAtPosition:(double)position;
- (double)runningRate;
@property (nonatomic,copy,readonly) NSArray<NSValue *> *rateRanges;
- (void)stopPlayback;
- (void)close;
- (BOOL)healthy;
@end
