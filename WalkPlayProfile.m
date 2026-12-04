#import "WalkPlayProfile.h"
#include "WalkPlayModels.h"
#import <IOKit/hid/IOHIDManager.h>

typedef struct {
    uint8_t buffer[64], payload[63];
    uint8_t command, band;
    bool ready;
} Reader;

static void receive(void *context, IOReturn result, void *sender, IOHIDReportType type,
                    uint32_t reportID, uint8_t *bytes, CFIndex length) {
    (void)sender; (void)type;
    Reader *r=context;
    if (result || reportID!=0x4b) return;
    if (length==64 && bytes[0]==reportID) { bytes++; length--; }
    if (length!=63 || bytes[0]!=0x80 || bytes[1]!=r->command) return;
    if (r->command==9 && bytes[4]!=r->band) return;
    memcpy(r->payload,bytes,63);
    r->ready=true;
}

static bool query(IOHIDDeviceRef device, Reader *r, uint8_t command, uint8_t band) {
    uint8_t packet[64]={0x4b,0x80,command,0,0,band};
    r->command=command; r->band=band; r->ready=false;
    if (IOHIDDeviceSetReport(device,kIOHIDReportTypeOutput,0x4b,packet,sizeof(packet))) return false;
    CFAbsoluteTime end=CFAbsoluteTimeGetCurrent()+0.5;
    while (!r->ready && CFAbsoluteTimeGetCurrent()<end)
        CFRunLoopRunInMode(CFSTR("mac-eq.HID"),0.02,true);
    return r->ready;
}

static unsigned word(const uint8_t *p) { return p[0] | ((unsigned)p[1]<<8); }

static BOOL hasProfileReports(IOHIDDeviceRef device) {
    NSArray *elements=CFBridgingRelease(IOHIDDeviceCopyMatchingElements(device,NULL,0));
    BOOL input=NO, output=NO;
    for (id entry in elements) {
        IOHIDElementRef element=(__bridge IOHIDElementRef)entry;
        if (IOHIDElementGetReportID(element)!=0x4b) continue;
        IOHIDElementType type=IOHIDElementGetType(element);
        if (type>=kIOHIDElementTypeInput_Misc && type<=kIOHIDElementTypeInput_ScanCodes) input=YES;
        if (type==kIOHIDElementTypeOutput) output=YES;
    }
    return input && output;
}

@implementation WalkPlayDevice {
    id _hid;
    const WalkPlayModel *_model;
    BOOL _tp35;
    // The HID callback and its report buffer must survive between readbacks.
    Reader _reader;
}

+ (instancetype)deviceForOutputName:(NSString *)name {
    IOHIDManagerRef manager=IOHIDManagerCreate(NULL,0);
    if (!manager) return nil;
    IOHIDManagerSetDeviceMatching(manager,(__bridge CFDictionaryRef)@{@kIOHIDProductKey:name});
    NSSet *devices=CFBridgingRelease(IOHIDManagerCopyDevices(manager));
    CFRelease(manager);
    WalkPlayDevice *result=nil;
    for (id obj in devices) {
        IOHIDDeviceRef d=(__bridge IOHIDDeviceRef)obj;
        NSNumber *vendor=(__bridge NSNumber *)IOHIDDeviceGetProperty(d,CFSTR(kIOHIDVendorIDKey));
        NSNumber *product=(__bridge NSNumber *)IOHIDDeviceGetProperty(d,CFSTR(kIOHIDProductIDKey));
        const WalkPlayModel *model=walkPlayModelForUSB(vendor.unsignedIntValue,product.unsignedIntValue,name.UTF8String);
        if (!model || !hasProfileReports(d)) continue;
        if (result) return nil;
        result=[self new];
        result->_hid=CFBridgingRelease(IOHIDDeviceCreate(NULL,IOHIDDeviceGetService(d)));
        if (!result->_hid) return nil;
        result->_model=model;
        result->_tp35=vendor.intValue==0x3302 && product.intValue==0x43e6;
    }
    return result;
}

- (NSUInteger)bandCount { return _model->bands; }

