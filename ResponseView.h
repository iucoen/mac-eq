#import <Cocoa/Cocoa.h>
#include <stdio.h>
#include "eq.h"

enum { FrequencyPanelHeight = 220, AdjustmentEditorHeight = 326, ToneRowHeight = 36 };

@interface ResponseView : NSView
@property(nonatomic) double toneFrequency;
@property(nonatomic) BOOL eqEnabled;
@property(nonatomic) BOOL fixedBand;
@property(nonatomic,copy) NSData *hardwareStages;
@property(nonatomic) double sampleRate;
@property(nonatomic) struct EqualizerPreset preset;
@end

@interface FIRPlotsView : NSView
@property(nonatomic) double toneFrequency;
@property(nonatomic) BOOL eqEnabled;
@property(nonatomic,copy) NSData *plot;
@property(nonatomic) double bypassTrimDB;
@property(nonatomic) struct EqualizerPreset adjustments;
@end
