#import <Foundation/Foundation.h>
#import "eq.h"

@interface WalkPlayDevice : NSObject
@property(nonatomic, readonly) NSUInteger bandCount;
+ (instancetype)deviceForOutputName:(NSString *)name;
- (NSData *)readProfile;
- (NSString *)encodePreset:(struct EqualizerPreset)preset profile:(NSData **)encoded;
- (NSString *)writeProfile:(NSData *)profile;
@end

// Ten padded coefficient/metadata blocks followed by the signed gain register.
BOOL WalkPlayReadBand(NSData *profile, unsigned slot, struct EqualizerFilterParameter *band, BOOL *enabled);
struct EqualizerPreset WalkPlayDecodeProfile(NSData *profile);
NSData *WalkPlayFilterStages(NSData *profile);
