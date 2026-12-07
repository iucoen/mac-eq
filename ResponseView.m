#import "ResponseView.h"
#include <complex.h>
#include <math.h>

static double responseDB(const struct BiQuadIIRFilter *stages, int count,
                         double frequency, double rate) {
    double complex z=cexp(-2*M_PI*I*frequency/rate);
    double db=0;
    for (int i=0;i<count;i++) {
        const struct BiQuadIIRFilter *s=&stages[i];
        double numerator=cabs(s->b0+z*(s->b1+z*s->b2));
        double denominator=cabs(1+z*(s->a1+z*s->a2));
        db+=20*log10(fmax(numerator,1e-30)/fmax(denominator,1e-30));
    }
    return db;
}
static void caption(NSString *text, NSPoint point, CGFloat alignment) {
    NSDictionary *style=@{NSFontAttributeName:[NSFont systemFontOfSize:10],
                          NSForegroundColorAttributeName:NSColor.secondaryLabelColor};
    point.x-=alignment*[text sizeWithAttributes:style].width;
    [text drawAtPoint:point withAttributes:style];
}
// Both modes reserve the same top panel and use identical axis margins.
enum { responseLimitDB=12, responseGridStepDB=3 };

static void drawHeadroomCeiling(NSRect plot, double preamp, BOOL clippingRisk) {
    double db=-preamp;
    CGFloat y=NSMidY(plot)+NSHeight(plot)*db/(2*responseLimitDB);
    y=fmax(NSMinY(plot)+0.5,fmin(NSMaxY(plot)-0.5,y));
    NSBezierPath *marker=[NSBezierPath bezierPath];
    CGFloat dash[]={1,3};
    [marker setLineDash:dash count:2 phase:0];
    [marker moveToPoint:NSMakePoint(NSMinX(plot),y)];
    [marker lineToPoint:NSMakePoint(NSMaxX(plot),y)];
    marker.lineWidth=1;
    [(clippingRisk ? NSColor.systemRedColor : NSColor.secondaryLabelColor) setStroke];
    [marker stroke];
    if (db > responseLimitDB)
        caption([NSString stringWithFormat:@"↑ %+.1f dB",db],NSMakePoint(NSMaxX(plot)-3,y-15),1);
}
static NSRect frequencyPlot(NSRect bounds) {
    return NSMakeRect(NSMinX(bounds)+54,NSMaxY(bounds)-FrequencyPanelHeight+35,
                      NSWidth(bounds)-76,FrequencyPanelHeight-60);
}
static void drawToneMarker(NSRect plot, double hz) {
    if (hz<=0) return;
    CGFloat x=NSMinX(plot)+NSWidth(plot)*log10(hz/20)/3;
    NSBezierPath *line=[NSBezierPath bezierPath];
    [line moveToPoint:NSMakePoint(x,NSMinY(plot))];
    [line lineToPoint:NSMakePoint(x,NSMaxY(plot))];
    [NSColor.systemRedColor setStroke];
    line.lineWidth=1;
    [line stroke];
}
@implementation ResponseView
- (void)setSampleRate:(double)rate { _sampleRate=rate; self.needsDisplay=YES; }
- (void)setPreset:(struct EqualizerPreset)preset { _preset=preset; self.needsDisplay=YES; }
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    double rate=_sampleRate>0 ? _sampleRate : 48000;
    NSRect plot=frequencyPlot(self.bounds);
    struct BiQuadIIRFilter stages[MAX_EQ_FILTERS];
    int count=_preset.num_filters;
    if (_hardwareStages) {
        count=(int)MIN(MAX_EQ_FILTERS,_hardwareStages.length/sizeof(*stages));
        [_hardwareStages getBytes:stages length:count*sizeof(*stages)];
    } else EqualizerLoadFilters(&_preset,(unsigned)rate,stages);
    double limit=fmin(20000,rate/2);
    NSMutableArray<NSNumber *> *samples=[NSMutableArray array];
    for(int i=0;i<=640;i++) [samples addObject:@(20*pow(limit/20,i/640.0))];
    for(int i=0;i<_preset.num_filters;i++) {
        double fc=fmin(_preset.filters[i].fc,(unsigned)(rate/2)-1);
        if(fc>=20 && fc<=limit) [samples addObject:@(fc)];
    }
    [samples sortUsingSelector:@selector(compare:)];
    const double lo=-responseLimitDB, hi=responseLimitDB;
    BOOL clippingRisk=NO;
    NSPoint points[641+MAX_EQ_FILTERS];
    for(NSUInteger i=0;i<samples.count;i++) {
        double f=samples[i].doubleValue;
        double db=responseDB(stages,count,f,rate);
        if (_eqEnabled && db+_preset.preamp>1e-8) clippingRisk=YES;
        points[i]=NSMakePoint(NSMinX(plot)+plot.size.width*log10(f/20)/3,db);
    }
    NSBezierPath *grid=[NSBezierPath bezierPath];
    for(double db=lo;db<=hi;db+=responseGridStepDB) {
        CGFloat y=plot.origin.y+(db-lo)*plot.size.height/(hi-lo);
        [grid moveToPoint:NSMakePoint(plot.origin.x,y)];
        [grid lineToPoint:NSMakePoint(NSMaxX(plot),y)];
        caption([NSString stringWithFormat:@"%g",db],NSMakePoint(plot.origin.x-6,y-6),1);
    }
    for(NSNumber *tick in @[@20,@50,@100,@200,@500,@1000,@2000,@5000,@10000,@20000]) {
        double f=tick.doubleValue;
        CGFloat x=plot.origin.x+plot.size.width*log10(f/20)/3;
        [grid moveToPoint:NSMakePoint(x,plot.origin.y)];
        [grid lineToPoint:NSMakePoint(x,NSMaxY(plot))];
        caption(f<1000 ? tick.stringValue : [NSString stringWithFormat:@"%gk",f/1000],
                NSMakePoint(x,plot.origin.y-16),.5);
    }
    [NSColor.separatorColor setStroke]; grid.lineWidth=.6; [grid stroke];
    caption(_hardwareStages ? @"Hardware EQ response · Gain (dB)" : _fixedBand ? @"Fixed Band EQ response · Gain (dB)" : @"Parametric EQ response · Gain (dB)",NSMakePoint(plot.origin.x,NSMaxY(plot)+6),0);
    caption(@"Frequency (Hz)",NSMakePoint(NSMidX(plot),0),.5);
    [NSGraphicsContext saveGraphicsState];
    NSRectClip(plot);
    NSBezierPath *line=[NSBezierPath bezierPath];
    for(NSUInteger i=0;i<samples.count;i++) {
        NSPoint p=points[i];
        p.y=plot.origin.y+(p.y-lo)*plot.size.height/(hi-lo);
        if(i) [line lineToPoint:p]; else [line moveToPoint:p];
    }
    [NSColor.controlAccentColor setStroke]; line.lineWidth=2; [line stroke];
    drawHeadroomCeiling(plot,_preset.preamp,clippingRisk);
    drawToneMarker(plot,_toneFrequency);
    [NSGraphicsContext restoreGraphicsState];
}
@end

