#import "route.h"
#import "WaveIR.h"
#import "dac_settings.h"

@interface Route ()
@property(atomic,copy,readwrite) NSData *impulsePlot;
@end
@implementation Route {
    AudioObjectID endpoint, tap, playback, destination;
    AudioDeviceIOProcID proc;
    NSString *anchor;
    int lock;
    Engine engine;
    WaveIR *impulse;
    DACSettings settings;
}
- (instancetype)init {
    if ((self = [super init])) { lock = -1; atomic_init(&engine.toneHz,0); atomic_init(&engine.passthroughTrim,1); atomic_init(&engine.eqEnabled,true); atomic_init(&engine.bypassMultiplier,1); }
    return self;
}
+ (AudioObjectID)systemOutput { return defaultOutput(); }
+ (BOOL)isSystemOutput {
    AudioObjectID device=0;
    CFStringRef uid=NULL;
    if (get(kAudioObjectSystemObject,kAudioHardwarePropertyDefaultOutputDevice,kAudioObjectPropertyScopeGlobal,sizeof(device),&device) ||
        get(device,kAudioDevicePropertyDeviceUID,kAudioObjectPropertyScopeGlobal,sizeof(uid),&uid) || !uid) return NO;
    return [CFBridgingRelease(uid) isEqual:@"local.audio.mac-eq.endpoint"];
}
static NSDictionary *outputsOfType(UInt32 type) {
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    AudioObjectPropertyAddress a = {kAudioHardwarePropertyDevices,kAudioObjectPropertyScopeGlobal,0};
    UInt32 bytes = 0;
    check(AudioObjectGetPropertyDataSize(kAudioObjectSystemObject,&a,0,NULL,&bytes), @"Count devices");
    if (!bytes) return result;
    NSMutableData *data = [NSMutableData dataWithLength:bytes];
    AudioObjectID *ids = data.mutableBytes;
    check(AudioObjectGetPropertyData(kAudioObjectSystemObject,&a,0,NULL,&bytes,ids), @"List devices");
    for (size_t i=0; i<bytes/sizeof(*ids); i++) {
        AudioStreamBasicDescription f = {0};
        if (get(ids[i],kAudioDevicePropertyStreamFormat,kAudioDevicePropertyScopeOutput,sizeof(f),&f)) continue;
        UInt32 transport = 0;
        if (get(ids[i],kAudioDevicePropertyTransportType,kAudioObjectPropertyScopeGlobal,sizeof(transport),&transport)
            || transport != type || f.mChannelsPerFrame != 2) continue;
        result[@(ids[i])] = stringProperty(ids[i],kAudioObjectPropertyName);
    }
    return result;
}
+ (NSDictionary *)outputs { return outputsOfType(kAudioDeviceTransportTypeUSB); }

static OSStatus setProperty(AudioObjectID id, AudioObjectPropertySelector selector, UInt32 size, const void *value) {
    AudioObjectPropertyAddress a = {selector,kAudioObjectPropertyScopeGlobal,0};
    return AudioObjectSetPropertyData(id,&a,0,NULL,size,value);
}

static Float64 nominalRate(AudioObjectID device) {
    Float64 rate = 0;
    check(get(device,kAudioDevicePropertyNominalSampleRate,kAudioObjectPropertyScopeGlobal,sizeof(rate),&rate),@"Read device rate");
    return rate;
}

static void matchRate(AudioObjectID device, Float64 rate) {
    if (nominalRate(device)==rate) return;
    check(setProperty(device,kAudioDevicePropertyNominalSampleRate,sizeof(rate),&rate),@"Set matching sample rate");
    for (int i=0;i<100;i++) {
        if (nominalRate(device)==rate) return;
        usleep(10000);
    }
    NSString *name=stringProperty(device,kAudioObjectPropertyName);
    double actual=nominalRate(device);
    NSLog(@"mac-eq: %@ (object %u) rate change to %.0f Hz timed out at %.0f Hz",name,device,rate,actual);
    [NSException raise:@"AudioError" format:@"%@ stayed at %.0f Hz after requesting %.0f Hz.",name,actual,rate];
}

