#import "WalkPlayProfile.h"
#import <Cocoa/Cocoa.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Security/Security.h>
#import <IOKit/hidsystem/ev_keymap.h>
#import "route.h"
#import "WaveIR.h"
#import "ResponseView.h"
#import "output_dsp.h"
#include <math.h>

enum { Bands = 10 };
typedef NS_ENUM(NSInteger, EQModeIndex) { FixedBandIndex, ParametricIndex, ConvolutionIndex };
static const unsigned frequencies[Bands] = {31,63,125,250,500,1000,2000,4000,8000,16000};
static const unsigned fixedFrequencies[Bands]={31,62,125,250,500,1000,2000,4000,8000,16000};

// Normalize incoming rows to slider order, rejecting missing or duplicate bands.
static BOOL fixedBandRows(struct EqualizerFilterParameter *rows, int count, bool *switches) {
    if (count!=Bands) return NO;
    struct EqualizerFilterParameter ordered[Bands]={0};
    bool orderedSwitches[Bands]={0};
    for (int i=0;i<count;i++) {
        struct EqualizerFilterParameter band=rows[i];
        int j=0;
        while (j<Bands && fixedFrequencies[j]!=band.fc) j++;
        if (j==Bands || ordered[j].fc || band.type!=PEAKING || band.q!=1.41f ||
            !isfinite(band.gain) || fabs(band.gain)>12) return NO;
        ordered[j]=band;
        if (switches) orderedSwitches[j]=switches[i];
    }
    memcpy(rows,ordered,sizeof(ordered));
    if (switches) memcpy(switches,orderedSwitches,sizeof(orderedSwitches));
    return YES;
}
static NSData *currentBuildHash(void) {
    SecCodeRef code=NULL;
    if (SecCodeCopySelf(kSecCSDefaultFlags,&code)!=errSecSuccess) return nil;
    CFDictionaryRef info=NULL;
    OSStatus result=SecCodeCopySigningInformation(code,kSecCSDefaultFlags,&info);
    CFRelease(code);
    NSDictionary *signature=CFBridgingRelease(info);
    return result==errSecSuccess ? signature[(__bridge NSString *)kSecCodeInfoUnique] : nil;
}

static NSImage *menuResponseIcon(void) {
    NSImage *image=[NSImage imageWithSize:NSMakeSize(22,16) flipped:YES drawingHandler:^BOOL(NSRect rect) {
        (void)rect;
        NSBezierPath *curve=[NSBezierPath bezierPath];
        [curve moveToPoint:NSMakePoint(1,7.5)];
        [curve curveToPoint:NSMakePoint(9,10) controlPoint1:NSMakePoint(4,8.4) controlPoint2:NSMakePoint(6,10.6)];
        [curve curveToPoint:NSMakePoint(15,3.5) controlPoint1:NSMakePoint(12,10) controlPoint2:NSMakePoint(13,3.5)];
        [curve curveToPoint:NSMakePoint(18,11.5) controlPoint1:NSMakePoint(16.7,3.5) controlPoint2:NSMakePoint(17,11.5)];
        [curve curveToPoint:NSMakePoint(21,12) controlPoint1:NSMakePoint(19.2,11.5) controlPoint2:NSMakePoint(19.2,8)];
        curve.lineWidth=1.8;
        curve.lineCapStyle=NSLineCapStyleRound;
        [NSColor.blackColor setStroke];
        [curve stroke];
        return YES;
    }];
    image.template=YES;
    return image;
}

static NSArray *types(void) { return @[@"Peak",@"Low pass",@"High pass",@"Band pass",@"Low shelf",@"High shelf",@"Notch",@"All pass"]; }

static NSTextField *label(NSView *view, NSString *text, NSRect rect) {
    NSTextField *field = [NSTextField labelWithString:text];
    field.frame = rect;
    [view addSubview:field];
    return field;
}
static NSTextField *number(NSView *v, NSRect rect, id target) {
    NSTextField *f = [[NSTextField alloc] initWithFrame:rect];
    f.target = target;
    f.action = @selector(commit:);
    f.alignment = NSTextAlignmentRight;
    [v addSubview:f];
    return f;
}
static NSSlider *slider(NSView *v, NSRect rect, id target) {
    NSSlider *s = [NSSlider sliderWithValue:0 minValue:-24 maxValue:24 target:target action:@selector(slide:)];
    s.frame = rect;
    s.continuous = YES;
    [v addSubview:s];
    return s;
}
static double gainStepDB(double value) {
    return fmin(0,round(value*10)/10);
}
static BOOL valid(struct EqualizerFilterParameter p) {
    return p.type >= PEAKING && p.type <= ALL_PASS && p.fc > 0 && p.fc <= 384000 &&
           isfinite(p.gain) && fabs(p.gain) <= 120 && EqualizerValidQ(p.q);
}
static BOOL readNumber(NSTextField *field,double *value) {
    NSScanner *scan = [NSScanner scannerWithString:field.stringValue];
    return [scan scanDouble:value] && scan.isAtEnd && isfinite(*value);
}

// A knobless volume track, retaining NSSlider's tracking and accessibility.
@interface HUDVolumeCell : NSSliderCell
@end
enum { EQOff, EQOn, EQDevice };

@implementation HUDVolumeCell
- (void)drawBarInside:(NSRect)rect flipped:(BOOL)flipped {
    (void)flipped;
    NSRect track=NSMakeRect(NSMinX(rect),NSMidY(rect)-2,NSWidth(rect),4);
    [[NSColor.whiteColor colorWithAlphaComponent:.25] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:track xRadius:2 yRadius:2] fill];
    track.size.width *= (self.doubleValue-self.minValue)/(self.maxValue-self.minValue);
    [NSColor.whiteColor setFill];
    [[NSBezierPath bezierPathWithRoundedRect:track xRadius:2 yRadius:2] fill];
}
- (void)drawKnob:(NSRect)rect { (void)rect; }
@end

