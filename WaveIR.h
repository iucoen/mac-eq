#import <Foundation/Foundation.h>
#import "fir.h"

@interface WaveIR : NSObject
- (double)sourceRate;
- (NSDictionary *)snapshot;
+ (instancetype)fromSnapshot:(NSDictionary *)snapshot;
+ (instancetype)unity;
+ (instancetype)read:(NSURL *)url;
- (struct fir_stream *)newStreamAtRate:(double)rate;
@end