static pid_t hogOwner(AudioObjectID device) {
    pid_t owner = -1;
    check(get(device,kAudioDevicePropertyHogMode,kAudioObjectPropertyScopeGlobal,sizeof(owner),&owner),@"Read DAC hog ownership");
    return owner;
}

static NSDictionary *publicEndpointSpec(NSString *anchor) {
    return @{@kAudioAggregateDeviceNameKey:@"mac-eq",
            @kAudioAggregateDeviceUIDKey:@"local.audio.mac-eq.endpoint",
            @kAudioAggregateDeviceIsPrivateKey:@NO, @kAudioAggregateDeviceMainSubDeviceKey:anchor,
            @kAudioAggregateDeviceSubDeviceListKey:@[@{@kAudioSubDeviceUIDKey:anchor}]};
}
- (void)setEndpointClock:(NSString *)uid {
    CFStringRef clock = (__bridge CFStringRef)uid;
    CFArrayRef members = (__bridge CFArrayRef)@[uid];
    check(setProperty(endpoint,kAudioAggregateDevicePropertyFullSubDeviceList,sizeof(members),&members),@"Set mac-eq clock hardware");
    check(setProperty(endpoint,kAudioAggregateDevicePropertyMainSubDevice,sizeof(clock),&clock),@"Select mac-eq clock source");
    for (int i=0;i<100;i++) {
        if ([stringProperty(endpoint,kAudioAggregateDevicePropertyMainSubDevice) isEqual:uid]) return;
        usleep(10000);
    }
    [NSException raise:@"AudioError" format:@"Clock selection did not take effect."];
}
- (void)setBypassTrimDB:(double)db { atomic_store(&engine.bypassMultiplier,pow(10,db/20)); }
- (void)setPassthroughPreampDB:(double)db { atomic_store(&engine.passthroughTrim,pow(10,fmin(0,db)/20)); }
- (void)setToneFrequency:(double)hz { atomic_store(&engine.toneHz,hz); }
- (void)setHardwarePassthrough:(BOOL)enabled { atomic_store(&engine.hardwarePassthrough,enabled); }
- (void)setEQEnabled:(BOOL)enabled { atomic_store(&engine.eqEnabled,enabled); }
static void disposeSwaps(FIRSwap *swap) {
    while (swap) {
        FIRSwap *next=swap->next;
        fir_destroy(swap->stream);
        free(swap);
        swap=next;
    }
}
// Called after stopping I/O, when the callback no longer owns transition.
- (void)clearSwaps {
    disposeSwaps(atomic_exchange(&engine.pending,NULL));
    disposeSwaps(engine.transition);
    engine.transition=NULL;
    disposeSwaps(atomic_exchange(&engine.retired,NULL));
}
- (void)setImpulse:(WaveIR *)candidate {
    struct fir_stream *next=candidate ? [candidate newStreamAtRate:proc ? engine.rate : candidate.sourceRate] : NULL;
    NSData *plot=next ? [NSData dataWithBytes:fir_plot_data(next) length:sizeof(struct fir_plot)] : nil;
    if (proc && (candidate || impulse)) {
        FIRSwap *swap=calloc(1,sizeof(*swap));
        if (!swap) { fir_destroy(next); [NSException raise:@"ImpulseResponse" format:@"Could not allocate filter transition."]; }
        swap->stream=next; // NULL selects the parametric renderer.
        swap->warmup=next ? fir_warmup_frames(next) : 0;
        swap->fadeLength=MAX(1,(size_t)round(engine.rate*.02));
        disposeSwaps(atomic_exchange(&engine.pending,swap));
        disposeSwaps(atomic_exchange(&engine.retired,NULL));
    } else {
        fir_destroy(next);
    }
    self.impulsePlot=plot;
    impulse=candidate;
}
- (void)stopRenderer {
    if (proc) {
        AudioDeviceStop(playback,proc);
        AudioDeviceDestroyIOProcID(playback,proc);
        proc = NULL;
    }
    [self clearSwaps];
    fir_destroy(engine.fir);
    engine.fir=NULL;
    if (playback) AudioHardwareDestroyAggregateDevice(playback);
    playback = 0;
    output_dsp_reset();
}
- (void)stopPlayback {
    [self stopRenderer];
    if (destination) {
        pid_t owner = -1;
        if (!get(destination,kAudioDevicePropertyHogMode,kAudioObjectPropertyScopeGlobal,sizeof(owner),&owner) && owner==getpid()) {
            restoreDAC(destination,&settings);
            check(setProperty(destination,kAudioDevicePropertyHogMode,sizeof(owner),&owner),@"Release DAC hog ownership");
        }
        settings=(DACSettings){0};
        destination = 0;
        [self setEndpointClock:anchor];
    }
}
- (void)close {
    @try { [self stopPlayback]; } @catch (NSException *e) { NSLog(@"%@",e.reason); }
    if (tap) AudioHardwareDestroyProcessTap(tap);
    if (endpoint) AudioHardwareDestroyAggregateDevice(endpoint);
    if (lock >= 0) close(lock);
    endpoint = tap = 0;
    lock = -1;
}
- (void)prepare {
    if (lock < 0) {
        lock = lockEndpoint();
        removeOldEndpoint();
    }
    if (!endpoint) {
        NSNumber *builtIn = outputsOfType(kAudioDeviceTransportTypeBuiltIn).allKeys.firstObject;
        if (!builtIn) [NSException raise:@"AudioError" format:@"No built-in standby clock is available."];
        anchor = stringProperty(builtIn.unsignedIntValue,kAudioDevicePropertyDeviceUID);
        NSDictionary *spec = publicEndpointSpec(anchor);
        check(AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)spec,&endpoint),@"Publish mac-eq");
    }
    if (!tap) {
        @try { [self refreshTap]; }
        @catch (NSException *e) { [self close]; @throw; }
    }
}
- (void)refreshTap {
        AudioObjectID replacement=0;
        // Scoped to the public endpoint. Our renderer writes only to the private device.
        CATapDescription *desc = [[CATapDescription alloc] initExcludingProcesses:@[]
            andDeviceUID:@"local.audio.mac-eq.endpoint" withStream:0];
        desc.privateTap = YES;
        desc.name = @"mac-eq input";
        // Keep the endpoint silent even when no renderer is reading the tap.
        desc.muteBehavior = CATapMuted;
        OSStatus status = AudioHardwareCreateProcessTap(desc,&replacement);
        if (status) {

            check(status, @"Capture mac-eq (allow system audio recording in Privacy & Security)");
        }
        if (tap) AudioHardwareDestroyProcessTap(tap);
        tap=replacement;
}
- (double)start:(AudioObjectID)device { return [self start:device volumeOverride:nil]; }
- (double)start:(AudioObjectID)device volumeOverride:(NSNumber *)override {
    return [self start:device volumeOverride:override rate:0];
}
// Position zero is mute. Software positions 1/16 through 16/16 span -30 to 0 dB.
- (BOOL)hasHardwareVolume { return settings.saved!=0; }
- (double)volumeDecibelsAtPosition:(double)position {
    if (!settings.saved) return fmax(-30,32*(position-1));
    for (unsigned i=0;i<settings.saved;i++) {
        if (settings.balance[i]!=1) continue;
        AudioObjectPropertyAddress a={kAudioDevicePropertyVolumeDecibels,kAudioDevicePropertyScopeOutput,settings.channels[i]};
        Float32 db;
        UInt32 bytes=sizeof(db);
        if (!AudioObjectGetPropertyData(destination,&a,0,NULL,&bytes,&db) && !isnan(db)) return db;
        a.mSelector=kAudioDevicePropertyVolumeScalarToDecibels;
        db=position;
        bytes=sizeof(db);
        if (!AudioObjectGetPropertyData(destination,&a,0,NULL,&bytes,&db) && !isnan(db)) return db;
    }
    return NAN;
}
- (void)setVolumePosition:(double)position {
    if (!settings.saved) {
        output_dsp_set_volume(position>0 ? pow(10,[self volumeDecibelsAtPosition:position]/20) : 0);
        return;
    }
    // Silence before muting, and only open the gate after all DAC writes succeed.
    if (!position) output_dsp_set_volume(0);
    @try {
        for (unsigned i=0;i<settings.saved;i++) {
            AudioObjectPropertyAddress a={kAudioDevicePropertyVolumeScalar,kAudioDevicePropertyScopeOutput,settings.channels[i]};
            Float32 scalar=position*settings.balance[i];
            check(AudioObjectSetPropertyData(destination,&a,0,NULL,sizeof(scalar),&scalar),@"Set DAC volume");
        }
        if (settings.hasMute) {
            UInt32 muted=position==0;
            AudioObjectPropertyAddress a={kAudioDevicePropertyMute,kAudioDevicePropertyScopeOutput,0};
            check(AudioObjectSetPropertyData(destination,&a,0,NULL,sizeof(muted),&muted),@"Set DAC mute");
        }
        output_dsp_set_volume(position ? 1 : 0);
    } @catch (NSException *e) {
        output_dsp_set_volume(0);
        @throw;
    }
}
- (double)runningRate { return proc ? engine.rate : 0; }
- (double)start:(AudioObjectID)device volumeOverride:(NSNumber *)override rate:(double)rate {
    if (![Route outputs][@(device)]) [NSException raise:@"AudioError" format:@"Choose a connected stereo USB DAC."];
    Float64 requested = rate>0 ? rate : nominalRate(device);
    [self prepare];
    NSString *uid = stringProperty(device,kAudioDevicePropertyDeviceUID);
    AudioStreamBasicDescription f = {0};
    BOOL changingRate = rate>0 && destination==device && hogOwner(device)==getpid();
    if (changingRate) [self stopRenderer];
    else [self stopPlayback];
    @try {
        pid_t owner = hogOwner(device);
        if (owner != -1 && owner != getpid())
            [NSException raise:@"AudioError" format:@"DAC is owned by process %d.",owner];
        if (owner == -1) check(setProperty(device,kAudioDevicePropertyHogMode,sizeof(owner),&owner),@"Acquire DAC hog mode");
        destination = device;
        if (hogOwner(device)!=getpid()) [NSException raise:@"AudioError" format:@"Could not acquire exclusive access to the DAC."];

        double position=changingRate ? override.doubleValue : captureVolume(device,&settings);
        matchRate(device,requested);
        configureInt32(device,requested,&settings);
        NSData *data=physicalFormats(settings.stream);
        const AudioStreamRangedDescription *formats=data.bytes;
        NSMutableArray *ranges=[NSMutableArray array];
        for (NSUInteger i=0;i<data.length/sizeof(*formats);i++) {
            AudioStreamBasicDescription format=formats[i].mFormat;
            if (isInt32Stereo(format,format.mSampleRate)) {
                AudioValueRange r=formats[i].mSampleRateRange;
                [ranges addObject:[NSValue valueWithBytes:&r objCType:@encode(AudioValueRange)]];
            }
        }
        _rateRanges=[ranges copy];
        if (!changingRate) [self setEndpointClock:uid];
        matchRate(endpoint,requested);
        [self refreshTap];
        NSString *tapUID = stringProperty(tap,kAudioTapPropertyUID);
        NSDictionary *spec = @{@kAudioAggregateDeviceNameKey:@"mac-eq playback",
            @kAudioAggregateDeviceUIDKey:[@"local.audio.mac-eq.playback." stringByAppendingString:NSUUID.UUID.UUIDString],
            @kAudioAggregateDeviceIsPrivateKey:@YES, @kAudioAggregateDeviceMainSubDeviceKey:uid,
            @kAudioAggregateDeviceSubDeviceListKey:@[@{@kAudioSubDeviceUIDKey:uid}],
            @kAudioAggregateDeviceTapListKey:@[@{@kAudioSubTapUIDKey:tapUID,@kAudioSubTapDriftCompensationKey:@NO}]};
        check(AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)spec,&playback),@"Create playback route");
        matchRate(playback,requested);
        UInt32 desiredFrames=(UInt32)fir_partition_frames(requested);
        OSStatus bufferStatus=setProperty(playback,kAudioDevicePropertyBufferFrameSize,sizeof(desiredFrames),&desiredFrames);
        UInt32 actualFrames=0;
        OSStatus readStatus=get(playback,kAudioDevicePropertyBufferFrameSize,kAudioObjectPropertyScopeGlobal,sizeof(actualFrames),&actualFrames);
        NSLog(@"mac-eq: playback buffer at %.0f Hz: requested %u frames, read back %u (set %d, read %d)",
              requested,desiredFrames,actualFrames,bufferStatus,readStatus);
        check(get(playback,kAudioDevicePropertyStreamFormat,kAudioDevicePropertyScopeOutput,sizeof(f),&f),@"Read playback format");
        requireStereo(f);
        AudioStreamBasicDescription input = {0};
        check(get(tap,kAudioTapPropertyFormat,kAudioObjectPropertyScopeGlobal,sizeof(input),&input),@"Read tap format");
        requireStereo(input);
        if (input.mSampleRate!=requested || f.mSampleRate!=requested || nominalRate(device)!=requested)
            [NSException raise:@"AudioError" format:@"Requested %.0f Hz; tap %.0f, DAC %.0f, renderer %.0f.",requested,input.mSampleRate,nominalRate(device),f.mSampleRate];
        engine.rate = requested;
        engine.fir=impulse ? [impulse newStreamAtRate:requested] : NULL;
        engine.mismatchedFrames=0;
        atomic_store(&engine.inputGapBlocks,0);
        atomic_store(&engine.badLayout,false);
        destination = device;
        check(AudioDeviceCreateIOProcID(playback,render,&engine,&proc),@"Register renderer");
        AudioStreamBasicDescription physical={0};
        check(get(settings.stream,kAudioStreamPropertyPhysicalFormat,kAudioObjectPropertyScopeGlobal,sizeof(physical),&physical),@"Verify DAC format");
        if (!isInt32Stereo(physical,requested)) [NSException raise:@"AudioError" format:@"DAC did not retain its 32-bit integer output format."];
        if (override) {
            position=override.doubleValue;
            [self setVolumePosition:position];
        } else if (settings.saved) output_dsp_set_volume(position>0 ? 1 : 0);
        else [self setVolumePosition:position];
        check(AudioDeviceStart(playback,proc),@"Start renderer");
        if (engine.fir) self.impulsePlot=[NSData dataWithBytes:fir_plot_data(engine.fir) length:sizeof(struct fir_plot)];
        return position;
    } @catch (NSException *e) {
        [self stopPlayback];
        @throw;
    }
}
- (BOOL)healthy {
    unsigned gaps=atomic_exchange(&engine.inputGapBlocks,0);
    if (gaps) NSLog(@"mac-eq: filled missing tap input in %u playback blocks since last check",gaps);
    UInt32 alive = 0;
    double rate = 0;
    pid_t owner = -1;
    AudioStreamBasicDescription physical={0};
    return proc && !get(settings.stream,kAudioStreamPropertyPhysicalFormat,kAudioObjectPropertyScopeGlobal,sizeof(physical),&physical) &&
        isInt32Stereo(physical,engine.rate) && !get(destination,kAudioDevicePropertyHogMode,kAudioObjectPropertyScopeGlobal,sizeof(owner),&owner) && owner==getpid() &&
        !get(endpoint,kAudioDevicePropertyNominalSampleRate,kAudioObjectPropertyScopeGlobal,sizeof(rate),&rate) && rate==engine.rate && !atomic_load(&engine.badLayout) &&
        !get(destination,kAudioDevicePropertyDeviceIsAlive,kAudioObjectPropertyScopeGlobal,sizeof(alive),&alive) && alive &&
        !get(playback,kAudioDevicePropertyNominalSampleRate,kAudioObjectPropertyScopeGlobal,sizeof(rate),&rate) && rate == engine.rate;
}
@end