@interface App : NSObject <NSApplicationDelegate,NSTextFieldDelegate,NSMenuDelegate,NSTableViewDataSource>
@end
@implementation App {
    NSWindow *window;
    NSStatusItem *eqStatus;
    NSSwitch *menuEQ, *toneSwitch;
    NSSlider *toneSlider;
    NSTextField *toneValue;
    NSSlider *menuVolume;
    BOOL statusMenuOpen;
    NSPanel *volumeHUD;
    NSSlider *hudSlider;
    NSTimer *hideHUD;
    NSButton *load, *save;
    NSTextField *tapInfo, *bypassLabel, *bypassValue;
    NSSlider *bypassSlider;
    double bypassTrimDB;
    ResponseView *response;
    FIRPlotsView *firPlots;
    NSMutableArray<NSView *> *editorControls;
    NSPopUpButton *mode;
    WaveIR *lastImpulse;
    NSString *impulseTitle, *parametricName, *convolutionName;
    BOOL parametricConfigured, restoreParametricEnable, previousParametricEnable;
    BOOL convolutionMode, fixedBand;
    NSView *fixedEditor;
    NSMutableArray<NSView *> *bandTable;
    NSSlider *fixedSliders[Bands];
    NSTextField *fixedValues[Bands];
    NSMutableDictionary *biquadDrafts, *biquadNames;
    NSPopUpButton *presetMenu;
    NSDictionary *library;
    NSURL *libraryURL;
    NSArray<NSString *> *editingNames;
    NSMutableDictionary *manualBands;
    WaveIR *manualImpulse;
    NSString *manualImpulseTitle;
    float manualBypass;
    NSString *currentPreset;
    NSPopUpButton *rates;
    NSTextField *volumeText;
    NSSlider *volume;
    NSButton *releaseButton, *muteButton;
    BOOL checkedAccessibilityForDAC;
    CFMachPortRef keyTap;
    CFRunLoopSourceRef keySource;
    double beforeMute;
    NSPopUpButton *outputs, *type[Bands];
    NSTextField *hardwareType[Bands];
    NSButton *enabled[Bands];
    BOOL softwareEQ;
    NSSlider *gain[Bands], *preampSlider;
    NSTextField *hz[Bands], *q[Bands], *db[Bands], *preampField, *status;
    struct EqualizerFilterParameter bands[Bands];
    BOOL active[Bands], busy;
    NSView *adjustmentEditor;
    NSPopUpButton *adjustmentType[Bands];
    NSButton *adjustmentOn[Bands];
    NSTextField *adjustmentHz[Bands], *adjustmentDB[Bands], *adjustmentQ[Bands];
    NSSlider *adjustmentGain[Bands];
    struct EqualizerFilterParameter adjustmentBands[Bands];
    NSDictionary *manualAdjustments;
    double adjustmentTrim, bypassReference;
    float preamp;
    BOOL useImpulseReference;
    Route *route;
    NSNumber *selected;
    NSData *deviceProfile, *writtenProfile;
    NSSegmentedControl *eqControl;
    BOOL hardwareEnabled;
    NSNumber *hardwareDevice;
    WalkPlayDevice *walkPlay;
    NSData *offloadedProfile;
    NSString *offloadedName;
    BOOL showingOffload;
    double heldPreampDB;
    NSDictionary *devices;
    dispatch_queue_t audioQueue;
    NSTimer *timer;
}
- (BOOL)handleMediaEvent:(NSEvent *)event {
    if (event.type!=NSEventTypeSystemDefined || event.subtype!=8) return NO;
    unsigned data=(unsigned)event.data1;
    unsigned key=data>>16;
    if (key!=NX_KEYTYPE_SOUND_UP && key!=NX_KEYTYPE_SOUND_DOWN && key!=NX_KEYTYPE_MUTE) return NO;
    if (![Route isSystemOutput]) return NO;
    if (!volume.enabled) return YES;
    unsigned state=(data>>8)&255;
    if (state==NX_KEYUP) return YES;
    if (state!=NX_KEYDOWN) return NO;
    double level=volume.doubleValue;
    if (key==NX_KEYTYPE_MUTE) {
        if (data & 1) return YES;
        [self toggleMute:nil];
    } else {
        level += key==NX_KEYTYPE_SOUND_UP ? 1.0/16 : -1.0/16;
        volume.doubleValue=fmax(volume.minValue,fmin(volume.maxValue,level));
        [self applyVolume:volume];
    }
    if (!window.isKeyWindow && !statusMenuOpen) [self showVolumeHUD];
    return YES;
}
static CGEventRef mediaKeyCallback(CGEventTapProxy proxy,CGEventType type,CGEventRef event,void *context) {
    (void)proxy;
    App *app=(__bridge App *)context;
    if (type==kCGEventTapDisabledByTimeout || type==kCGEventTapDisabledByUserInput) {
        if (app->keyTap) CGEventTapEnable(app->keyTap,true);
        return event;
    }
    @autoreleasepool {
        if (type==(CGEventType)NSEventTypeSystemDefined && [app handleMediaEvent:[NSEvent eventWithCGEvent:event]]) return NULL;
    }
    return event;
}
- (void)stopKeys {
    if (keySource) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(),keySource,kCFRunLoopCommonModes);
        CFRelease(keySource); keySource=NULL;
    }
    if (keyTap) { CFMachPortInvalidate(keyTap); CFRelease(keyTap); keyTap=NULL; }
}
- (void)startKeysIfAuthorized {
    if (keyTap || !selected || !AXIsProcessTrusted()) return;
    keyTap=CGEventTapCreate(kCGSessionEventTap,kCGHeadInsertEventTap,kCGEventTapOptionDefault,
        CGEventMaskBit(NSEventTypeSystemDefined),mediaKeyCallback,(__bridge void *)self);
    if (!keyTap) return;
    keySource=CFMachPortCreateRunLoopSource(NULL,keyTap,0);
    CFRunLoopAddSource(CFRunLoopGetMain(),keySource,kCFRunLoopCommonModes);
    CGEventTapEnable(keyTap,true);

}
- (void)showVolumeHUD {
    if (!volumeHUD) {
        NSRect frame=NSMakeRect(0,0,286,44);
        volumeHUD=[[NSPanel alloc] initWithContentRect:frame
            styleMask:NSWindowStyleMaskBorderless|NSWindowStyleMaskNonactivatingPanel
            backing:NSBackingStoreBuffered defer:NO];
        volumeHUD.opaque=NO;
        volumeHUD.backgroundColor=NSColor.clearColor;
        volumeHUD.becomesKeyOnlyIfNeeded=YES;
        volumeHUD.hidesOnDeactivate=NO;
        volumeHUD.level=NSStatusWindowLevel;
        volumeHUD.collectionBehavior=NSWindowCollectionBehaviorCanJoinAllSpaces|NSWindowCollectionBehaviorFullScreenAuxiliary;
        NSVisualEffectView *background=[[NSVisualEffectView alloc] initWithFrame:frame];
        background.material=NSVisualEffectMaterialHUDWindow;
        background.blendingMode=NSVisualEffectBlendingModeBehindWindow;
        background.state=NSVisualEffectStateActive;
        background.wantsLayer=YES;
        background.layer.cornerRadius=14;
        background.layer.masksToBounds=YES;
        volumeHUD.contentView=background;
        for (int side=0;side<2;side++) {
            NSString *symbol=side ? @"speaker.wave.3.fill" : @"speaker.fill";
            NSImageView *icon=[NSImageView imageViewWithImage:[NSImage imageWithSystemSymbolName:symbol accessibilityDescription:nil]];
            icon.frame=NSMakeRect(side ? 253 : 12,12,21,20);
            icon.contentTintColor=NSColor.whiteColor;
            [background addSubview:icon];
        }
        hudSlider=[[NSSlider alloc] initWithFrame:NSMakeRect(34,10,217,24)];
        hudSlider.cell=[HUDVolumeCell new];
        hudSlider.minValue=volume.minValue;
        hudSlider.maxValue=volume.maxValue;
        hudSlider.target=self;
        hudSlider.action=@selector(adjustHUDVolume:);
        hudSlider.continuous=YES;
        hudSlider.accessibilityLabel=@"Playback volume";
        [background addSubview:hudSlider];
    }
    hudSlider.doubleValue=volume.doubleValue;
    NSStatusBarButton *button=eqStatus.button;
    NSWindow *menuWindow=button.window;
    NSScreen *display=menuWindow.screen ?: NSScreen.mainScreen;
    if (!display) return;
    NSRect visible=display.visibleFrame;
    NSRect anchor=menuWindow ? [menuWindow convertRectToScreen:[button convertRect:button.bounds toView:nil]]
                             : NSMakeRect(NSMaxX(visible),NSMaxY(visible),0,0);
    NSSize size=volumeHUD.frame.size;
    CGFloat x=NSMidX(anchor)-size.width/2;
    x=MAX(NSMinX(visible)+4,MIN(x,NSMaxX(visible)-size.width-4));
    CGFloat top=MIN(NSMinY(anchor),NSMaxY(visible))-4;
    [volumeHUD setFrameOrigin:NSMakePoint(x,top-size.height)];
    [volumeHUD orderFrontRegardless];
    [button highlight:YES];
    [hideHUD invalidate];
    hideHUD=[NSTimer scheduledTimerWithTimeInterval:1 repeats:NO block:^(NSTimer *unused) {
        (void)unused;
        [self->volumeHUD orderOut:nil];
        [self->eqStatus.button highlight:NO];
    }];
}
- (void)adjustHUDVolume:(NSSlider *)sender {
    if (!volume.enabled) return;
    volume.doubleValue=sender.doubleValue;
    [self adjustVolume:volume];
    [self showVolumeHUD];
}
- (void)toggleMenuBarEQ:(id)sender {
    if (eqControl.enabled && !hardwareEnabled) {
        softwareEQ=[sender state]==NSControlStateValueOn;
        [self publish];
    }
}
- (void)adjustMenuVolume:(NSSlider *)sender {
    if (!volume.enabled) return;
    volume.doubleValue=sender.doubleValue;
    [self adjustVolume:volume];
}
- (void)openSettings:(id)sender {
    // A status menu temporarily owns focus. Present Settings after menu tracking ends.
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(presentSettingsWindow) object:nil];
    [self performSelector:@selector(presentSettingsWindow) withObject:nil afterDelay:0
                  inModes:@[NSDefaultRunLoopMode]];
}
- (void)presentSettingsWindow {
    [NSApp activateIgnoringOtherApps:YES];
    if (window.miniaturized) [window deminiaturize:nil];
    [window makeKeyAndOrderFront:nil];
}
- (void)checkAccessibilityForBuild {
    if (checkedAccessibilityForDAC || !selected) return;
    checkedAccessibilityForDAC=YES;
    NSString *key=@"AccessibilityBuildHash";
    NSUserDefaults *prefs=NSUserDefaults.standardUserDefaults;
    NSData *hash=currentBuildHash();
    NSData *previous=[prefs dataForKey:key];
    if (AXIsProcessTrusted()) {
        if (hash) [prefs setObject:hash forKey:key];
        [self startKeysIfAuthorized];
        return;
    }
    void (^prompt)(void)=^{
        if (!AXIsProcessTrusted())
            AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{(__bridge NSString *)kAXTrustedCheckOptionPrompt:@YES});
    };
    if (!hash || [hash isEqual:previous]) {
        prompt();
        return;
    }
    // A missing marker includes upgrades from builds that never recorded a hash.
    NSTask *reset=[NSTask new];
    reset.executableURL=[NSURL fileURLWithPath:@"/usr/bin/tccutil"];
    reset.arguments=@[@"reset",@"Accessibility",NSBundle.mainBundle.bundleIdentifier];
    reset.terminationHandler=^(NSTask *task) {
        dispatch_async(dispatch_get_main_queue(),^{
            if (task.terminationStatus==0) [prefs setObject:hash forKey:key];
            else NSLog(@"Accessibility reset exited with status %d",task.terminationStatus);
            prompt();
        });
    };
    NSError *error=nil;
    if (![reset launchAndReturnError:&error]) {
        NSLog(@"Could not reset Accessibility: %@",error.localizedDescription);
        prompt();
    }
}
- (void)selectRecent:(NSMenuItem *)item {
    NSDictionary *profile=item.representedObject;
    if (hardwareEnabled) return;
    if (!mode.enabled || busy) return;
    NSString *name=profile[@"name"];
    BOOL fir=[profile[@"mode"] isEqual:@"convolution"];
    if (fir) {
        if (!convolutionMode || ![currentPreset isEqual:name])
            [self prepareConvolution:YES url:nil preset:name];
    } else {
        BOOL fixed=[profile[@"mode"] isEqual:@"fixed"];
        if (![self selectBiquadEditor:fixed snapshot:library[profile[@"mode"]][name]]) {
            [self showPresetError:@"This preset contains invalid EQ settings."];
            return;
        }
        if (convolutionMode) {
            parametricName=name;
            [self prepareConvolution:NO url:nil preset:nil];
        } else {
            currentPreset=name;
            [self rememberPreset];
            if (hardwareEnabled) [self refreshHardwareControls]; else [self refreshPresetMenu];
        }
    }
}
- (void)menuWillOpen:(NSMenu *)menu {
    statusMenuOpen=YES;
    [hideHUD invalidate];
    [volumeHUD orderOut:nil];
    menuEQ.enabled=eqControl.enabled && !hardwareEnabled;
    menuEQ.state=hardwareEnabled || softwareEQ;
    menuVolume.enabled=volume.enabled;
    menuVolume.doubleValue=volume.doubleValue;
}
- (void)menuDidClose:(NSMenu *)menu {
    statusMenuOpen=NO;
}
- (void)chooseMenuDAC:(NSMenuItem *)item {
    if (busy) return;
    NSInteger index=[outputs indexOfItemWithRepresentedObject:item.representedObject];
    if (index<0) return;
    [outputs selectItemAtIndex:index];
    [self choose:item];
}
- (void)menuNeedsUpdate:(NSMenu *)menu {
    // The first item owns the persistent controls. Rebuild only the commands.
    while (menu.numberOfItems>1) [menu removeItemAtIndex:menu.numberOfItems-1];
    [menu addItem:NSMenuItem.separatorItem];
    [menu addItem:[NSMenuItem sectionHeaderWithTitle:@"Output"]];
    for (NSMenuItem *output in outputs.itemArray) {
        NSMenuItem *choice=[menu addItemWithTitle:output.title action:@selector(chooseMenuDAC:) keyEquivalent:@""];
        choice.target=self;
        choice.enabled=!busy;
        choice.representedObject=output.representedObject;
        choice.state=[selected isEqual:choice.representedObject];
    }
    if (!outputs.numberOfItems)
        [menu addItemWithTitle:@"No USB DAC connected" action:nil keyEquivalent:@""].enabled=NO;
    [menu addItem:NSMenuItem.separatorItem];
    [menu addItem:[NSMenuItem sectionHeaderWithTitle:@"Preset"]];
    BOOL hasRecent=NO;
    NSArray *recent=[NSUserDefaults.standardUserDefaults arrayForKey:@"RecentEQPresets"];
    for (NSDictionary *profile in recent) {
        NSString *group=profile[@"mode"], *name=profile[@"name"];
        if (!library[group][name]) continue;
        hasRecent=YES;
        NSString *kind=[group isEqual:@"convolution"] ? @"Convolution" : ([group isEqual:@"fixed"] ? @"Fixed Band" : @"Parametric");
        NSMenuItem *item=[menu addItemWithTitle:[NSString stringWithFormat:@"%@ · %@",name,kind]
                                         action:@selector(selectRecent:) keyEquivalent:@""];
        item.target=self;
        item.representedObject=profile;
        item.enabled=!hardwareEnabled && mode.enabled;
        item.state=!hardwareEnabled && [group isEqual:[self presetNamespace]] && [name isEqual:currentPreset];
    }
    if (!hasRecent)
        [menu addItemWithTitle:@"No recent presets" action:nil keyEquivalent:@""].enabled=NO;
    [menu addItem:NSMenuItem.separatorItem];
    [menu addItemWithTitle:@"Equalizer Settings…" action:@selector(openSettings:) keyEquivalent:@""].target=self;
}
- (void)installStatusMenu {
    NSMenu *menu=[NSMenu new];
    menu.autoenablesItems=NO;
    NSView *controls=[[NSView alloc] initWithFrame:NSMakeRect(0,0,268,78)];
    label(controls,@"Enable EQ",NSMakeRect(12,46,145,20)).font=[NSFont systemFontOfSize:[NSFont menuFontOfSize:0].pointSize weight:NSFontWeightSemibold];
    menuEQ=[[NSSwitch alloc] initWithFrame:NSMakeRect(208,43,54,26)];
    menuEQ.target=self; menuEQ.action=@selector(toggleMenuBarEQ:);
    menuEQ.accessibilityLabel=@"Enable EQ";
    [controls addSubview:menuEQ];
    for (int side=0;side<2;side++) {
        NSString *symbol=side ? @"speaker.wave.3.fill" : @"speaker.fill";
        NSImageView *icon=[NSImageView imageViewWithImage:[NSImage imageWithSystemSymbolName:symbol accessibilityDescription:nil]];
        icon.frame=NSMakeRect(side ? 232 : 14,12,22,18);
        icon.contentTintColor=NSColor.secondaryLabelColor;
        [controls addSubview:icon];
    }
    menuVolume=[NSSlider sliderWithValue:volume.doubleValue minValue:volume.minValue maxValue:volume.maxValue
                                  target:self action:@selector(adjustMenuVolume:)];
    menuVolume.continuous=YES; menuVolume.frame=NSMakeRect(40,8,186,25);
    menuVolume.accessibilityLabel=@"Playback volume";
    [controls addSubview:menuVolume];
    NSMenuItem *item=[NSMenuItem new];
    item.view=controls; [menu addItem:item];
    menu.delegate=self; eqStatus.menu=menu;
}
- (void)toggleMute:(id)sender {
    volume.doubleValue=volume.doubleValue>volume.minValue ? volume.minValue : beforeMute;
    [self applyVolume:volume];
}
- (void)adjustVolume:(NSSlider *)slider {
    [self applyVolume:slider];
}
- (void)applyVolume:(NSSlider *)slider {
    double position=slider.doubleValue;
    if (!volume.enabled || busy || !selected) return;
    // Reserve zero for mute and keep the quietest audible setting at -30 dB.
    if (![route hasHardwareVolume] && position>0) position=fmax(1.0/16,position);
    @try { [route setVolumePosition:position]; }
    @catch (NSException *e) { position=0; status.stringValue=e.reason; }
    [self displayVolume:position];
}
- (void)displayVolume:(double)position {
    volume.doubleValue=position;
    BOOL muted=position==0;
    if (!muted) beforeMute=position;
    muteButton.state=muted ? NSControlStateValueOn : NSControlStateValueOff;
    menuVolume.doubleValue=position;
    double levelDB=[route volumeDecibelsAtPosition:position];
    if (muted && ![route hasHardwareVolume]) volumeText.stringValue=@"Mute";
    else if (isfinite(levelDB)) volumeText.stringValue=[NSString stringWithFormat:@"%.1f dB",levelDB];
    else if (levelDB==-INFINITY) volumeText.stringValue=@"−∞ dB";
    else volumeText.stringValue=[NSString stringWithFormat:@"%.0f%%",100*position];
}
- (NSDictionary *)adjustmentSettings {
    NSMutableArray *rows=[NSMutableArray array];
    for (int i=0;i<Bands;i++)
        [rows addObject:@{@"on":@(adjustmentOn[i].state==NSControlStateValueOn), @"hz":@(adjustmentBands[i].fc),
            @"type":@(adjustmentBands[i].type), @"gain":@(adjustmentBands[i].gain), @"q":@(adjustmentBands[i].q)}];
    return @{@"rows":rows, @"trim":@(adjustmentTrim), @"referenceOffset":@(bypassTrimDB)};
}
- (void)syncAdjustmentSlider:(NSInteger)i {
    double gainDB=adjustmentBands[i].gain;
    adjustmentGain[i].minValue=fmin(-24,gainDB);
    adjustmentGain[i].maxValue=fmax(24,gainDB);
    adjustmentGain[i].doubleValue=gainDB;
}
- (void)refreshAdjustmentFields {
    for (int i=0;i<Bands;i++) {
        [adjustmentType[i] selectItemAtIndex:adjustmentBands[i].type-1];
        BOOL hasGain=adjustmentBands[i].type==PEAKING || adjustmentBands[i].type==LOW_SHELF || adjustmentBands[i].type==HIGH_SHELF;
        adjustmentGain[i].enabled=adjustmentDB[i].enabled=hasGain;
        [self syncAdjustmentSlider:i];
        adjustmentHz[i].integerValue=adjustmentBands[i].fc;
        adjustmentDB[i].stringValue=[NSString stringWithFormat:@"%g",adjustmentBands[i].gain];
        adjustmentQ[i].stringValue=[NSString stringWithFormat:@"%g",adjustmentBands[i].q];
    }
}
- (void)loadAdjustmentSettings:(NSDictionary *)settings {
    NSArray *rows=settings[@"rows"];
    adjustmentTrim=[settings[@"trim"] doubleValue];
    bypassTrimDB=[settings[@"referenceOffset"] doubleValue];
    for (int i=0;i<Bands;i++) {
        struct EqualizerFilterParameter p;
        if (i==0) p=(struct EqualizerFilterParameter){LOW_SHELF,105,0,.7f};
        else if (i==1) p=(struct EqualizerFilterParameter){HIGH_SHELF,4300,0,.42f};
        else p=(struct EqualizerFilterParameter){PEAKING,fixedFrequencies[i-1],0,1.41f};
        NSDictionary *row=i<(NSInteger)rows.count ? rows[i] : nil;
        if (row) {
            struct EqualizerFilterParameter saved={row[@"type"] ? [row[@"type"] intValue] : p.type,[row[@"hz"] unsignedIntValue],[row[@"gain"] floatValue],[row[@"q"] floatValue]};
            if (valid(saved)) p=saved;
            else row=nil;
        }
        adjustmentBands[i]=p;
        adjustmentOn[i].state=[row[@"on"] boolValue];
    }
    [self refreshAdjustmentFields];
}
- (BOOL)updateAdjustmentField:(NSTextField *)field {
    NSInteger i=field.tag;
    double value;
    if (!readNumber(field,&value)) return NO;
    struct EqualizerFilterParameter band=adjustmentBands[i];
    if (field==adjustmentHz[i]) {
        if (value<1 || value>384000 || floor(value)!=value) return NO;
        band.fc=(unsigned)value;
    } else if (field==adjustmentQ[i]) band.q=value;
    else band.gain=value;
    if (!valid(band)) return NO;
    adjustmentBands[i]=band;
    [self syncAdjustmentSlider:i];
    return YES;
}
- (BOOL)isAdjustmentField:(NSControl *)field {
    NSInteger i=field.tag;
    return i>=0 && i<Bands && (field==adjustmentHz[i] || field==adjustmentDB[i] || field==adjustmentQ[i]);
}
- (void)editAdjustment:(NSControl *)sender {
    NSInteger i=sender.tag;
    if (sender==adjustmentType[i]) {
        adjustmentBands[i].type=(enum EqualizerFilterType)(adjustmentType[i].indexOfSelectedItem+1);
        [self refreshAdjustmentFields];
    } else if (sender==adjustmentGain[i]) {
        adjustmentBands[i].gain=sender.doubleValue;
        adjustmentDB[i].stringValue=[NSString stringWithFormat:@"%.2f",adjustmentBands[i].gain];
    } else if ([self isAdjustmentField:sender]) {
        if (![self updateAdjustmentField:(NSTextField *)sender]) NSBeep();
        [self refreshAdjustmentFields];
    }
    [self publish];
}
- (void)publish {
    struct EqualizerPreset p = {.preamp=preamp};
    BOOL emptyImpulse=convolutionMode && !lastImpulse;
    if (emptyImpulse) p.preamp=fmin(0,preamp);
    for (int i=0;i<Bands;i++) if (active[i]) p.filters[p.num_filters++] = bands[i];
    if (convolutionMode && !emptyImpulse) {
        p=(struct EqualizerPreset){.preamp=adjustmentTrim};
        for (int i=0;i<Bands;i++) if (adjustmentOn[i].state) p.filters[p.num_filters++]=adjustmentBands[i];
        firPlots.adjustments=p;
    }
    bypassLabel.stringValue=@"Preamp (dB)";
    response.preset=p;
    BOOL useEQ=softwareEQ;
    eqControl.selectedSegment=hardwareEnabled ? EQDevice : (softwareEQ ? EQOn : EQOff);
    BOOL audibleEQ=hardwareEnabled || softwareEQ;
    response.eqEnabled=firPlots.eqEnabled=useEQ;
    if (menuEQ.state!=audibleEQ) {
        if (statusMenuOpen) menuEQ.animator.state=audibleEQ;
        else menuEQ.state=hardwareEnabled || softwareEQ;
    }
    NSString *state=hardwareEnabled ? @"Device EQ" : useEQ ? @"EQ on" : @"EQ off";
    eqStatus.button.alphaValue=audibleEQ ? 1 : 0.65;
    eqStatus.button.accessibilityLabel=[NSString stringWithFormat:@"mac-eq, %@",state];
    eqStatus.button.toolTip=[NSString stringWithFormat:@"mac-eq · %@",state];
    if (convolutionMode) [route setEQEnabled:softwareEQ];
    response.hardwareStages=hardwareEnabled ? WalkPlayFilterStages(writtenProfile) : nil;
    if (hardwareEnabled) {
        response.preset=WalkPlayDecodeProfile(writtenProfile);
        response.eqEnabled=YES;
    }
    parametric_eq_publish(&p,useEQ && !emptyImpulse);
}
- (void)refreshEditor {
    for (int i=0;fixedBand && i<Bands;i++) {
        fixedSliders[i].doubleValue=bands[i].gain;
        fixedValues[i].stringValue=[NSString stringWithFormat:@"%+.1f",bands[i].gain];
    }
    for (int i=0;i<Bands;i++) {
        struct EqualizerFilterParameter band=bands[i];
        BOOL on=active[i];
        BOOL populated=!hardwareEnabled || WalkPlayReadBand(writtenProfile,i,&band,&on);
        for (NSControl *c in @[enabled[i],type[i],hz[i],gain[i],db[i],q[i]]) {
            if (hardwareEnabled) c.hidden=(NSUInteger)i>=walkPlay.bandCount;
            if ([c isKindOfClass:NSTextField.class]) {
                NSTextField *field=(NSTextField *)c;
                field.enabled=YES;
                field.editable=!hardwareEnabled;
                field.selectable=YES;
            } else c.enabled=!hardwareEnabled;
        }
        enabled[i].state=populated && on;
        enabled[i].accessibilityLabel=populated ? [NSString stringWithFormat:@"Enable %u Hz band",band.fc] :
                                                  [NSString stringWithFormat:@"Empty band %d",i+1];
        [type[i] selectItemAtIndex:populated ? (NSInteger)band.type-1 : -1];
        hardwareType[i].stringValue=hardwareEnabled && populated ? type[i].titleOfSelectedItem : @"";
        hardwareType[i].hidden=!hardwareEnabled || (NSUInteger)i>=walkPlay.bandCount;
        type[i].hidden=hardwareEnabled || convolutionMode || fixedBand;
        hz[i].stringValue=populated ? [NSString stringWithFormat:@"%u",band.fc] : @"";
        q[i].stringValue=populated ? [NSString stringWithFormat:hardwareEnabled ? @"%.2f" : @"%.7g",band.q] : @"";
        db[i].stringValue=populated ? [NSString stringWithFormat:hardwareEnabled ? @"%.1f" : @"%.7g",band.gain] : @"";
        double level=populated ? band.gain : 0;
        gain[i].minValue=fmin(-24,level);
        gain[i].maxValue=fmax(24,level);
        gain[i].doubleValue=level;
        BOOL hasGain=band.type==PEAKING || band.type==LOW_SHELF || band.type==HIGH_SHELF;
        gain[i].enabled=!hardwareEnabled && hasGain;
        db[i].enabled=hardwareEnabled || hasGain;
    }
    double level=hardwareEnabled ? WalkPlayDecodeProfile(writtenProfile).preamp : preamp;
    preampField.stringValue=hardwareEnabled && !writtenProfile ? @"" : [NSString stringWithFormat:@"%.1f",level];
    preampField.editable=!hardwareEnabled;
    preampField.selectable=YES;
    preampSlider.enabled=!hardwareEnabled;
    preampSlider.minValue=fmin(-24,level);
    preampSlider.maxValue=fmax(0,level);
    preampSlider.doubleValue=level;
}
- (void)commit:(NSControl *)sender {
    if (hardwareEnabled) return;
    if (sender==bypassValue) {
        if (!convolutionMode || !bypassSlider.enabled) return;
        double value;
        if (readNumber(bypassValue,&value) && value<=0) bypassSlider.doubleValue=gainStepDB(value);
        else NSBeep();
        [self adjustBypass:bypassSlider];
        return;
    }
    if (convolutionMode) return;
    if (sender == preampField) {
        double value;
        if (readNumber(preampField,&value) && value>=-120 && value<=0) {
            value=gainStepDB(value);
            if (preamp!=(float)value) parametricConfigured=YES;
            preamp=value;
        }
        else NSBeep();
    } else {
        NSInteger i = sender.tag;
        double value;
        BOOL wasActive=active[i];
        struct EqualizerFilterParameter p=bands[i];
        if (sender == enabled[i]) active[i]=enabled[i].state==NSControlStateValueOn;
        else if (sender == type[i]) p.type=(int)type[i].indexOfSelectedItem+1;
        else if (!readNumber((NSTextField *)sender,&value)) NSBeep();
        else if (sender==hz[i]) p.fc=value>=1 && value<=384000 && floor(value)==value ? (unsigned)value : 0;
        else if (sender==db[i]) p.gain=value;
        else p.q=value;
        if (valid(p)) {
            if (wasActive!=active[i] || p.type!=bands[i].type || p.fc!=bands[i].fc ||
                p.gain!=bands[i].gain || p.q!=bands[i].q) parametricConfigured=YES;
            bands[i]=p;
        } else NSBeep();
    }
    [self refreshEditor];
    [self publish];
}
- (void)controlTextDidChange:(NSNotification *)note {
    if (hardwareEnabled) return;
    NSTextField *field = note.object;
    if ([self isAdjustmentField:field]) {
        if ([self updateAdjustmentField:field]) [self publish];
        return;
    }
    double value;
    if (!readNumber(field,&value)) return;
    if ((field==preampField || field==bypassValue) && value>0) return;
    if (field==bypassValue) {
        if (convolutionMode && bypassSlider.enabled) {
            bypassSlider.doubleValue=gainStepDB(value);
            [self updateBypassGain];
        }
        return;
    }
    if (field == preampField) {
        if (fabs(value)>120) return;
        preamp=gainStepDB(value);
        preampSlider.minValue=fmin(-24,preamp);
        preampSlider.doubleValue=preamp;
    } else {
        NSInteger i=field.tag;
        struct EqualizerFilterParameter p=bands[i];
        if (field==hz[i]) {
            if (value<1 || value>384000 || floor(value)!=value) return;
            p.fc=(unsigned)value;
        } else if (field==q[i]) p.q=value;
        else p.gain=value;
        if (!valid(p)) return;
        bands[i]=p;
        gain[i].doubleValue=p.gain;
    }
    parametricConfigured=YES;
    [self publish];
}
- (void)controlTextDidEndEditing:(NSNotification *)note {
    if (hardwareEnabled) return;
    if ([self isAdjustmentField:note.object]) [self editAdjustment:note.object];
    else [self commit:note.object];
}
- (void)slide:(NSSlider *)sender {
    if (hardwareEnabled) return;
    if (fixedBand && sender!=preampSlider) {
        NSInteger i=sender.tag;
        active[i]=YES;
        bands[i].gain=round(sender.doubleValue*10)/10;
        sender.doubleValue=bands[i].gain;
        fixedValues[i].stringValue=[NSString stringWithFormat:@"%+.1f",bands[i].gain];
    } else if (sender == preampSlider) {
        preamp=gainStepDB(sender.doubleValue);
        sender.doubleValue=preamp;
        preampField.stringValue=[NSString stringWithFormat:@"%.1f",preamp];
    } else {
        NSInteger i=sender.tag;
        bands[i].gain=sender.doubleValue;
        db[i].stringValue=[NSString stringWithFormat:@"%.2f",bands[i].gain];
    }
    parametricConfigured=YES;
    [self publish];
}
- (void)refreshDevices {
    NSDictionary *found=[Route outputs];
    if ([devices isEqual:found]) return;
    devices=found;
    [outputs removeAllItems];
    for (NSNumber *key in [found keysSortedByValueUsingSelector:@selector(localizedStandardCompare:)]) {
        [outputs.menu addItemWithTitle:found[key] action:nil keyEquivalent:@""];
        outputs.lastItem.representedObject=key;
    }
    [outputs selectItemAtIndex:[outputs indexOfItemWithRepresentedObject:selected]];
}
- (void)updateTone:(id)sender {
    (void)sender;
    double frequency=round(pow(10,toneSlider.doubleValue));
    toneValue.stringValue=[NSString stringWithFormat:@"%.0f Hz",frequency];
    double playing=toneSwitch.state && toneSwitch.enabled ? frequency : 0;
    [route setToneFrequency:playing];
    response.toneFrequency=firPlots.toneFrequency=playing;
    response.needsDisplay=firPlots.needsDisplay=YES;
}
- (void)refreshHardwareControls {
    toneSwitch.enabled=selected!=nil;
    if (!selected) toneSwitch.state=NSControlStateValueOff;
    double rate=selected ? route.runningRate : 0;
    toneSlider.maxValue=log10(rate>40 ? fmin(20000,ceil(rate/2)-1) : 20000);
    [self updateTone:nil];
    eqControl.enabled=!busy;
    [eqControl setEnabled:deviceProfile && (hardwareEnabled || !convolutionMode) forSegment:EQDevice];
    mode.enabled=!busy && !hardwareEnabled;
    mode.menu.autoenablesItems=NO;
    [mode itemAtIndex:ConvolutionIndex].enabled=!hardwareEnabled;
    load.enabled=!busy && !hardwareEnabled;
    [self updateEditorVisibility];
    if (!hardwareEnabled) [self refreshImpulsePlot];
    firPlots.hidden=hardwareEnabled || !convolutionMode;
    if (hardwareEnabled) {
        bypassLabel.hidden=bypassValue.hidden=bypassSlider.hidden=tapInfo.hidden=YES;
        response.hidden=writtenProfile==nil;
        response.fixedBand=NO;
        response.sampleRate=96000;
    } else {
        response.sampleRate=route.runningRate;
    }
    [self refreshEditor];
    [self publish];
    [self refreshPresetMenu];
}

