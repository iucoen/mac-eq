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
@implementation ResponseView
- (void)setSampleRate:(double)rate { _sampleRate=rate; self.needsDisplay=YES; }
- (void)setPreset:(struct EqualizerPreset)preset { _preset=preset; self.needsDisplay=YES; }
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    double rate=_sampleRate>0 ? _sampleRate : 48000;
    NSRect plot=NSMakeRect(40,35,NSWidth(self.bounds)-58,NSHeight(self.bounds)-60);
    struct BiQuadIIRFilter stages[MAX_EQ_FILTERS];
    EqualizerLoadFilters(&_preset,(unsigned)rate,stages);
    double limit=fmin(20000,rate/2);
    NSMutableArray<NSNumber *> *samples=[NSMutableArray array];
    for(int i=0;i<=640;i++) [samples addObject:@(20*pow(limit/20,i/640.0))];
    for(int i=0;i<_preset.num_filters;i++) {
        double fc=fmin(_preset.filters[i].fc,(unsigned)(rate/2)-1);
        if(fc>=20 && fc<=limit) [samples addObject:@(fc)];
    }
    [samples sortUsingSelector:@selector(compare:)];
    double lo=-6,hi=6;
    NSPoint points[641+MAX_EQ_FILTERS];
    for(NSUInteger i=0;i<samples.count;i++) {
        double f=samples[i].doubleValue;
        double db=responseDB(stages,_preset.num_filters,f,rate);
        points[i]=NSMakePoint(NSMinX(plot)+plot.size.width*log10(f/20)/3,db);
        lo=fmin(lo,fmax(-120,db)); hi=fmax(hi,db);
    }
    double step=6;
    while ((hi-lo)/step>5) step*=2;
    lo=floor(lo/step)*step; hi=ceil(hi/step)*step;
    NSBezierPath *grid=[NSBezierPath bezierPath];
    for(double db=lo;db<=hi;db+=step) {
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
    caption(@"EQ response · Gain (dB)",NSMakePoint(plot.origin.x,NSMaxY(plot)+6),0);
    caption([NSString stringWithFormat:_sampleRate>0 ? @"%g kHz" : @"Preview at %g kHz",rate/1000],
            NSMakePoint(NSMaxX(plot),NSMaxY(plot)+6),1);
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
    [NSGraphicsContext restoreGraphicsState];
}
@end