#import "fir.h"
static double meanMagnitudeDB(double leftDB, double rightDB) {
    double left=pow(10,leftDB/20);
    double right=pow(10,rightDB/20);
    return 20*log10((left+right)*0.5);
}

@implementation FIRPlotsView {
    NSSegmentedControl *channels;
}
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self=[super initWithFrame:frame])) {
        channels=[NSSegmentedControl segmentedControlWithLabels:@[@"Average",@"L",@"R"]
            trackingMode:NSSegmentSwitchTrackingSelectOne target:self action:@selector(selectChannel:)];
        channels.selectedSegment=0;
        channels.accessibilityLabel=@"Plot channel";
        [channels sizeToFit];
        [channels setFrameOrigin:NSMakePoint((NSWidth(frame)-NSWidth(channels.frame))/2,
                                            0)];
        [self addSubview:channels];
    }
    return self;
}
- (void)selectChannel:(id)sender {
    self.needsDisplay=YES;
}
- (void)setPlot:(NSData *)data {
    _plot=[data copy];
    self.needsDisplay=YES; }
- (void)setAdjustments:(struct EqualizerPreset)adjustments { _adjustments=adjustments; self.needsDisplay=YES; }
- (void)setBypassTrimDB:(double)db { _bypassTrimDB=db; self.needsDisplay=YES; }
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    if (_plot.length!=sizeof(struct fir_plot)) return;
    const struct fir_plot *p=_plot.bytes;
    struct BiQuadIIRFilter stages[MAX_EQ_FILTERS];
    EqualizerLoadFilters(&_adjustments,(unsigned)p->rate,stages);
    NSInteger selection=channels.selectedSegment;
    NSRect plot=frequencyPlot(self.bounds);
    double low=-responseLimitDB, high=responseLimitDB;
    double preamp=p->bypass_db+_bypassTrimDB+_adjustments.preamp;
    BOOL clippingRisk=NO;
    NSPoint points[FIRPlotPoints];
    for(int i=0;i<FIRPlotPoints;i++) {
        double f=p->frequency[i];
        double correction=responseDB(stages,_adjustments.num_filters,f,p->rate);
        double values[2];
        for(int ch=0;ch<2;ch++) {
            values[ch]=p->gain_db[i][ch]-(p->bypass_db+_bypassTrimDB);
            values[ch]+=correction;
            if (_eqEnabled && values[ch]+preamp>1e-8) clippingRisk=YES;

        }
        double value;
        if (selection==0)
            value=meanMagnitudeDB(values[0],values[1]);
        else value=values[selection-1];
        points[i]=NSMakePoint(plot.origin.x+plot.size.width*log10(fmax(20,p->frequency[i])/20)/3,value);
    }
    NSBezierPath *grid=[NSBezierPath bezierPath];
    int divisions=2*responseLimitDB/responseGridStepDB;
    for(int j=0;j<=divisions;j++) {
        double tick=low+(high-low)*((double)j/divisions);
        CGFloat y=plot.origin.y+plot.size.height*(tick-low)/(high-low);
        [grid moveToPoint:NSMakePoint(plot.origin.x,y)];
        [grid lineToPoint:NSMakePoint(NSMaxX(plot),y)];
        NSString *label=tick==0 ? @"0 dB" : [NSString stringWithFormat:@"%.4g",tick];
        caption(label,NSMakePoint(plot.origin.x-5,y-6),1);
    }
    for(NSNumber *tick in @[@20,@50,@100,@200,@500,@1000,@2000,@5000,@10000,@20000]) {
        double f=tick.doubleValue;
        CGFloat x=plot.origin.x+plot.size.width*log10(f/20)/3;
        [grid moveToPoint:NSMakePoint(x,plot.origin.y)]; [grid lineToPoint:NSMakePoint(x,NSMaxY(plot))];
        caption(f<1000 ? tick.stringValue : [NSString stringWithFormat:@"%gk",f/1000],NSMakePoint(x,plot.origin.y-15),.5);
    }
    [NSColor.separatorColor setStroke]; grid.lineWidth=.6; [grid stroke];
    NSBezierPath *reference=[NSBezierPath bezierPath];
    [reference moveToPoint:NSMakePoint(NSMinX(plot),NSMidY(plot))];
    [reference lineToPoint:NSMakePoint(NSMaxX(plot),NSMidY(plot))];
    [NSColor.secondaryLabelColor setStroke];
    reference.lineWidth=1.25;
    [reference stroke];
    caption(@"Frequency response (dB relative to bypass)",NSMakePoint(plot.origin.x,NSMaxY(plot)+8),0);
    caption(@"Frequency (Hz)",NSMakePoint(NSMidX(plot),plot.origin.y-30),.5);
    [NSGraphicsContext saveGraphicsState]; NSRectClip(plot);
    NSBezierPath *path=[NSBezierPath bezierPath]; BOOL connected=NO;
    for(int i=0;i<FIRPlotPoints;i++) {
        NSPoint q=points[i];
        if(!isfinite(q.y)) { connected=NO; continue; }
        q.y=plot.origin.y+(q.y-low)*plot.size.height/(high-low);
        if(connected) [path lineToPoint:q]; else [path moveToPoint:q];
        connected=YES;
    }
    [NSColor.controlAccentColor setStroke]; path.lineWidth=2; [path stroke];
    drawHeadroomCeiling(plot,preamp,clippingRisk);
    drawToneMarker(plot,_toneFrequency);
    [NSGraphicsContext restoreGraphicsState];
}
@end