- (void)programHardware:(NSData *)profile offloaded:(BOOL)offloaded leaving:(BOOL)leaving {
    if (busy || !deviceProfile) return;
    if (!hardwareEnabled) heldPreampDB=fmin(0,preamp);
    else if (writtenProfile && (leaving || WalkPlayDecodeProfile(profile).preamp!=WalkPlayDecodeProfile(writtenProfile).preamp))
        heldPreampDB=fmin(heldPreampDB,WalkPlayDecodeProfile(writtenProfile).preamp);
    [route setPassthroughPreampDB:heldPreampDB];
    hardwareEnabled=YES;
    [route setHardwarePassthrough:YES];
    busy=YES;
    outputs.enabled=rates.enabled=releaseButton.enabled=NO;
    [self refreshHardwareControls];
    status.stringValue=[NSString stringWithFormat:@"Programming %@…",devices[selected]];
    dispatch_async(audioQueue,^{
        NSString *error=[self->walkPlay writeProfile:profile];
        dispatch_async(dispatch_get_main_queue(),^{
            self->busy=NO;
            if (!error) {
                self->writtenProfile=profile;
                self->showingOffload=offloaded;
                if (offloaded) {
                    self->offloadedProfile=profile;
                    self->offloadedName=self->currentPreset ?: @"Manual";
                }
                self->hardwareEnabled=!leaving;
            } else {
                self->writtenProfile=nil;
            }
            self->outputs.enabled=self->rates.enabled=self->releaseButton.enabled=YES;
            [self refreshHardwareControls];
            [self->route setHardwarePassthrough:self->hardwareEnabled];
            if (!error) {
                self->heldPreampDB=0;
                [self->route setPassthroughPreampDB:0];
            }
            self->status.stringValue=error ?: (leaving ? @"Software EQ · DAC profile verified flat." : @"Hardware passthrough · DAC profile verified.");
        });
    });
}

