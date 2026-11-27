#import <Cocoa/Cocoa.h>
#include <stdio.h>
#include "eq.h"

@interface ResponseView : NSView
@property(nonatomic) double sampleRate;
@property(nonatomic) struct EqualizerPreset preset;
@end
