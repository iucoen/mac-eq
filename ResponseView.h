#import <Cocoa/Cocoa.h>
#include <stdio.h>
#include "eq.h"

enum { FrequencyPanelHeight = 220, ShelfEditorHeight = 98 };

@interface ResponseView : NSView
@property(nonatomic) BOOL eqEnabled;
@property(nonatomic) BOOL fixedBand;
@property(nonatomic,copy) NSData *hardwareStages;
@property(nonatomic) double sampleRate;
@property(nonatomic) struct EqualizerPreset preset;
@end

@interface FIRPlotsView : NSView
@property(nonatomic) BOOL eqEnabled;
@property(nonatomic,copy) NSData *plot;
@property(nonatomic) double bypassTrimDB;
@property(nonatomic) struct EqualizerPreset shelves;
@end