- (void)chooseEQState:(NSSegmentedControl *)sender {
    if (busy) return;
    NSInteger choice=sender.selectedSegment;
    if (choice!=EQDevice && !hardwareEnabled) {
        softwareEQ=choice==EQOn;
        [self publish];
        return;
    }
    if (!deviceProfile || (choice==EQDevice && hardwareEnabled)) return;
    if (choice==EQDevice) {
        [window makeFirstResponder:nil];
        if (convolutionMode) {
            [self refreshHardwareControls];
        } else {
            struct EqualizerPreset p={.preamp=preamp};
            for (int i=0;i<Bands;i++) if (active[i]) p.filters[p.num_filters++]=bands[i];
            NSData *encoded=nil;
            NSString *error=[walkPlay encodePreset:p profile:&encoded];
            if (error) { [self publish]; [self showPresetError:error]; return; }
            [self programHardware:encoded offloaded:YES leaving:NO];
        }
    } else {
        struct EqualizerPreset flat={.num_filters=(int)walkPlay.bandCount};
        for (int i=0;i<Bands;i++)
            flat.filters[i]=(struct EqualizerFilterParameter){PEAKING,fixedFrequencies[i],0,1.41f};
        NSData *encoded=nil;
        NSString *error=[walkPlay encodePreset:flat profile:&encoded];
        if (error) { [self publish]; status.stringValue=error; return; }
        softwareEQ=choice==EQOn;
        [self programHardware:encoded offloaded:NO leaving:YES];
    }
}

