#import <Foundation/Foundation.h>
#import <CoreAudio/CoreAudio.h>

@interface Route : NSObject
+ (NSDictionary<NSNumber *,NSString *> *)outputs;
+ (AudioObjectID)systemOutput;
+ (BOOL)isSystemOutput;
- (void)prepare;
- (double)start:(AudioObjectID)device;
- (double)start:(AudioObjectID)device volumeOverride:(NSNumber *)gain;
- (double)start:(AudioObjectID)device volumeOverride:(NSNumber *)gain rate:(double)rate;
- (double)runningRate;
@property (nonatomic,copy,readonly) NSArray<NSValue *> *rateRanges;
- (void)stopPlayback;
- (void)close;
- (BOOL)healthy;
@end