- (NSData *)readProfile {
    IOHIDDeviceRef d=(__bridge IOHIDDeviceRef)_hid;
    NSData *profile=nil;
    if (IOHIDDeviceOpen(d,0)==kIOReturnSuccess) {
        IOHIDDeviceRegisterInputReportCallback(d,_reader.buffer,sizeof(_reader.buffer),receive,&_reader);
        IOHIDDeviceScheduleWithRunLoop(d,CFRunLoopGetCurrent(),CFSTR("mac-eq.HID"));
        uint8_t registers[271]={0};
        bool complete=query(d,&_reader,12,0);
        for (unsigned i=0;complete && i<self.bandCount;i++) {
            [NSThread sleepForTimeInterval:.05];
            complete=query(d,&_reader,9,i);
            if (complete) memcpy(registers+i*27,_reader.payload+7,27);
        }
        if (complete && query(d,&_reader,3,0)) {
            registers[270]=_reader.payload[4];
            profile=[NSData dataWithBytes:registers length:sizeof(registers)];
        }
        IOHIDDeviceUnscheduleFromRunLoop(d,CFRunLoopGetCurrent(),CFSTR("mac-eq.HID"));
        IOHIDDeviceRegisterInputReportCallback(d,_reader.buffer,sizeof(_reader.buffer),NULL,&_reader);
        IOHIDDeviceClose(d,0);
    }
    return profile;
}

static BOOL sendPayload(IOHIDDeviceRef device,const uint8_t *payload,size_t length) {
    uint8_t report[64]={0x4b};
    memcpy(report+1,payload,length);
    return IOHIDDeviceSetReport(device,kIOHIDReportTypeOutput,report[0],report,sizeof(report))==kIOReturnSuccess;
}

BOOL WalkPlayReadBand(NSData *profile, unsigned slot, struct EqualizerFilterParameter *band, BOOL *enabled) {
    if (profile.length!=271 || slot>=10) return NO;
    const uint8_t *bytes=(const uint8_t *)profile.bytes+slot*27;
    const enum EqualizerFilterType types[]={0,LOW_SHELF,PEAKING,HIGH_SHELF,LOW_PASS,HIGH_PASS};
    unsigned hz=word(bytes+20), q=word(bytes+22), type=bytes[26];
    if (!hz || hz==65535 || !q || !type || type>5) return NO;
    *band=(struct EqualizerFilterParameter){types[type],hz,(int16_t)word(bytes+24)/256.f,q/256.f};
    *enabled=memcmp(bytes,(uint8_t[20]){0},20)!=0;
    return YES;
}

struct EqualizerPreset WalkPlayDecodeProfile(NSData *profile) {
    struct EqualizerPreset p={0};
    if (profile.length!=271) return p;
    p.preamp=((const int8_t *)profile.bytes)[270];
    for (unsigned i=0;i<10;i++) {
        BOOL enabled;
        if (WalkPlayReadBand(profile,i,&p.filters[p.num_filters],&enabled) && enabled) p.num_filters++;
    }
    return p;
}

NSData *WalkPlayFilterStages(NSData *profile) {
    if (profile.length!=271) return nil;
    NSMutableData *stages=[NSMutableData data];
    const uint8_t *registers=profile.bytes;
    for (int i=0;i<10;i++) {
        const uint8_t *band=registers+27*i;
        if (!word(band+20) || word(band+20)==65535 || !memcmp(band,(uint8_t[20]){0},20)) continue;
        int32_t c[5];
        memcpy(c,band,sizeof(c));
        struct BiQuadIIRFilter stage={.b0=ldexp(c[0],-30),.b1=ldexp(c[1],-30),
            .b2=ldexp(c[2],-30),.a1=-ldexp(c[3],-30),.a2=-ldexp(c[4],-30)};
        [stages appendBytes:&stage length:sizeof(stage)];
    }
    return stages;
}

- (NSString *)encodePreset:(struct EqualizerPreset)preset profile:(NSData **)encoded {
    uint8_t registers[271]={0};
    struct BiQuadIIRFilter filters[10]={0};
    if (preset.num_filters<0 || (NSUInteger)preset.num_filters>self.bandCount || preset.preamp < -128 || preset.preamp>0)
        return [NSString stringWithFormat:@"This DAC supports up to %lu active bands and a preamp from −128 to 0 dB.",(unsigned long)self.bandCount];
    EqualizerLoadFilters(&preset,96000,filters);
    const unsigned types[]={0,2,4,5,0,1,3,0,0};
    for (int i=0;i<10;i++) {
        uint8_t *b=registers+27*i;
        if (i>=preset.num_filters) continue;
        struct EqualizerFilterParameter f=preset.filters[i];
        if ((unsigned)f.type>=sizeof(types)/sizeof(types[0]) || !types[f.type] ||
            f.fc>=48000 || !f.fc || fabs(f.gain)>10 || f.q<0.1f || f.q>10)
            return @"WalkPlay DAC supports peak, shelf and pass filters up to ±10 dB, with Q from 0.1 to 10.";
        if (!_tp35 && !(_model->filterMask & (1u << types[f.type])))
            return [NSString stringWithFormat:@"Band %d uses a filter type this DAC cannot offload.",i+1];
        struct BiQuadIIRFilter h=filters[i];
        double coeff[]={h.b0,h.b1,h.b2,-h.a1,-h.a2};
        for (int j=0;j<5;j++) {
            double scaled=round(ldexp(coeff[j],30));
            if (!isfinite(scaled) || scaled<INT32_MIN || scaled>INT32_MAX)
                return @"A coefficient exceeds the WalkPlay DAC fixed-point range.";
            int32_t value=(int32_t)scaled;
            memcpy(b+4*j,&value,4);
        }
        uint16_t fields[]={f.fc,lround(f.q*256),(uint16_t)lround(f.gain*256)};
        memcpy(b+20,fields,sizeof(fields));
        b[26]=types[f.type];
    }
    // Keep the tested TP35 gain encoding. Other WalkPlay models reserve 5 dB
    // of headroom or manage pregain internally, as specified by the registry.
    double gain=_tp35 ? floor(preset.preamp) : fmin(0,round(preset.preamp+5));
    registers[270]=_model->autoGain ? 0 : (uint8_t)(int8_t)gain;
    *encoded=[NSData dataWithBytes:registers length:sizeof(registers)];
    return nil;
}