- (void)releaseDAC:(id)sender {
    if (!selected || busy) return;
    [self stopRouteWithMessage:@"DAC released. Select a USB DAC to resume playback."];
}
- (void)stopRouteWithMessage:(NSString *)message {
    busy=YES;
    hardwareEnabled=NO;
    hardwareDevice=nil;
    walkPlay=nil;
    deviceProfile=writtenProfile=nil;
    offloadedProfile=nil;
    offloadedName=nil;
    showingOffload=NO;
    toneSwitch.state=NSControlStateValueOff;
    [self refreshHardwareControls];
    [self refreshPresetMenu];
    selected=nil;
    muteButton.enabled=volume.enabled=NO;
    releaseButton.enabled=outputs.enabled=rates.enabled=NO;
    [outputs selectItemAtIndex:-1];
    [rates removeAllItems];
    response.sampleRate=0;
    status.stringValue=@"Releasing DAC…";
    dispatch_async(audioQueue,^{
        NSString *result=message;
        @try { [self->route stopPlayback]; } @catch (NSException *e) { result=e.reason; }
        dispatch_async(dispatch_get_main_queue(),^{
            self->busy=NO;
            self->outputs.enabled=YES;
            [self refreshHardwareControls];
            self->status.stringValue=result;
        });
    });
}
- (void)choose:(id)sender { [self chooseOutputForRecovery:NO rate:0 requestKeys:sender!=nil]; }
- (void)chooseRate:(id)sender {
    double requested=[rates.selectedItem.representedObject doubleValue];
    if (!requested && selected && !busy) {
        NSAlert *alert=[NSAlert new];
        alert.messageText=@"Enter sample rate in Hz";
        NSTextField *field=[[NSTextField alloc] initWithFrame:NSMakeRect(0,0,200,24)];
        field.doubleValue=[route runningRate];
        alert.accessoryView=field;
        alert.window.initialFirstResponder=field;
        [alert addButtonWithTitle:@"Apply"]; [alert addButtonWithTitle:@"Cancel"];
        [rates selectItemAtIndex:[rates indexOfItemWithRepresentedObject:@([route runningRate])]];
        while ([alert runModal]==NSAlertFirstButtonReturn) {
            BOOL supported=NO;
            if (readNumber(field,&requested)) {
                for (NSValue *value in route.rateRanges) {
                    AudioValueRange r; [value getValue:&r size:sizeof(r)];
                    if (requested>=r.mMinimum && requested<=r.mMaximum) supported=YES;
                }
            }
            if (supported) break;
            requested=0;
            alert.informativeText=@"Enter a rate in the DAC’s supported range.";
        }
        if (!requested) return;
    }
    if (selected && !busy && requested!=[route runningRate])
        [self chooseOutputForRecovery:NO rate:requested requestKeys:NO];
}
- (void)chooseOutputForRecovery:(BOOL)recovering rate:(double)rate requestKeys:(BOOL)requestKeys {
    NSNumber *choice=outputs.selectedItem.representedObject;
    if (!choice || busy) return;
    if (!rate && [choice isEqual:selected]) {
        if (requestKeys) [self checkAccessibilityForBuild];
        return;
    }
    NSString *outputName=devices[choice];
    BOOL uniqueName=[devices allKeysForObject:outputName].count==1;
    WalkPlayDevice *previousHID=walkPlay;
    BOOL reuseHardwareSession= [choice isEqual:hardwareDevice] && deviceProfile;
    BOOL previousPassthrough=hardwareEnabled;
    NSData *previousProfile=deviceProfile;
    NSNumber *previousDevice=hardwareDevice;
    NSNumber *prior=selected;
    double oldPosition=volume.doubleValue;
    double priorRate=[route runningRate];
    releaseButton.enabled=rates.enabled=NO;
    if (recovering) NSLog(@"mac-eq: restarting unhealthy playback route for DAC %@",choice);
    NSNumber *retryGain=(recovering || rate) ? @(oldPosition) : nil;
    muteButton.enabled=volume.enabled=NO;
    busy=YES;
    eqControl.enabled=presetMenu.enabled=outputs.enabled=NO;
    status.stringValue=@"Starting audio…";
    dispatch_async(audioQueue,^{
        NSString *error=nil;
        NSNumber *running=choice;
        double initialLevel=0;
        WalkPlayDevice *hid=reuseHardwareSession ? previousHID : (uniqueName ? [WalkPlayDevice deviceForOutputName:outputName] : nil);
        NSData *profile=reuseHardwareSession ? previousProfile : nil;
        BOOL passthrough=reuseHardwareSession && previousPassthrough;
        @try {
            if (hid && !reuseHardwareSession) {
                profile=[hid readProfile];
                if (!profile) [NSException raise:@"WalkPlay" format:@"Could not read the EQ profile on %@. Capture cancelled.",outputName];
                struct EqualizerPreset captured=WalkPlayDecodeProfile(profile);
                for (int i=0;i<captured.num_filters;i++) {
                    struct EqualizerFilterParameter band=captured.filters[i];
                    if (band.gain!=0 || band.type==LOW_PASS || band.type==HIGH_PASS) {
                        passthrough=YES;
                        break;
                    }
                }
            }
            if (![choice isEqual:prior] && prior) [self->route stopPlayback];
            if (!reuseHardwareSession) [self->route setPassthroughPreampDB:0];
            [self->route setHardwarePassthrough:passthrough];
            initialLevel=[self->route start:choice.unsignedIntValue volumeOverride:retryGain rate:rate];
        }
        @catch (NSException *e) {
            error=e.reason;
            running=nil;
            if (prior && (rate || ![prior isEqual:choice])) {
                passthrough=previousPassthrough;
                profile=previousProfile;
                hid=previousHID;
                [self->route setHardwarePassthrough:passthrough];
                @try { initialLevel=[self->route start:prior.unsignedIntValue volumeOverride:@(oldPosition) rate:priorRate]; running=prior; }
                @catch (NSException *ignored) { (void)ignored; }
            }
        }
        dispatch_async(dispatch_get_main_queue(),^{
            self->busy=NO;
            self->outputs.enabled=YES;
            self->selected=running;
            self->walkPlay=running ? hid : nil;
            self->deviceProfile=running ? profile : nil;
            if (![running isEqual:previousDevice]) {
                self->writtenProfile=self->deviceProfile;
                self->offloadedProfile=nil;
                self->offloadedName=nil;
                self->showingOffload=NO;
            }
            self->hardwareDevice=self->deviceProfile ? running : nil;
            self->hardwareEnabled=running && passthrough;
            [self publish];
            [self refreshPresetMenu];
            [self refreshImpulsePlot];
            self->response.sampleRate=running ? [self->route runningRate] : 0;
            [self->rates removeAllItems];
            self->releaseButton.enabled=self->rates.enabled=running!=nil;
            if (running) {
                NSNumber *actual=@([self->route runningRate]);
                NSMutableSet *options=[NSMutableSet setWithObject:actual];
                BOOL continuous=NO;
                for (NSValue *value in self->route.rateRanges) {
                    AudioValueRange r; [value getValue:&r size:sizeof(r)];
                    [options addObject:@(r.mMinimum)];
                    [options addObject:@(r.mMaximum)];
                    if (r.mMinimum<r.mMaximum) continuous=YES;
                }
                for (NSNumber *frequency in [options.allObjects sortedArrayUsingSelector:@selector(compare:)]) {
                    [self->rates addItemWithTitle:[NSString stringWithFormat:@"%g kHz",frequency.doubleValue/1000]];
                    self->rates.lastItem.representedObject=frequency;
                }
                if (continuous) [self->rates addItemWithTitle:@"Other rate…"];
                [self->rates selectItemAtIndex:[self->rates indexOfItemWithRepresentedObject:actual]];
            }
            self->muteButton.enabled=self->volume.enabled=running!=nil;
            if (running) {
                if (!initialLevel && !retryGain) self->beforeMute=1.0/16;
                [self displayVolume:initialLevel];
            }
            [self->outputs selectItemAtIndex:running ? [self->outputs indexOfItemWithRepresentedObject:running] : -1];
            self->status.stringValue=error ?: @"USB DAC clock · Exclusive playback. Select mac-eq in Sound Settings → Output.";
            [self refreshHardwareControls];
            self->status.toolTip=self->status.stringValue;
            if (requestKeys && !error && [running isEqual:choice]) [self checkAccessibilityForBuild];
        });
    });
}
- (NSDictionary *)presetSnapshot {
    if (convolutionMode) {
        NSDictionary *impulse=[lastImpulse snapshot];
        return impulse ? @{@"impulse":impulse, @"filename":impulseTitle ?: @"", @"shelves":[self adjustmentSettings]} : nil;
    }
    return [self biquadSnapshot];
}
- (NSDictionary *)biquadSnapshot {
    NSMutableArray *rows=[NSMutableArray arrayWithCapacity:Bands];
    for (int i=0;i<Bands;i++) {
        struct EqualizerFilterParameter p=bands[i];
        [rows addObject:@{@"enabled":@(active[i]), @"type":@(p.type), @"frequency":@(p.fc),
                          @"gain":@(p.gain), @"q":@(p.q)}];
    }
    return @{@"bands":rows, @"preamp":@(preamp)};
}
- (BOOL)applySnapshot:(NSDictionary *)snapshot loadPreamp:(BOOL)loadPreamp {
    if (![snapshot isKindOfClass:NSDictionary.class]) return NO;
    NSArray *rows=snapshot[@"bands"];
    if (![rows isKindOfClass:NSArray.class] || rows.count!=Bands ||
        ![snapshot[@"preamp"] isKindOfClass:NSNumber.class]) return NO;
    float level=[snapshot[@"preamp"] floatValue];
    if (!isfinite(level) || fabs(level)>120) return NO;
    struct EqualizerFilterParameter decoded[Bands];
    BOOL switches[Bands];
    for (int i=0;i<Bands;i++) {
        NSDictionary *row=rows[i];
        if (![row isKindOfClass:NSDictionary.class]) return NO;
        for (NSString *key in @[@"type",@"frequency",@"gain",@"q",@"enabled"])
            if (![row[key] isKindOfClass:NSNumber.class]) return NO;
        decoded[i]=(struct EqualizerFilterParameter){[row[@"type"] intValue],[row[@"frequency"] unsignedIntValue],
            [row[@"gain"] floatValue],[row[@"q"] floatValue]};
        if (!valid(decoded[i])) return NO;
        switches[i]=[row[@"enabled"] boolValue];
    }
    if (fixedBand) {
        for (int i=0;i<Bands;i++) if (decoded[i].fc!=fixedFrequencies[i]) return NO;
        if (!fixedBandRows(decoded,Bands,NULL)) return NO;
    }
    memcpy(bands,decoded,sizeof(bands));
    memcpy(active,switches,sizeof(active));
    parametricConfigured=YES;
    if (loadPreamp) preamp=gainStepDB(level);
    [self refreshEditor]; [self publish];
    return YES;
}
- (NSString *)presetNamespace {
    return convolutionMode ? @"convolution" : (fixedBand ? @"fixed" : @"parametric");
}
- (void)rememberPreset {
    NSDictionary *profile=@{@"mode":[self presetNamespace], @"name":currentPreset};
    NSUserDefaults *prefs=NSUserDefaults.standardUserDefaults;
    [prefs setObject:profile forKey:@"SelectedEQPreset"];
    NSMutableArray *recent=[[prefs arrayForKey:@"RecentEQPresets"] mutableCopy] ?: [NSMutableArray array];
    [recent removeObject:profile];
    [recent insertObject:profile atIndex:0];
    while (recent.count>4) [recent removeLastObject];
    [prefs setObject:recent forKey:@"RecentEQPresets"];
}
- (void)refreshPresetMenu {
    [presetMenu removeAllItems];
    if (hardwareEnabled) {
        [presetMenu addItemWithTitle:@"Hardware · Original"];
        if (offloadedProfile)
            [presetMenu addItemWithTitle:[NSString stringWithFormat:@"Offloaded · %@",offloadedName]];
        [presetMenu selectItemAtIndex:writtenProfile ? (showingOffload ? 1 : 0) : -1];
        presetMenu.enabled=!busy && (offloadedProfile!=nil || writtenProfile==nil);
        save.enabled=NO;
        return;
    }
    [presetMenu addItemWithTitle:@"Edit List…"];
    presetMenu.lastItem.tag=2;
    [presetMenu.menu addItem:NSMenuItem.separatorItem];
    [presetMenu addItemWithTitle:@"Manual"];
    presetMenu.lastItem.tag=1;
    NSInteger selectedIndex=presetMenu.numberOfItems-1;
    [presetMenu.menu addItem:NSMenuItem.separatorItem];
    for (NSString *name in [[library[[self presetNamespace]] allKeys] sortedArrayUsingSelector:@selector(localizedStandardCompare:)]) {
        NSMenuItem *item=[[NSMenuItem alloc] initWithTitle:name action:nil keyEquivalent:@""];
        item.representedObject=name;
        [presetMenu.menu addItem:item];
        if ([name isEqual:currentPreset]) selectedIndex=presetMenu.numberOfItems-1;
    }
    [presetMenu selectItemAtIndex:selectedIndex];
    presetMenu.enabled=mode.enabled && library!=nil;
    save.title=currentPreset ? @"Save" : @"Save As…";
    save.enabled=presetMenu.enabled && (!convolutionMode || lastImpulse!=nil);
}
- (void)showPresetError:(NSString *)message {
    NSAlert *alert=[NSAlert new];
    alert.messageText=@"Preset library";
    alert.informativeText=message;
    [alert runModal];
}
- (void)openLibrary {
    NSError *error=nil;
    NSData *data=[NSData dataWithContentsOfURL:libraryURL options:0 error:&error];
    if (data) {
        id stored=[NSPropertyListSerialization propertyListWithData:data options:0 format:nil error:&error];
        if ([stored isKindOfClass:NSDictionary.class]) {
            if ([stored[@"version"] isEqual:@2]) {
                if ([stored[@"parametric"] isKindOfClass:NSDictionary.class] &&
                    [stored[@"convolution"] isKindOfClass:NSDictionary.class]) library=stored;
            } else {
                NSMutableDictionary *parametric=[NSMutableDictionary dictionary];
                NSMutableDictionary *convolution=[NSMutableDictionary dictionary];
                for (NSString *name in stored) {
                    NSDictionary *entry=stored[name];
                    if (![entry isKindOfClass:NSDictionary.class]) break;
                    NSMutableDictionary *group=entry[@"impulse"] ? convolution : parametric;
                    group[name]=entry;
                }
                if (parametric.count+convolution.count==[stored count])
                    library=@{@"version":@2, @"parametric":parametric, @"convolution":convolution};
            }
        }
    } else if (error.code==NSFileReadNoSuchFileError) library=@{@"version":@2, @"parametric":@{}, @"convolution":@{}};
    if (!library) {
        [self showPresetError:error.localizedDescription ?: @"The preset file is unreadable."];
        return;
    }
    id selection=[NSUserDefaults.standardUserDefaults objectForKey:@"SelectedEQPreset"];
    NSString *last=nil;
    BOOL fir=NO;
    if ([selection isKindOfClass:NSString.class]) {
        last=selection;
        fir=library[@"convolution"][last]!=nil;
    } else if ([selection isKindOfClass:NSDictionary.class] && [selection[@"name"] isKindOfClass:NSString.class]) {
        last=selection[@"name"];
        fir=[selection[@"mode"] isEqual:@"convolution"];
    }
    if (last && fir && library[@"convolution"][last]) [self prepareConvolution:YES url:nil preset:last];
    else if (last && !fir) {
        BOOL fixed=[selection isKindOfClass:NSDictionary.class] && [selection[@"mode"] isEqual:@"fixed"];
        if ([self selectBiquadEditor:fixed snapshot:library[fixed ? @"fixed" : @"parametric"][last]]) {
            currentPreset=last; [self rememberPreset];
        }
    }
    [self refreshPresetMenu];
}
- (void)selectPreset:(id)sender {
    NSInteger command=presetMenu.selectedItem.tag;
    NSString *name=presetMenu.selectedItem.representedObject;
    if (hardwareEnabled) {
        BOOL offloaded=presetMenu.indexOfSelectedItem==1;
        if (!writtenProfile || showingOffload!=offloaded)
            [self programHardware:offloaded ? offloadedProfile : deviceProfile offloaded:offloaded leaving:NO];
        return;
    }
    if (command) {
        [self refreshPresetMenu];
        if (command==1) [self selectManual]; else [self editPresetList];
        return;
    }
    if (!name) return;
    if (convolutionMode) {
        if (name && ![name isEqualToString:currentPreset])
            [self prepareConvolution:YES url:nil preset:name];
        return;
    }
    [self rememberManual];
    if (![self applySnapshot:library[[self presetNamespace]][name] loadPreamp:YES]) {
        [self refreshPresetMenu];
        [self showPresetError:@"This preset contains invalid EQ settings."];
        return;
    }
    currentPreset=name;
    [self rememberPreset];
    [self refreshPresetMenu];
}
- (NSString *)existingPreset:(NSString *)name {
    for (NSString *key in library[[self presetNamespace]])
        if ([key caseInsensitiveCompare:name]==NSOrderedSame) return key;
    return nil;
}
- (BOOL)writePresetGroup:(NSDictionary *)group {
    NSMutableDictionary *next=[library mutableCopy];
    next[[self presetNamespace]]=group;
    NSError *failure=nil;
    NSData *data=[NSPropertyListSerialization dataWithPropertyList:next format:NSPropertyListBinaryFormat_v1_0 options:0 error:&failure];
    if (!data || ![NSFileManager.defaultManager createDirectoryAtURL:libraryURL.URLByDeletingLastPathComponent
        withIntermediateDirectories:YES attributes:nil error:&failure] ||
        ![data writeToURL:libraryURL options:NSDataWritingAtomic error:&failure]) {
        [self showPresetError:failure.localizedDescription];
        return NO;
    }
    library=next;
    return YES;
}
- (NSString *)promptName:(NSString *)title original:(NSString *)original {
    NSAlert *dialog=[NSAlert new];
    dialog.messageText=title;
    NSTextField *field=[[NSTextField alloc] initWithFrame:NSMakeRect(0,0,300,24)];
    field.stringValue=original ?: @"";
    field.placeholderString=@"Preset name";
    dialog.accessoryView=field;
    dialog.window.initialFirstResponder=field;
    [dialog addButtonWithTitle:@"OK"]; [dialog addButtonWithTitle:@"Cancel"];
    while ([dialog runModal]==NSAlertFirstButtonReturn) {
        NSString *name=[field.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!name.length) { dialog.informativeText=@"Enter a preset name."; continue; }
        if ([name caseInsensitiveCompare:@"Manual"]==NSOrderedSame) {
            dialog.informativeText=@"Manual is reserved for the temporary profile.";
            continue;
        }
        NSString *existing=[self existingPreset:name];
        if (existing && ![existing isEqual:original]) {
            dialog.informativeText=@"A preset with that name already exists.";
            continue;
        }
        return name;
    }
    return nil;
}
- (BOOL)storeSnapshot:(NSDictionary *)snapshot name:(NSString *)name {
    if (!snapshot) { [self showPresetError:@"Cannot save this filter."]; return NO; }
    NSMutableDictionary *group=[library[[self presetNamespace]] mutableCopy] ?: [NSMutableDictionary dictionary];
    group[name]=snapshot;
    if (![self writePresetGroup:group]) return NO;
    [self rememberManual];
    currentPreset=name;
    [self rememberPreset];
    [self refreshPresetMenu];
    return YES;
}
- (void)rememberManual {
    if (currentPreset) return;
    if (convolutionMode) {
        manualImpulse=lastImpulse;
        manualImpulseTitle=impulseTitle;
        manualBypass=preamp;
        manualAdjustments=[self adjustmentSettings];
    } else manualBands[[self presetNamespace]]=[self biquadSnapshot];
}
- (void)selectManual {
    [window makeFirstResponder:nil];
    if (!currentPreset) return;
    if (convolutionMode) {
        [self prepareConvolution:YES url:nil preset:nil manual:YES];
        return;
    }
    NSDictionary *draft=manualBands[[self presetNamespace]];
    if (draft) [self applySnapshot:draft loadPreamp:YES];
    else {
        for (int i=0;i<Bands;i++) {
            bands[i]=(struct EqualizerFilterParameter){PEAKING,fixedFrequencies[i],0,1.41f};
            active[i]=NO;
        }
        [self refreshEditor]; [self publish];
    }
    currentPreset=nil;
    [self refreshPresetMenu];
}
- (void)savePreset:(id)sender {
    [window makeFirstResponder:nil];
    if (!library) { [self showPresetError:@"The preset library is unavailable."]; return; }
    NSString *name=currentPreset ?: [self promptName:@"Name Preset" original:nil];
    if (name) [self storeSnapshot:[self presetSnapshot] name:name];
}
- (NSInteger)numberOfRowsInTableView:(NSTableView *)table { return editingNames.count; }
- (id)tableView:(NSTableView *)table objectValueForTableColumn:(NSTableColumn *)column row:(NSInteger)row {
    return editingNames[row];
}
- (void)updateReferencesFrom:(NSString *)old to:(NSString *)name {
    NSString *group=[self presetNamespace];
    if ([currentPreset isEqual:old]) currentPreset=name;
    if (convolutionMode) {
        if ([convolutionName isEqual:old]) convolutionName=name;
    } else {
        if ([parametricName isEqual:old]) parametricName=name;
        if ([biquadNames[group] isEqual:old]) biquadNames[group]=name;
    }
    NSDictionary *previous=@{@"mode":group,@"name":old};
    NSDictionary *replacement=name ? @{@"mode":group,@"name":name} : nil;
    NSUserDefaults *prefs=NSUserDefaults.standardUserDefaults;
    if ([[prefs objectForKey:@"SelectedEQPreset"] isEqual:previous])
        [prefs setObject:replacement forKey:@"SelectedEQPreset"];
    NSMutableArray *recent=[[prefs arrayForKey:@"RecentEQPresets"] mutableCopy];
    NSUInteger index=[recent indexOfObject:previous];
    if (recent && index!=NSNotFound) {
        if (replacement) recent[index]=replacement; else [recent removeObjectAtIndex:index];
        [prefs setObject:recent forKey:@"RecentEQPresets"];
    }
}
- (void)editPresetList {
    NSAlert *dialog=[NSAlert new];
    dialog.messageText=@"EQ Presets";
    NSScrollView *scroll=[[NSScrollView alloc] initWithFrame:NSMakeRect(0,0,300,200)];
    NSTableView *table=[[NSTableView alloc] initWithFrame:scroll.bounds];
    NSTableColumn *column=[[NSTableColumn alloc] initWithIdentifier:@"name"];
    column.width=280; column.editable=NO;
    [table addTableColumn:column];
    table.headerView=nil; table.dataSource=self;
    scroll.hasVerticalScroller=YES; scroll.documentView=table;
    dialog.accessoryView=scroll;
    [dialog addButtonWithTitle:@"Done"];
    NSButton *rename=[dialog addButtonWithTitle:@"Rename…"];
    NSButton *remove=[dialog addButtonWithTitle:@"Delete"];
    NSString *selection=currentPreset;
    while (YES) {
        editingNames=[[library[[self presetNamespace]] allKeys] sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
        [table reloadData];
        rename.enabled=remove.enabled=editingNames.count>0;
        if (editingNames.count) {
            NSUInteger row=selection ? [editingNames indexOfObject:selection] : NSNotFound;
            [table selectRowIndexes:[NSIndexSet indexSetWithIndex:row==NSNotFound ? 0 : row] byExtendingSelection:NO];
        }
        NSModalResponse result=[dialog runModal];
        if (result==NSAlertFirstButtonReturn || result<NSAlertFirstButtonReturn) break;
        if (table.selectedRow<0) continue;
        NSString *old=editingNames[table.selectedRow];
        NSString *name=nil;
        if (result==NSAlertSecondButtonReturn) {
            name=[self promptName:@"Rename Preset" original:old];
            if (!name || [name isEqual:old]) continue;
        } else {
            NSAlert *confirm=[NSAlert new];
            confirm.messageText=[NSString stringWithFormat:@"Delete “%@”?",old];
            [confirm addButtonWithTitle:@"Cancel"]; [confirm addButtonWithTitle:@"Delete"];
            if ([confirm runModal]!=NSAlertSecondButtonReturn) continue;
        }
        NSMutableDictionary *group=[library[[self presetNamespace]] mutableCopy];
        if (name) group[name]=group[old];
        [group removeObjectForKey:old];
        if (![self writePresetGroup:group]) continue;
        BOOL removingActive=!name && [currentPreset isEqual:old];
        if (removingActive) [self selectManual];
        [self updateReferencesFrom:old to:name];
        selection=name;
        [self refreshPresetMenu];
        if (removingActive && convolutionMode) break;
    }
    editingNames=nil;
}
- (BOOL)validateMenuItem:(NSMenuItem *)item {
    if (item.action==@selector(exportPreset:))
        return mode.enabled && !convolutionMode && !hardwareEnabled && !busy;
    return YES;
}
- (void)exportPreset:(id)sender {
    if (![window makeFirstResponder:nil]) return;
    NSMutableString *text=[NSMutableString stringWithFormat:@"Preamp: %.1f dB\n",preamp];
    static const char *const codes[]={
        [PEAKING]="PK", [LOW_PASS]="LP", [HIGH_PASS]="HP", [BAND_PASS]="BP",
        [LOW_SHELF]="LSC", [HIGH_SHELF]="HSC", [NOTCH]="NO", [ALL_PASS]="AP"
    };
    for (int i=0;i<Bands;i++) {
        struct EqualizerFilterParameter band=bands[i];
        [text appendFormat:@"Filter %d: %@ %s Fc %u Hz",i+1,active[i] ? @"ON" : @"OFF",
                           codes[band.type],band.fc];
        if (band.type==PEAKING || band.type==LOW_SHELF || band.type==HIGH_SHELF)
            [text appendFormat:@" Gain %@ dB",@(band.gain)];
        [text appendFormat:@" Q %@\n",@(band.q)];
    }
    NSSavePanel *panel=[NSSavePanel savePanel];
    panel.extensionHidden=NO;
    panel.prompt=@"Export";
    NSString *name=currentPreset ?: (fixedBand ? @"Fixed Band" : @"Parametric");
    name=[name stringByReplacingOccurrencesOfString:@"/" withString:@"-"];
    panel.nameFieldStringValue=[name.lowercaseString hasSuffix:@".txt"] ? name : [name stringByAppendingPathExtension:@"txt"];
    if ([panel runModal]!=NSModalResponseOK) return;
    NSError *error=nil;
    if (![text writeToURL:panel.URL atomically:YES encoding:NSUTF8StringEncoding error:&error])
        [self showPresetError:error.localizedDescription];
}
- (void)loadPreset:(id)sender {
    NSOpenPanel *panel=[NSOpenPanel openPanel];
    panel.allowedContentTypes=convolutionMode ? @[UTTypeWAV] : @[UTTypePlainText];
    if (convolutionMode) {
        if ([panel runModal]==NSModalResponseOK) [self prepareConvolution:YES url:panel.URL preset:nil];
        return;
    }
    NSAlert *dialog=[NSAlert new];
    dialog.messageText=fixedBand ? @"Load Fixed Band EQ" : @"Load Parametric EQ";
    dialog.informativeText=@"Paste your preset text below.";
    [dialog addButtonWithTitle:@"Load"];
    [dialog addButtonWithTitle:@"Choose File…"];
    [dialog addButtonWithTitle:@"Cancel"];
    NSScrollView *scroll=[[NSScrollView alloc] initWithFrame:NSMakeRect(0,0,470,220)];
    scroll.hasVerticalScroller=YES;
    scroll.borderType=NSBezelBorder;
    NSTextView *text=[[NSTextView alloc] initWithFrame:scroll.contentView.bounds];
    text.richText=NO;
    text.verticallyResizable=YES;
    text.autoresizingMask=NSViewWidthSizable;
    text.font=[NSFont monospacedSystemFontOfSize:12 weight:NSFontWeightRegular];
    scroll.documentView=text;
    dialog.accessoryView=scroll;
    dialog.window.initialFirstResponder=text;
    while (YES) {
        NSModalResponse choice=[dialog runModal];
        if (choice==NSAlertSecondButtonReturn) {
            if ([panel runModal]!=NSModalResponseOK) return;
            NSError *error=nil;
            NSString *contents=[NSString stringWithContentsOfURL:panel.URL usedEncoding:NULL error:&error];
            if (!contents) { [self showPresetError:error.localizedDescription]; return; }
            text.string=contents;
        } else if (choice!=NSAlertFirstButtonReturn) return;
        NSData *data=[text.string dataUsingEncoding:NSUTF8StringEncoding];
        struct EqualizerPreset p={0};
        FILE *file=data.length ? fmemopen((void *)data.bytes,data.length,"r") : NULL;
        bool bandEnabled[MAX_EQ_FILTERS]={0};
        BOOL ok=file && EqualizerLoadPreset(&p,file,bandEnabled)==0;
        if (file) fclose(file);
        BOOL hasCommand=[text.string rangeOfString:@"(?im)^\\s*(preamp|filter)\\b" options:NSRegularExpressionSearch].location!=NSNotFound;
        ok=ok && hasCommand && p.num_filters<=Bands && isfinite(p.preamp) && fabs(p.preamp)<=120;
        for (int i=0;ok && i<p.num_filters;i++) ok=valid(p.filters[i]);
        if (fixedBand && (!ok || !fixedBandRows(p.filters,p.num_filters,bandEnabled))) {
            dialog.informativeText=@"Use one PK filter per displayed frequency, Q 1.41, and gains from −12 to +12 dB.";
            continue;
        }
        if (!ok) { dialog.informativeText=@"Check the preset syntax and values. Up to 10 filters are supported."; continue; }
        [self refreshPresetMenu];
        parametricConfigured=YES;
        preamp=gainStepDB(p.preamp);
        for (int i=0;i<Bands;i++) {
            active[i]=i<p.num_filters && bandEnabled[i];
            bands[i]=i<p.num_filters ? p.filters[i] : (struct EqualizerFilterParameter){PEAKING,frequencies[i],0,1};
        }
        [self refreshEditor]; [self publish];
        break;
    }
}
- (void)updateBypassGain {
    NSData *data=firPlots.plot;
    if (data.length!=sizeof(struct fir_plot)) return;
    preamp=bypassSlider.doubleValue;
    adjustmentTrim=preamp-bypassReference;
    firPlots.bypassTrimDB=bypassTrimDB;
    [route setBypassTrimDB:bypassTrimDB];
    [self publish];
}
- (void)adjustBypass:(NSSlider *)sender {
    sender.doubleValue=gainStepDB(sender.doubleValue);
    [self updateBypassGain];
    bypassValue.stringValue=[NSString stringWithFormat:@"%.1f",sender.doubleValue];
}
- (void)refreshImpulsePlot {
    NSData *data=route.impulsePlot;
    firPlots.plot=data;
    bypassLabel.hidden=bypassValue.hidden=bypassSlider.hidden=tapInfo.hidden=!convolutionMode;
    bypassValue.enabled=bypassSlider.enabled=convolutionMode && data.length==sizeof(struct fir_plot);
    bypassValue.stringValue=@"";
    if (!convolutionMode) return;
    if (data.length!=sizeof(struct fir_plot)) {
        tapInfo.stringValue=@"Choose a preset or load a WAV.";
        return;
    }
    const struct fir_plot *p=data.bytes;
    bypassReference=fmin(0,p->bypass_db+bypassTrimDB);
    bypassTrimDB=bypassReference-p->bypass_db;
    if (useImpulseReference) {
        preamp=gainStepDB(bypassReference+adjustmentTrim);
        useImpulseReference=NO;
    }
    bypassSlider.minValue=fmin(preamp,fmin(-24,floor(fmin(0,p->bypass_db)*10)/10-12));
    bypassSlider.maxValue=0;
    bypassSlider.doubleValue=preamp;
    [self adjustBypass:bypassSlider];
    tapInfo.stringValue=[NSString stringWithFormat:@"Source: %zu taps at %g kHz   →   Prepared: %zu taps at %g kHz   ·   Bypass reference: %.1f dB",
                         p->source_taps,p->source_rate/1000,p->prepared_taps,p->rate/1000,bypassReference];
}
- (void)updateEditorVisibility {
    BOOL fir=convolutionMode && !hardwareEnabled;
    BOOL fixed=fixedBand && !hardwareEnabled;
    for (NSView *control in editorControls) control.hidden=fir;
    for (NSView *control in bandTable) control.hidden=fir || fixed;
    fixedEditor.hidden=fir || !fixed;
    adjustmentEditor.hidden=!fir;
    response.fixedBand=fixed;
    [mode selectItemAtIndex:fir ? ConvolutionIndex : (fixed ? FixedBandIndex : ParametricIndex)];
}
- (BOOL)selectBiquadEditor:(BOOL)fixed snapshot:(NSDictionary *)snapshot {
    [self rememberManual];
    if (fixed==fixedBand) return snapshot ? [self applySnapshot:snapshot loadPreamp:YES] : YES;
    if ([window.firstResponder isKindOfClass:NSTextView.class] && [(NSTextView *)window.firstResponder isFieldEditor])
        [window makeFirstResponder:nil];
    NSString *oldKey=fixedBand ? @"fixed" : @"parametric";
    NSString *newKey=fixed ? @"fixed" : @"parametric";
    NSDictionary *oldDraft=[self biquadSnapshot];
    NSString *oldName=convolutionMode ? parametricName : currentPreset;
    BOOL configured=parametricConfigured;
    fixedBand=fixed;
    NSDictionary *draft=snapshot ?: biquadDrafts[newKey][@"settings"];
    if (draft) {
        if (![self applySnapshot:draft loadPreamp:snapshot!=nil]) { fixedBand=!fixed; return NO; }
        parametricConfigured=snapshot!=nil || [biquadDrafts[newKey][@"configured"] boolValue];
    } else {
        for (int i=0;i<Bands;i++) {
            bands[i]=(struct EqualizerFilterParameter){PEAKING,fixedFrequencies[i],0,1.41f};
            active[i]=NO;
        }
        parametricConfigured=NO;
        [self refreshEditor]; [self publish];
    }
    biquadDrafts[oldKey]=@{@"settings":oldDraft,@"configured":@(configured)};
    biquadNames[oldKey]=oldName;
    parametricName=biquadNames[newKey];
    if (!convolutionMode) {
        currentPreset=parametricName;
        if (currentPreset && !snapshot) [self rememberPreset];
    }
    [self updateEditorVisibility]; [self refreshPresetMenu];
    return YES;
}
- (void)changeImpulse:(id)sender {
    NSInteger index=mode.indexOfSelectedItem;
    BOOL wantsFIR=index==ConvolutionIndex;
    if (hardwareEnabled) return;
    if (!wantsFIR) {
        [self selectBiquadEditor:index==FixedBandIndex snapshot:nil];
        if (!convolutionMode) { if (hardwareEnabled) [self refreshHardwareControls]; return; }
    }
    [self prepareConvolution:wantsFIR url:nil preset:nil];
}
- (void)prepareConvolution:(BOOL)wantsFIR url:(NSURL *)url preset:(NSString *)name {
    [self prepareConvolution:wantsFIR url:url preset:name manual:NO];
}
- (void)prepareConvolution:(BOOL)wantsFIR url:(NSURL *)url preset:(NSString *)name manual:(BOOL)manual {
    [self rememberManual];
    NSDictionary *entry=name ? library[@"convolution"][name] : nil;
    WaveIR *cached=lastImpulse;
    if ([window.firstResponder isKindOfClass:NSTextView.class] && [(NSTextView *)window.firstResponder isFieldEditor])
        [window makeFirstResponder:nil];
    BOOL inheritLevel=convolutionMode && !wantsFIR && !parametricConfigured && !parametricName;
    BOOL enteringEmpty=wantsFIR && !convolutionMode && !cached && !url && !name;
    if (wantsFIR) [route setEQEnabled:softwareEQ];
    bypassValue.enabled=bypassSlider.enabled=NO;
    eqControl.enabled=mode.enabled=load.enabled=save.enabled=presetMenu.enabled=NO;
    [mode selectItemAtIndex:convolutionMode ? ConvolutionIndex : (fixedBand ? FixedBandIndex : ParametricIndex)];
    dispatch_async(audioQueue,^{
        WaveIR *candidate=nil;
        NSString *error=nil;
        @try {
            if (entry) {
                candidate=[WaveIR fromSnapshot:entry[@"impulse"]];
                if (!candidate) [NSException raise:@"ImpulseResponse" format:@"Invalid saved impulse response."];
            } else if (url) candidate=[WaveIR read:url];
            else if (manual) candidate=self->manualImpulse ?: [WaveIR unity];
            else if (wantsFIR) candidate=cached ?: [WaveIR unity];
            [self->route setImpulse:candidate];
        } @catch (NSException *e) { error=e.reason; }
        dispatch_async(dispatch_get_main_queue(),^{
            self->mode.enabled=self->load.enabled=YES;
            self->bypassValue.enabled=self->bypassSlider.enabled=self->convolutionMode && self->firPlots.plot!=nil;
            if (!error) {
                if (self->convolutionMode) self->convolutionName=self->currentPreset;
                else self->parametricName=self->currentPreset;
                self->convolutionMode=wantsFIR;
                if (enteringEmpty) {
                    self->previousParametricEnable=self->softwareEQ;
                    self->restoreParametricEnable=YES;
                    self->softwareEQ=NO;
                } else if (!wantsFIR && self->restoreParametricEnable) {
                    self->softwareEQ=self->previousParametricEnable;
                    self->restoreParametricEnable=NO;
                }
                if (inheritLevel) {
                    self->softwareEQ=NO;
                }
                if (!wantsFIR) [self refreshEditor];
                self->useImpulseReference=wantsFIR && (entry || url);
                if (entry || url || manual || enteringEmpty)
                    [self loadAdjustmentSettings:manual ? self->manualAdjustments : entry[@"shelves"]];
                if (candidate) self->lastImpulse=candidate;
                if (manual || enteringEmpty) self->impulseTitle=self->manualImpulseTitle ?: @"Unity";
                if (entry) self->impulseTitle=[entry[@"filename"] isKindOfClass:NSString.class] ? entry[@"filename"] : name;
                if (url) self->impulseTitle=url.lastPathComponent;
                self->currentPreset=wantsFIR ? (entry ? name : self->convolutionName) : self->parametricName;
                if (manual) {
                    self->convolutionName=self->currentPreset=nil;
                    if (self->manualImpulse) self->preamp=self->manualBypass;
                }
                NSString *selectedName=self->currentPreset;
                NSDictionary *selectedEntry=selectedName ? self->library[[self presetNamespace]][selectedName] : nil;
                if (!selectedEntry || (selectedEntry[@"impulse"]!=nil)!=wantsFIR) self->currentPreset=nil;
                if (self->currentPreset) [self rememberPreset];
                [self updateEditorVisibility];
                [self refreshImpulsePlot];
                self->firPlots.hidden=!wantsFIR;
                [self publish];
            }
            [self updateEditorVisibility];
            [self refreshPresetMenu];
            [self refreshHardwareControls];
            if (error) [self showPresetError:error];
        });
    });
}
- (void)applicationDidFinishLaunching:(NSNotification *)note {
    NSImage *icon=[NSBundle.mainBundle imageForResource:@"AppIcon"];
    if (icon) NSApp.applicationIconImage=icon;
    NSMenu *menu=[NSMenu new];
    NSMenuItem *appItem=[NSMenuItem new]; [menu addItem:appItem];
    appItem.submenu=[NSMenu new];
    [appItem.submenu addItemWithTitle:@"Settings…" action:@selector(openSettings:) keyEquivalent:@","].target=self;
    [appItem.submenu addItem:NSMenuItem.separatorItem];
    [appItem.submenu addItemWithTitle:@"Quit mac-eq" action:@selector(terminate:) keyEquivalent:@"q"];
    NSMenuItem *file=[NSMenuItem new]; [menu addItem:file];
    file.submenu=[[NSMenu alloc] initWithTitle:@"File"];
    [file.submenu addItemWithTitle:@"Export…" action:@selector(exportPreset:) keyEquivalent:@""].target=self;
    [file.submenu addItem:NSMenuItem.separatorItem];
    [file.submenu addItemWithTitle:@"Close Window" action:@selector(performClose:) keyEquivalent:@"w"];
    NSMenuItem *edit=[NSMenuItem new]; [menu addItem:edit]; edit.submenu=[[NSMenu alloc] initWithTitle:@"Edit"];
    for (NSArray *item in @[@[@"Cut",@"cut:",@"x"],@[@"Copy",@"copy:",@"c"],@[@"Paste",@"paste:",@"v"],@[@"Select All",@"selectAll:",@"a"]])
        [edit.submenu addItemWithTitle:item[0] action:NSSelectorFromString(item[1]) keyEquivalent:item[2]];
    NSApp.mainMenu=menu;
    window=[[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,668,MIN(866,NSScreen.mainScreen.visibleFrame.size.height-35))
        styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable|NSWindowStyleMaskMiniaturizable
        backing:NSBackingStoreBuffered defer:NO];
    window.releasedWhenClosed=NO; window.title=@"mac-eq";
    NSScrollView *scroll=[[NSScrollView alloc] initWithFrame:window.contentView.bounds];
    scroll.hasVerticalScroller=YES;
    scroll.autohidesScrollers=YES;
    scroll.autoresizingMask=NSViewWidthSizable|NSViewHeightSizable;
    NSView *v=[[NSView alloc] initWithFrame:NSMakeRect(0,0,650,866)];
    scroll.documentView=v;
    [window.contentView addSubview:scroll];
    editorControls=[NSMutableArray array];
    manualBands=[NSMutableDictionary dictionary];
    biquadDrafts=[NSMutableDictionary dictionary];
    biquadNames=[NSMutableDictionary dictionary];

    label(v,@"USB DAC",NSMakeRect(20,831,65,22));
    outputs=[[NSPopUpButton alloc] initWithFrame:NSMakeRect(82,828,314,28)];
    outputs.target=self; outputs.action=@selector(choose:); [v addSubview:outputs];
    rates=[[NSPopUpButton alloc] initWithFrame:NSMakeRect(402,828,109,28)];
    rates.enabled=NO; rates.target=self; rates.action=@selector(chooseRate:);
    [rates setAccessibilityLabel:@"Sample rate"];
    [v addSubview:rates];
    releaseButton=[NSButton buttonWithTitle:@"Release DAC" target:self action:@selector(releaseDAC:)];
    releaseButton.frame=NSMakeRect(517,828,113,28);
    releaseButton.enabled=NO;
    [v addSubview:releaseButton];

    label(v,@"Volume",NSMakeRect(20,787,110,22));
    volume=[NSSlider sliderWithValue:1 minValue:0 maxValue:1 target:self action:@selector(adjustVolume:)];
    volume.frame=NSMakeRect(138,787,281,24);
    volume.continuous=YES;
    [v addSubview:volume];
    volumeText=label(v,@"",NSMakeRect(437,787,105,22));
    muteButton=[NSButton checkboxWithTitle:@"Mute" target:self action:@selector(toggleMute:)];
    muteButton.frame=NSMakeRect(530,786,105,25);
    [v addSubview:muteButton];
    beforeMute=volume.doubleValue;
    muteButton.enabled=volume.enabled=NO;

    label(v,@"EQ mode",NSMakeRect(20,744,60,22));
    mode=[[NSPopUpButton alloc] initWithFrame:NSMakeRect(80,741,128,28)];
    [mode addItemsWithTitles:@[@"Fixed Band",@"Parametric",@"Convolution"]];
    [mode selectItemAtIndex:ParametricIndex];
    mode.target=self; mode.action=@selector(changeImpulse:); [v addSubview:mode];
    label(v,@"Preset",NSMakeRect(215,744,48,22));
    presetMenu=[[NSPopUpButton alloc] initWithFrame:NSMakeRect(265,741,191,28)];
    presetMenu.menu.autoenablesItems=NO;
    presetMenu.target=self; presetMenu.action=@selector(selectPreset:);
    [v addSubview:presetMenu];
    save=[NSButton buttonWithTitle:@"Save" target:self action:@selector(savePreset:)];
    save.frame=NSMakeRect(460,741,96,28); [v addSubview:save];
    load=[NSButton buttonWithTitle:@"Load…" target:self action:@selector(loadPreset:)];
    load.frame=NSMakeRect(558,741,72,28); [v addSubview:load];

    [editorControls addObject:label(v,@"Preamp (dB)",NSMakeRect(20,701,115,24))];
    preampSlider=slider(v,NSMakeRect(138,702,229,24),self);
    preampField=number(v,NSMakeRect(375,700,78,25),self); preampField.delegate=self;
    [editorControls addObjectsFromArray:@[preampField,preampSlider]];
    bypassLabel=label(v,@"Bypass (dB)",NSMakeRect(20,701,110,24));
    bypassSlider=[NSSlider sliderWithValue:0 minValue:-12 maxValue:0 target:self action:@selector(adjustBypass:)];
    bypassSlider.frame=NSMakeRect(138,702,229,24);
    bypassSlider.continuous=YES;
    [v addSubview:bypassSlider];
    bypassValue=number(v,NSMakeRect(375,700,78,25),self);
    bypassValue.delegate=self;
    bypassLabel.hidden=bypassValue.hidden=bypassSlider.hidden=YES;
    softwareEQ=YES;
    eqControl=[NSSegmentedControl segmentedControlWithLabels:@[@"Off",@"On",@"Device"]
        trackingMode:NSSegmentSwitchTrackingSelectOne target:self action:@selector(chooseEQState:)];
    eqControl.frame=NSMakeRect(465,699,165,28);
    eqControl.accessibilityLabel=@"EQ processing";
    [eqControl setToolTip:@"Apply software EQ" forSegment:EQOn];
    [eqControl setToolTip:@"Bypass software EQ and retain preamp gain" forSegment:EQOff];
    [eqControl setToolTip:@"Offload this preset to the DAC" forSegment:EQDevice];
    [eqControl setEnabled:NO forSegment:EQDevice];
    [v addSubview:eqControl];

    response=[[ResponseView alloc] initWithFrame:NSMakeRect(20,465,610,FrequencyPanelHeight)];
    [v addSubview:response];
    [editorControls addObject:response];
    firPlots=[[FIRPlotsView alloc] initWithFrame:NSMakeRect(NSMinX(response.frame),78,NSWidth(response.frame),NSMaxY(response.frame)-78)];
    firPlots.hidden=YES; [v addSubview:firPlots];

    label(v,@"Test tone",NSMakeRect(20,435,80,22));
    toneSwitch=[[NSSwitch alloc] initWithFrame:NSMakeRect(100,434,48,25)];
    toneSwitch.target=self; toneSwitch.action=@selector(updateTone:);
    toneSwitch.accessibilityLabel=@"Test tone";
    toneSwitch.enabled=NO;
    [v addSubview:toneSwitch];
    toneSlider=[NSSlider sliderWithValue:log10(1000) minValue:log10(20) maxValue:log10(20000)
                                  target:self action:@selector(updateTone:)];
    toneSlider.frame=NSMakeRect(163,434,370,24);
    toneSlider.continuous=YES;
    toneSlider.accessibilityLabel=@"Test tone frequency";
    [v addSubview:toneSlider];
    toneValue=label(v,@"1000 Hz",NSMakeRect(541,435,89,22));

    bandTable=[NSMutableArray array];
    const CGFloat bandWidth=36;
    int columns[]={20,63,211,353,573};
    NSArray *headers=@[@"Band",@"Filter",@"Hz",@"Gain (dB)",@"Q"];
    for (int i=0;i<5;i++) {
        CGFloat width=i==0 ? bandWidth : MIN(105,630-columns[i]);
        NSTextField *heading=label(v,headers[i],NSMakeRect(columns[i],402,width,20));
        if (i==0) heading.alignment=NSTextAlignmentCenter;
        [bandTable addObject:heading];
    }
    for (int i=0;i<Bands;i++) {
        int y=367-i*34;
        bands[i]=(struct EqualizerFilterParameter){PEAKING,fixedFrequencies[i],0,1.41f}; active[i]=NO;
        enabled[i]=[NSButton checkboxWithTitle:@"" target:self action:@selector(commit:)];
        [enabled[i] sizeToFit];
        [enabled[i] setFrameOrigin:NSMakePoint(round(columns[0]+(bandWidth-NSWidth(enabled[i].frame))/2),
                                              round(y+(25-NSHeight(enabled[i].frame))/2))]; [v addSubview:enabled[i]];
        hardwareType[i]=label(v,@"",NSMakeRect(66,y+2,130,22));
        hardwareType[i].hidden=YES;
        type[i]=[[NSPopUpButton alloc] initWithFrame:NSMakeRect(60,y,138,26)];
        [type[i] addItemsWithTitles:types()]; type[i].target=self; type[i].action=@selector(commit:); [v addSubview:type[i]];
        hz[i]=number(v,NSMakeRect(204,y,84,24),self);
        gain[i]=slider(v,NSMakeRect(302,y,157,24),self);
        db[i]=number(v,NSMakeRect(467,y,76,24),self);
        q[i]=number(v,NSMakeRect(564,y,66,24),self);
        for (NSControl *c in @[enabled[i],type[i],hz[i],gain[i],db[i],q[i]]) { c.tag=i; [bandTable addObject:c]; }
        hz[i].delegate=q[i].delegate=db[i].delegate=self;
    }

    fixedEditor=[[NSView alloc] initWithFrame:NSMakeRect(20,80,610,320)];
    [v addSubview:fixedEditor]; fixedEditor.hidden=YES;
    for (int tick=-12;tick<=12;tick+=3) {
        CGFloat y=48+(tick+12)*10;
        NSBox *line=[[NSBox alloc] initWithFrame:NSMakeRect(52,y,552,1)];
        line.boxType=NSBoxSeparator; [fixedEditor addSubview:line];
        if (tick%12==0) label(fixedEditor,[NSString stringWithFormat:@"%d dB",tick],NSMakeRect(0,y-9,50,20));
    }
    for (int i=0;i<Bands;i++) {
        CGFloat x=76+i*56;
        NSSlider *control=slider(fixedEditor,NSMakeRect(x-12,39,24,258),self);
        control.vertical=YES; control.minValue=-12; control.maxValue=12; control.tag=i;
        control.accessibilityLabel=[NSString stringWithFormat:@"%u Hz gain",fixedFrequencies[i]];
        fixedSliders[i]=control;
        NSString *frequency=fixedFrequencies[i]>=1000 ? [NSString stringWithFormat:@"%uK",fixedFrequencies[i]/1000]
                                                     : [NSString stringWithFormat:@"%u",fixedFrequencies[i]];
        label(fixedEditor,frequency,NSMakeRect(x-25,13,50,20)).alignment=NSTextAlignmentCenter;
        fixedValues[i]=label(fixedEditor,@"0.0",NSMakeRect(x-25,299,50,19));
        fixedValues[i].alignment=NSTextAlignmentCenter;
    }

    adjustmentEditor=[[NSView alloc] initWithFrame:NSMakeRect(NSMinX(response.frame),NSMinY(response.frame)-ToneRowHeight-AdjustmentEditorHeight,NSWidth(response.frame),AdjustmentEditorHeight)];
    [v addSubview:adjustmentEditor];
    adjustmentEditor.hidden=YES;
    for (int i=0;i<5;i++)
        label(adjustmentEditor,headers[i],NSMakeRect(columns[i]-20,300,i==0 ? bandWidth : 100,20));
    for (int i=0;i<Bands;i++) {
        CGFloat y=271-29*i;
        adjustmentOn[i]=[NSButton checkboxWithTitle:@"" target:self action:@selector(editAdjustment:)];
        [adjustmentOn[i] sizeToFit];
        [adjustmentOn[i] setFrameOrigin:NSMakePoint(round((bandWidth-NSWidth(adjustmentOn[i].frame))/2),y+4)];
        adjustmentOn[i].accessibilityLabel=[NSString stringWithFormat:@"Enable convolution band %d",i+1];
        [adjustmentEditor addSubview:adjustmentOn[i]];
        adjustmentType[i]=[[NSPopUpButton alloc] initWithFrame:NSMakeRect(40,y,138,26)];
        [adjustmentType[i] addItemsWithTitles:types()];
        adjustmentType[i].target=self;
        [adjustmentEditor addSubview:adjustmentType[i]];
        adjustmentHz[i]=number(adjustmentEditor,NSMakeRect(184,y,84,24),self);
        adjustmentGain[i]=slider(adjustmentEditor,NSMakeRect(282,y,157,24),self);
        adjustmentGain[i].accessibilityLabel=[NSString stringWithFormat:@"Convolution band %d gain",i+1];
        adjustmentDB[i]=number(adjustmentEditor,NSMakeRect(447,y,76,24),self);
        adjustmentQ[i]=number(adjustmentEditor,NSMakeRect(544,y,66,24),self);
        adjustmentHz[i].delegate=adjustmentDB[i].delegate=adjustmentQ[i].delegate=self;
        for (NSControl *c in @[adjustmentOn[i],adjustmentType[i],adjustmentHz[i],adjustmentGain[i],adjustmentDB[i],adjustmentQ[i]]) {
            c.tag=i; c.action=@selector(editAdjustment:);
        }
    }
    [self loadAdjustmentSettings:nil];

    tapInfo=label(v,@"",NSMakeRect(20,52,610,22));
    tapInfo.hidden=YES;
    status=label(v,@"Starting audio…",NSMakeRect(20,10,610,42));
    status.maximumNumberOfLines=2;
    [v scrollPoint:NSMakePoint(0,866)];
    eqStatus=[NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
    eqStatus.button.image=menuResponseIcon();
    [self installStatusMenu];
    [self refreshEditor]; [self publish];
    [window center];
    NSURL *support=[NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
    libraryURL=[support URLByAppendingPathComponent:@"mac-eq/Presets.plist"];
    route=[Route new]; audioQueue=dispatch_queue_create("local.audio.mac-eq.route",DISPATCH_QUEUE_SERIAL);
    [self openLibrary];
    @try {
        NSNumber *initial=@([Route systemOutput]);
        [self refreshDevices];
        NSInteger index=[outputs indexOfItemWithRepresentedObject:initial];
        if (index>=0) { [outputs selectItemAtIndex:index]; [self choose:nil]; }
        else {
            busy=YES;
            outputs.enabled=NO;
            dispatch_async(audioQueue,^{
                NSString *message=@"Choose a stereo USB DAC. mac-eq is silent.";
                @try { [self->route prepare]; } @catch (NSException *e) { message=e.reason; }
                dispatch_async(dispatch_get_main_queue(),^{
                    self->busy=NO;
                    self->outputs.enabled=YES;
                    self->status.stringValue=message;
                });
            });
        }
    } @catch (NSException *e) { status.stringValue=e.reason; }
    [self openSettings:nil];
    timer=[NSTimer scheduledTimerWithTimeInterval:2 repeats:YES block:^(NSTimer *unused) {
        (void)unused;
        [self startKeysIfAuthorized];
        if (self->busy) return;
        @try {
            [self refreshDevices];
            if (self->selected && (!self->devices[self->selected] || ![self->route healthy])) {
                NSNumber *old=self->selected;
                self->selected=nil;
                self->response.sampleRate=0;
                if (self->devices[old]) [self chooseOutputForRecovery:YES rate:0 requestKeys:NO];
                else [self stopRouteWithMessage:@"Playback output disconnected. Select a USB DAC to resume playback."];
            }
        } @catch (NSException *e) { self->status.stringValue=e.reason; }
    }];
}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)application { return NO; }
- (BOOL)applicationShouldHandleReopen:(NSApplication *)application hasVisibleWindows:(BOOL)visible {
    [self openSettings:nil];
    (void)visible;
    return YES;
}
- (void)applicationWillTerminate:(NSNotification *)note {
    [self stopKeys];
    [timer invalidate];
    if (audioQueue) dispatch_sync(audioQueue,^{ [self->route close]; });
}
@end

int main(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        __attribute__((objc_precise_lifetime)) App *delegate=[App new];
        NSApp.delegate=delegate;
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        [NSApp run];
        (void)delegate;
    }
    return 0;
}
