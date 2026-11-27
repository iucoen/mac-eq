#import <Cocoa/Cocoa.h>
#import <ApplicationServices/ApplicationServices.h>
#import <IOKit/hidsystem/ev_keymap.h>
#import "route.h"
#import "ResponseView.h"
#import "filter.h"
#include <math.h>

enum { Bands = 10 };
static const unsigned frequencies[Bands] = {31,63,125,250,500,1000,2000,4000,8000,16000};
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
static BOOL valid(struct EqualizerFilterParameter p) {
    return p.type >= PEAKING && p.type <= ALL_PASS && p.fc > 0 && p.fc <= 384000 &&
           isfinite(p.gain) && fabs(p.gain) <= 120 && isfinite(p.q) && p.q >= .001 && p.q <= 1000;
}
static BOOL readNumber(NSTextField *field,double *value) {
    NSScanner *scan = [NSScanner scannerWithString:field.stringValue];
    return [scan scanDouble:value] && scan.isAtEnd && isfinite(*value);
}

@interface App : NSObject <NSApplicationDelegate,NSTextFieldDelegate>
@end
@implementation App {
    NSWindow *window;
    ResponseView *response;
    NSPopUpButton *presetMenu;
    NSDictionary *library;
    NSURL *libraryURL;
    NSString *currentPreset;
    NSPopUpButton *rates;
    NSTextField *volumeText;
    NSSlider *volume;
    NSButton *keyboard, *releaseButton;
    CFMachPortRef keyTap;
    CFRunLoopSourceRef keySource;
    double beforeMute;
    NSPopUpButton *outputs, *type[Bands];
    NSButton *enabled[Bands], *eqEnabled;
    NSSlider *gain[Bands], *preampSlider;
    NSTextField *hz[Bands], *q[Bands], *db[Bands], *preampField, *status;
    struct EqualizerFilterParameter bands[Bands];
    BOOL active[Bands], busy;
    float preamp;
    Route *route;
    NSNumber *selected;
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
        if (level>volume.minValue) { beforeMute=level; level=volume.minValue; }
        else level=beforeMute;
    } else {
        if (level==volume.minValue && key==NX_KEYTYPE_SOUND_UP) level=beforeMute;
        else level+=key==NX_KEYTYPE_SOUND_UP ? 2 : -2;
    }
    volume.doubleValue=fmax(volume.minValue,fmin(volume.maxValue,level));
    [self adjustVolume:volume];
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
- (void)configureKeys:(id)sender {
    NSUserDefaults *prefs=NSUserDefaults.standardUserDefaults;
    if (keyboard.state!=NSControlStateValueOn) {
        [self stopKeys];
        [prefs setBool:NO forKey:@"KeyboardVolume"];
        return;
    }
    keyTap=CGEventTapCreate(kCGSessionEventTap,kCGHeadInsertEventTap,kCGEventTapOptionDefault,
        CGEventMaskBit(NSEventTypeSystemDefined),mediaKeyCallback,(__bridge void *)self);
    if (!keyTap) {
        keyboard.state=NSControlStateValueOff;
        if (sender) AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{(__bridge NSString *)kAXTrustedCheckOptionPrompt:@YES});
        status.stringValue=@"Allow mac-eq in Privacy & Security → Accessibility, then enable Keys again.";
        return;
    }
    keySource=CFMachPortCreateRunLoopSource(NULL,keyTap,0);
    CFRunLoopAddSource(CFRunLoopGetMain(),keySource,kCFRunLoopCommonModes);
    CGEventTapEnable(keyTap,true);
    [prefs setBool:YES forKey:@"KeyboardVolume"];
}
- (void)adjustVolume:(NSSlider *)slider {
    double levelDB=slider.doubleValue;
    BOOL muted=levelDB<=slider.minValue;
    filter_set_volume(muted ? 0 : pow(10,levelDB/20));
    volumeText.stringValue=muted ? @"Mute" : [NSString stringWithFormat:@"%.1f dB",levelDB];
}
- (void)publish {
    struct EqualizerPreset p = {.preamp=preamp};
    if (eqEnabled.state == NSControlStateValueOn) {
        for (int i=0;i<Bands;i++) if (active[i]) p.filters[p.num_filters++] = bands[i];
    }
    response.preset=p;
    filter_publish(&p);
}
// Keep each control attached to its DSP band. Move only its displayed row.
- (void)layoutBandRows {
    for (int i=0;i<Bands;i++) {
        int row=0;
        for (int j=0;j<Bands;j++) {
            if (bands[j].fc<bands[i].fc || (bands[j].fc==bands[i].fc && j<i)) row++;
        }
        NSControl *controls[]={enabled[i],type[i],hz[i],q[i],gain[i],db[i]};
        for (unsigned k=0;k<sizeof(controls)/sizeof(*controls);k++) {
            NSControl *control=controls[k];
            [control setFrameOrigin:NSMakePoint(NSMinX(control.frame),367-row*34)];
        }
    }
}
- (void)refreshEditor {
    [self layoutBandRows];
    for (int i=0;i<Bands;i++) {
        enabled[i].state = active[i];
        enabled[i].accessibilityLabel = [NSString stringWithFormat:@"Enable %u Hz band",bands[i].fc];
        [type[i] selectItemAtIndex:bands[i].type-1];
        hz[i].integerValue = bands[i].fc;
        q[i].stringValue = [NSString stringWithFormat:@"%.7g",bands[i].q];
        db[i].stringValue = [NSString stringWithFormat:@"%.7g",bands[i].gain];
        gain[i].minValue = fmin(-24,bands[i].gain);
        gain[i].maxValue = fmax(24,bands[i].gain);
        gain[i].doubleValue = bands[i].gain;
        BOOL hasGain = bands[i].type == PEAKING || bands[i].type == LOW_SHELF || bands[i].type == HIGH_SHELF;
        gain[i].enabled = db[i].enabled = hasGain;
    }
    preampField.stringValue = [NSString stringWithFormat:@"%.7g",preamp];
    preampSlider.minValue = fmin(-24,preamp);
    preampSlider.maxValue = fmax(24,preamp);
    preampSlider.doubleValue = preamp;
}
- (void)commit:(NSControl *)sender {
    if (sender == preampField) {
        double value;
        if (readNumber(preampField,&value) && fabs(value)<=120) preamp=value;
        else NSBeep();
    } else {
        NSInteger i = sender.tag;
        double value;
        struct EqualizerFilterParameter p=bands[i];
        if (sender == enabled[i]) active[i]=enabled[i].state==NSControlStateValueOn;
        else if (sender == type[i]) p.type=(int)type[i].indexOfSelectedItem+1;
        else if (!readNumber((NSTextField *)sender,&value)) NSBeep();
        else if (sender==hz[i]) p.fc=value>=1 && value<=384000 && floor(value)==value ? (unsigned)value : 0;
        else if (sender==db[i]) p.gain=value;
        else p.q=value;
        if (valid(p)) bands[i]=p; else NSBeep();
    }
    [self refreshEditor];
    [self publish];
}
- (void)controlTextDidChange:(NSNotification *)note {
    NSTextField *field = note.object;
    double value;
    if (!readNumber(field,&value)) return;
    if (field == preampField) {
        if (fabs(value)>120) return;
        preamp=value;
        preampSlider.doubleValue=value;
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
    [self publish];
}
- (void)controlTextDidEndEditing:(NSNotification *)note { [self commit:note.object]; }
- (void)slide:(NSSlider *)sender {
    if (sender == preampSlider) {
        preamp=sender.doubleValue;
        preampField.stringValue=[NSString stringWithFormat:@"%.2f",preamp];
    } else {
        NSInteger i=sender.tag;
        bands[i].gain=sender.doubleValue;
        db[i].stringValue=[NSString stringWithFormat:@"%.2f",bands[i].gain];
    }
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
- (void)releaseDAC:(id)sender {
    if (!selected || busy) return;
    [self stopRouteWithMessage:@"DAC released. Select a USB DAC to resume playback."];
}
- (void)stopRouteWithMessage:(NSString *)message {
    busy=YES;
    selected=nil;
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
            self->status.stringValue=result;
        });
    });
}
- (void)choose:(id)sender { [self chooseOutputForRecovery:NO rate:0]; }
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
        [self chooseOutputForRecovery:NO rate:requested];
}
- (void)chooseOutputForRecovery:(BOOL)recovering rate:(double)rate {
    NSNumber *choice=outputs.selectedItem.representedObject;
    if (!choice || busy || (!rate && [choice isEqual:selected])) return;
    NSNumber *prior=selected;
    double oldGain=volume.doubleValue<=volume.minValue ? 0 : pow(10,volume.doubleValue/20);
    double priorRate=[route runningRate];
    releaseButton.enabled=rates.enabled=NO;
    NSNumber *retryGain=(recovering || rate) ? @(oldGain) : nil;
    volume.enabled=NO;
    busy=YES;
    outputs.enabled=NO;
    status.stringValue=@"Starting audio…";
    dispatch_async(audioQueue,^{
        NSString *error=nil;
        NSNumber *running=choice;
        double initialLevel=0;
        @try { initialLevel=[self->route start:choice.unsignedIntValue volumeOverride:retryGain rate:rate]; }
        @catch (NSException *e) {
            error=e.reason;
            running=nil;
            if (prior && (rate || ![prior isEqual:choice])) {
                @try { initialLevel=[self->route start:prior.unsignedIntValue volumeOverride:@(oldGain) rate:priorRate]; running=prior; }
                @catch (NSException *ignored) { (void)ignored; }
            }
        }
        dispatch_async(dispatch_get_main_queue(),^{
            self->busy=NO;
            self->outputs.enabled=YES;
            self->selected=running;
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
            self->volume.enabled=YES;
            if (running) {
                double dbValue=initialLevel>0 ? 20*log10(initialLevel) : -80;
                self->volume.minValue=initialLevel>0 ? fmin(-80,floor(dbValue)-1) : -80;
                self->volume.doubleValue=dbValue;
                self->beforeMute=initialLevel>0 ? dbValue : -40;
                [self adjustVolume:self->volume];
            }
            [self->outputs selectItemAtIndex:running ? [self->outputs indexOfItemWithRepresentedObject:running] : -1];
            self->status.stringValue=error ?: @"USB DAC clock · Exclusive playback. Select mac-eq in Sound Settings → Output.";
            self->status.toolTip=self->status.stringValue;
        });
    });
}
- (NSDictionary *)presetSnapshot {
    NSMutableArray *rows=[NSMutableArray arrayWithCapacity:Bands];
    for (int i=0;i<Bands;i++) {
        struct EqualizerFilterParameter p=bands[i];
        [rows addObject:@{@"enabled":@(active[i]), @"type":@(p.type), @"frequency":@(p.fc),
                          @"gain":@(p.gain), @"q":@(p.q)}];
    }
    return @{@"bands":rows, @"preamp":@(preamp)};
}
- (BOOL)applySnapshot:(NSDictionary *)snapshot {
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
    memcpy(bands,decoded,sizeof(bands));
    memcpy(active,switches,sizeof(active));
    preamp=level;
    [self refreshEditor]; [self publish];
    return YES;
}
- (void)refreshPresetMenu {
    [presetMenu removeAllItems];
    for (NSString *name in [library.allKeys sortedArrayUsingSelector:@selector(localizedStandardCompare:)])
        [presetMenu addItemWithTitle:name];
    [presetMenu selectItemAtIndex:currentPreset ? [presetMenu indexOfItemWithTitle:currentPreset] : -1];
    presetMenu.enabled=library.count>0;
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
        if ([stored isKindOfClass:NSDictionary.class]) library=stored;
    } else if (error.code==NSFileReadNoSuchFileError) library=@{};
    if (!library) {
        [self showPresetError:error.localizedDescription ?: @"The preset file is unreadable."];
        return;
    }
    NSString *last=[NSUserDefaults.standardUserDefaults stringForKey:@"SelectedEQPreset"];
    if (last && [self applySnapshot:library[last]]) currentPreset=last;
    [self refreshPresetMenu];
}
- (void)selectPreset:(id)sender {
    NSString *name=presetMenu.titleOfSelectedItem;
    if (![self applySnapshot:library[name]]) {
        [self refreshPresetMenu];
        [self showPresetError:@"This preset contains invalid EQ settings."];
        return;
    }
    currentPreset=name;
    [NSUserDefaults.standardUserDefaults setObject:name forKey:@"SelectedEQPreset"];
}
- (NSString *)existingPreset:(NSString *)name {
    for (NSString *key in library)
        if ([key caseInsensitiveCompare:name]==NSOrderedSame) return key;
    return nil;
}
- (BOOL)storePreset:(NSString *)name error:(NSError **)error {
    NSMutableDictionary *next=[library mutableCopy];
    next[name]=[self presetSnapshot];
    NSData *data=[NSPropertyListSerialization dataWithPropertyList:next format:NSPropertyListXMLFormat_v1_0 options:0 error:error];
    if (!data || ![NSFileManager.defaultManager createDirectoryAtURL:libraryURL.URLByDeletingLastPathComponent
        withIntermediateDirectories:YES attributes:nil error:error] ||
        ![data writeToURL:libraryURL options:NSDataWritingAtomic error:error]) return NO;
    library=next;
    currentPreset=name;
    [NSUserDefaults.standardUserDefaults setObject:name forKey:@"SelectedEQPreset"];
    [self refreshPresetMenu];
    return YES;
}
- (void)saveAs:(id)sender {
    if (!library) { [self showPresetError:@"The existing library could not be read."]; return; }
    [window makeFirstResponder:nil];
    NSAlert *dialog=[NSAlert new];
    dialog.messageText=@"Save Preset As";
    dialog.informativeText=@"Preset name";
    NSTextField *field=[[NSTextField alloc] initWithFrame:NSMakeRect(0,0,300,24)];
    field.stringValue=currentPreset ?: @"";
    dialog.accessoryView=field;
    dialog.window.initialFirstResponder=field;
    [dialog addButtonWithTitle:@"Save"]; [dialog addButtonWithTitle:@"Cancel"];
    while ([dialog runModal]==NSAlertFirstButtonReturn) {
        NSString *name=[field.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!name.length) { dialog.informativeText=@"Enter a preset name."; continue; }
        NSString *existing=[self existingPreset:name];
        if (existing) {
            NSAlert *confirm=[NSAlert new];
            confirm.messageText=[NSString stringWithFormat:@"Overwrite “%@”?",existing];
            confirm.informativeText=@"This replaces its saved EQ settings.";
            [confirm addButtonWithTitle:@"Cancel"]; [confirm addButtonWithTitle:@"Overwrite"];
            if ([confirm runModal]!=NSAlertSecondButtonReturn) return;
        }
        NSError *error=nil;
        if (![self storePreset:existing ?: name error:&error]) [self showPresetError:error.localizedDescription];
        return;
    }
}
- (void)loadPreset:(id)sender {
    NSAlert *dialog=[NSAlert new];
    dialog.messageText=@"Load Preset";
    dialog.informativeText=@"Paste your preset text below.";
    [dialog addButtonWithTitle:@"Load"];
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
    while ([dialog runModal]==NSAlertFirstButtonReturn) {
        NSData *data=[text.string dataUsingEncoding:NSUTF8StringEncoding];
        struct EqualizerPreset p={0};
        FILE *file=data.length ? fmemopen((void *)data.bytes,data.length,"r") : NULL;
        BOOL ok=file && EqualizerLoadPreset(&p,file)==0;
        if (file) fclose(file);
        BOOL hasCommand=[text.string rangeOfString:@"(?im)^\\s*(preamp|filter)\\b" options:NSRegularExpressionSearch].location!=NSNotFound;
        ok=ok && hasCommand && p.num_filters<=Bands && isfinite(p.preamp) && fabs(p.preamp)<=120;
        for (int i=0;ok && i<p.num_filters;i++) ok=valid(p.filters[i]);
        if (!ok) { dialog.informativeText=@"Check the preset syntax and values. Up to 10 filters are supported."; continue; }
        currentPreset=nil;
        [self refreshPresetMenu];
        preamp=p.preamp;
        for (int i=0;i<Bands;i++) {
            active[i]=i<p.num_filters;
            bands[i]=active[i] ? p.filters[i] : (struct EqualizerFilterParameter){PEAKING,frequencies[i],0,1};
        }
        [self refreshEditor]; [self publish];
        break;
    }
}
- (void)applicationDidFinishLaunching:(NSNotification *)note {
    NSMenu *menu=[NSMenu new];
    NSMenuItem *appItem=[NSMenuItem new]; [menu addItem:appItem];
    appItem.submenu=[NSMenu new];
    [appItem.submenu addItemWithTitle:@"Quit mac-eq" action:@selector(terminate:) keyEquivalent:@"q"];
    NSMenuItem *edit=[NSMenuItem new]; [menu addItem:edit]; edit.submenu=[[NSMenu alloc] initWithTitle:@"Edit"];
    for (NSArray *item in @[@[@"Cut",@"cut:",@"x"],@[@"Copy",@"copy:",@"c"],@[@"Paste",@"paste:",@"v"],@[@"Select All",@"selectAll:",@"a"]])
        [edit.submenu addItemWithTitle:item[0] action:NSSelectorFromString(item[1]) keyEquivalent:item[2]];
    NSApp.mainMenu=menu;
    window=[[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,668,MIN(790,NSScreen.mainScreen.visibleFrame.size.height-35))
        styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable|NSWindowStyleMaskMiniaturizable
        backing:NSBackingStoreBuffered defer:NO];
    window.releasedWhenClosed=NO; window.title=@"mac-eq";
    NSScrollView *scroll=[[NSScrollView alloc] initWithFrame:window.contentView.bounds];
    scroll.hasVerticalScroller=YES;
    scroll.autohidesScrollers=YES;
    scroll.autoresizingMask=NSViewWidthSizable|NSViewHeightSizable;
    NSView *v=[[NSView alloc] initWithFrame:NSMakeRect(0,0,650,790)];
    scroll.documentView=v;
    [window.contentView addSubview:scroll];
    label(v,@"Saved preset",NSMakeRect(20,483,110,22));
    presetMenu=[[NSPopUpButton alloc] initWithFrame:NSMakeRect(132,480,250,28)];
    presetMenu.target=self; presetMenu.action=@selector(selectPreset:);
    [v addSubview:presetMenu];
    NSButton *save=[NSButton buttonWithTitle:@"Save As…" target:self action:@selector(saveAs:)];
    save.frame=NSMakeRect(386,480,110,28); [v addSubview:save];
    label(v,@"Sample rate",NSMakeRect(325,570,75,22));
    rates=[[NSPopUpButton alloc] initWithFrame:NSMakeRect(401,567,110,28)];
    rates.enabled=NO; rates.target=self; rates.action=@selector(chooseRate:);
    [v addSubview:rates];
    label(v,@"Volume",NSMakeRect(20,526,110,22));
    volume=[NSSlider sliderWithValue:-40 minValue:-80 maxValue:0 target:self action:@selector(adjustVolume:)];
    volume.frame=NSMakeRect(138,526,281,24);
    volume.continuous=YES;
    [v addSubview:volume];
    volumeText=label(v,@"",NSMakeRect(437,526,105,22));
    beforeMute=-40;
    [self adjustVolume:volume];
    keyboard=[NSButton checkboxWithTitle:@"Keys" target:self action:@selector(configureKeys:)];
    keyboard.frame=NSMakeRect(530,525,105,25);
    keyboard.toolTip=@"Use the keyboard volume and mute keys while mac-eq is the system output, including in the background.";
    [v addSubview:keyboard];
    label(v,@"USB DAC",NSMakeRect(20,570,65,22));
    outputs=[[NSPopUpButton alloc] initWithFrame:NSMakeRect(82,567,233,28)];
    outputs.target=self; outputs.action=@selector(choose:); [v addSubview:outputs];
    releaseButton=[NSButton buttonWithTitle:@"Release DAC" target:self action:@selector(releaseDAC:)];
    releaseButton.frame=NSMakeRect(517,567,113,28);
    releaseButton.enabled=NO;
    [v addSubview:releaseButton];
    NSButton *load=[NSButton buttonWithTitle:@"Load Preset…" target:self action:@selector(loadPreset:)];
    load.frame=NSMakeRect(500,480,130,28); [v addSubview:load];
    label(v,@"Preamp (dB)",NSMakeRect(20,440,115,24));
    preampSlider=slider(v,NSMakeRect(138,441,273,24),self);
    preampField=number(v,NSMakeRect(423,439,78,25),self); preampField.delegate=self;
    eqEnabled=[NSButton checkboxWithTitle:@"Enable EQ" target:self action:@selector(publish)];
    eqEnabled.frame=NSMakeRect(530,439,100,25);
    eqEnabled.state=NSControlStateValueOn;
    eqEnabled.toolTip=@"Toggle the EQ bands. Preamp gain stays active.";
    [v addSubview:eqEnabled];
    int columns[]={20,75,211,311,440};
    NSArray *headers=@[@"Band",@"Filter",@"Hz",@"Q",@"Gain (dB)"];
    for (int i=0;i<5;i++) label(v,headers[i],NSMakeRect(columns[i],402,105,20));
    for (int i=0;i<Bands;i++) {
        int y=367-i*34;
        bands[i]=(struct EqualizerFilterParameter){PEAKING,frequencies[i],0,1}; active[i]=YES;
        enabled[i]=[NSButton checkboxWithTitle:@"" target:self action:@selector(commit:)];
        enabled[i].frame=NSMakeRect(20,y,52,25); [v addSubview:enabled[i]];
        type[i]=[[NSPopUpButton alloc] initWithFrame:NSMakeRect(72,y,126,26)];
        [type[i] addItemsWithTitles:types()]; type[i].target=self; type[i].action=@selector(commit:); [v addSubview:type[i]];
        hz[i]=number(v,NSMakeRect(204,y,84,24),self);
        q[i]=number(v,NSMakeRect(302,y,66,24),self);
        gain[i]=slider(v,NSMakeRect(389,y,157,24),self);
        db[i]=number(v,NSMakeRect(554,y,76,24),self);
        for (NSControl *c in @[enabled[i],type[i],hz[i],q[i],gain[i],db[i]]) c.tag=i;
        hz[i].delegate=q[i].delegate=db[i].delegate=self;
    }
    status=label(v,@"Starting audio…",NSMakeRect(20,10,610,42));
    status.maximumNumberOfLines=2;
    for (NSView *control in v.subviews) {
        NSPoint origin=control.frame.origin;
        if (origin.y>=430) [control setFrameOrigin:NSMakePoint(origin.x,origin.y+180)];
    }
    response=[[ResponseView alloc] initWithFrame:NSMakeRect(20,429,610,175)];
    [v addSubview:response];
    [v scrollPoint:NSMakePoint(0,790)];
    [self refreshEditor]; [self publish];
    [window center]; [window makeKeyAndOrderFront:nil]; [NSApp activateIgnoringOtherApps:YES];
    NSURL *support=[NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
    libraryURL=[support URLByAppendingPathComponent:@"mac-eq/Presets.plist"];
    [self openLibrary];
    route=[Route new]; audioQueue=dispatch_queue_create("local.audio.mac-eq.route",DISPATCH_QUEUE_SERIAL);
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
    [NSUserDefaults.standardUserDefaults registerDefaults:@{@"KeyboardVolume":@YES}];
    if ([NSUserDefaults.standardUserDefaults boolForKey:@"KeyboardVolume"]) {
        keyboard.state=NSControlStateValueOn;
        [self configureKeys:nil];
    }
    timer=[NSTimer scheduledTimerWithTimeInterval:2 repeats:YES block:^(NSTimer *unused) {
        (void)unused;
        if (self->busy) return;
        @try {
            [self refreshDevices];
            if (self->selected && (!self->devices[self->selected] || ![self->route healthy])) {
                NSNumber *old=self->selected;
                self->selected=nil;
                self->response.sampleRate=0;
                if (self->devices[old]) [self chooseOutputForRecovery:YES rate:0];
                else [self stopRouteWithMessage:@"Playback output disconnected. Select a USB DAC to resume playback."];
            }
        } @catch (NSException *e) { self->status.stringValue=e.reason; }
    }];
}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)application { return NO; }
- (BOOL)applicationShouldHandleReopen:(NSApplication *)application hasVisibleWindows:(BOOL)visible {
    if (!visible) [window makeKeyAndOrderFront:nil];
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