// Firmware may acknowledge a commit before the newly stored slot can be read.
static NSString *verifyProfile(NSData *expected, BOOL verifyGain, NSData *(^readProfile)(void)) {
    NSData *observed=nil;
    for (unsigned attempt=0;attempt<3;attempt++) {
        [NSThread sleepForTimeInterval:.15*(attempt+1)];
        NSData *current=readProfile();
        if (current.length==expected.length && !memcmp(expected.bytes,current.bytes,verifyGain ? 271 : 270)) return nil;
        if (current.length==expected.length) observed=current;
    }
    if (!observed) return @"WalkPlay DAC accepted the write, but no complete profile was available for verification.";
    const uint8_t *want=expected.bytes, *got=observed.bytes;
    for (unsigned i=0;i<270;i++) {
        if (want[i]==got[i]) continue;
        unsigned offset=i%27;
        NSString *field=offset<20 ? [NSString stringWithFormat:@"coefficient %u",offset/4+1] :
            offset<22 ? @"frequency" : offset<24 ? @"Q" : offset<26 ? @"gain" : @"filter type";
        return [NSString stringWithFormat:@"WalkPlay DAC band %u %@ differs at byte %u (sent %02X, read %02X).",
                i/27+1,field,offset,want[i],got[i]];
    }
    return [NSString stringWithFormat:@"WalkPlay DAC preamp differs (sent %d dB, read %d dB).",
            (int8_t)want[270],(int8_t)got[270]];
}

- (NSString *)writeProfile:(NSData *)profile {
    if (profile.length!=271) return @"Invalid WalkPlay DAC profile.";
    const uint8_t *registers=profile.bytes;
    IOHIDDeviceRef device=(__bridge IOHIDDeviceRef)_hid;
    if (IOHIDDeviceOpen(device,0)!=kIOReturnSuccess) return @"Could not open the selected DAC.";
    BOOL ok=^BOOL{
        for (unsigned i=0;i<self.bandCount;i++) {
            uint8_t packet[37]={1,9,24,0,i};
            memcpy(packet+7,registers+i*27,27);
            // The TP35 Pro also needs the gain in each band packet.
            packet[34]=_tp35 ? registers[270] : 0;
            packet[35]=101;
            if (!sendPayload(device,packet,sizeof(packet))) return NO;
            [NSThread sleepForTimeInterval:.020];
        }
        [NSThread sleepForTimeInterval:.100];
        uint8_t gain[]={1,3,2,0,registers[270]};
        uint8_t apply[]={1,10,4,0,0,255,255,0}, commit[]={1,1,1,0};
        if (!_model->autoGain && !sendPayload(device,gain,sizeof(gain))) return NO;
        if (!_tp35) {
            [NSThread sleepForTimeInterval:.050];
            for (NSNumber *command in @[@5,@23]) {
                uint8_t prepare[]={1,command.unsignedCharValue,0};
                if (!sendPayload(device,prepare,sizeof(prepare))) return NO;
                [NSThread sleepForTimeInterval:.020];
            }
        }
        [NSThread sleepForTimeInterval:.050];
        if (!sendPayload(device,apply,sizeof(apply))) return NO;
        [NSThread sleepForTimeInterval:.050];
        return sendPayload(device,commit,sizeof(commit));
    }();
    IOHIDDeviceClose(device,0);
    if (!ok) return @"WalkPlay DAC profile write failed.";
    return verifyProfile(profile,!_model->autoGain,^NSData *{
        return [self readProfile];
    });
}

@end
