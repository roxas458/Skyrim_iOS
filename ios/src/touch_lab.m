#import "touch_lab.h"
#import <GameController/GameController.h>
#include "ios_touch.h"
#include <stdint.h>
#include <math.h>

typedef struct { const char *label; uint16_t bit; int role; float x,y; } LabButton;
static const LabButton buttons[]={
 {"A",0x1000,IOS_TOUCH_BUTTON,.84,.82},{"B",0x2000,IOS_TOUCH_BUTTON,.94,.64},
 {"X",0x4000,IOS_TOUCH_BUTTON,.74,.64},{"Y",0x8000,IOS_TOUCH_BUTTON,.84,.46},
 {"LB",0x100,IOS_TOUCH_BUTTON,.15,.13},{"RB",0x200,IOS_TOUCH_BUTTON,.85,.13},
 {"LT",0,IOS_TOUCH_LT,.05,.13},{"RT",0,IOS_TOUCH_RT,.95,.13},
 {"Back",0x20,IOS_TOUCH_BUTTON,.37,.13},{"Menu",0x10,IOS_TOUCH_BUTTON,.63,.13},
 {"Up",1,IOS_TOUCH_BUTTON,.31,.57},{"Down",2,IOS_TOUCH_BUTTON,.31,.85},
 {"Left",4,IOS_TOUCH_BUTTON,.25,.71},{"Right",8,IOS_TOUCH_BUTTON,.37,.71}
};
@interface LabSurface : UIView
@property(nonatomic) CGFloat buttonScale;
@property(nonatomic) CGFloat controlOpacity;
@property(nonatomic) CGFloat sensitivity;
@property(nonatomic) IOSTouchModel model;
- (void)reset;
@end
@implementation LabSurface
- (instancetype)initWithFrame:(CGRect)frame {
 if((self=[super initWithFrame:frame])) {
  self.multipleTouchEnabled=YES;self.backgroundColor=[UIColor colorWithWhite:.075 alpha:1];
  _buttonScale=1;_controlOpacity=.75;_sensitivity=1;ios_touch_init(&_model,55,1);
 }
 return self;
}
- (CGFloat)radius {return MIN(self.bounds.size.width*.045,self.bounds.size.height*.105)*self.buttonScale;}
- (CGPoint)centerFor:(LabButton)b {return CGPointMake(b.x*self.bounds.size.width,b.y*self.bounds.size.height);}
- (void)reset {ios_touch_reset(&_model);[self setNeedsDisplay];}
- (void)setSensitivity:(CGFloat)v {_sensitivity=v;_model.sensitivity=(float)v;[self reset];}
- (void)setButtonScale:(CGFloat)v {_buttonScale=v;[self reset];}
- (void)setControlOpacity:(CGFloat)v {_controlOpacity=v;[self setNeedsDisplay];}
- (void)drawRect:(CGRect)rect {
 (void)rect;
 IOSTouchState s=ios_touch_state(&_model);
 CGFloat w=self.bounds.size.width,h=self.bounds.size.height,r=self.radius;
 NSDictionary *attrs=@{NSFontAttributeName:[UIFont boldSystemFontOfSize:11],NSForegroundColorAttributeName:[UIColor whiteColor]};
 for(unsigned i=0;i<sizeof buttons/sizeof buttons[0];i++){
  LabButton b=buttons[i];CGPoint p=[self centerFor:b];
  BOOL on=b.role==IOS_TOUCH_LT?s.lt!=0:b.role==IOS_TOUCH_RT?s.rt!=0:(s.buttons&b.bit)!=0;
  [(on?[UIColor colorWithRed:.35 green:.65 blue:.95 alpha:1]:[UIColor colorWithWhite:.45 alpha:self.controlOpacity]) setFill];
  [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(p.x-r,p.y-r,2*r,2*r)] fill];
  NSString *t=[NSString stringWithUTF8String:b.label];CGSize z=[t sizeWithAttributes:attrs];
  [t drawAtPoint:CGPointMake(p.x-z.width/2,p.y-z.height/2) withAttributes:attrs];
 }
 CGPoint c=CGPointMake(.12*w,.72*h);CGFloat rad=MIN(.095*w,.23*h);
 [[UIColor colorWithWhite:.6 alpha:self.controlOpacity] setStroke];
 UIBezierPath *ring=[UIBezierPath bezierPathWithOvalInRect:CGRectMake(c.x-rad,c.y-rad,2*rad,2*rad)];ring.lineWidth=2;[ring stroke];
 CGPoint knob=CGPointMake(c.x+rad*s.lx/32767.0,c.y-rad*s.ly/32767.0);
 [[UIColor colorWithWhite:.85 alpha:self.controlOpacity] setFill];
 [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(knob.x-rad*.33,knob.y-rad*.33,rad*.66,rad*.66)] fill];
 [@"LOOK / drag" drawAtPoint:CGPointMake(.49*w,.62*h) withAttributes:attrs];
}
- (uint64_t)ident:(UITouch *)t {return (uint64_t)(uintptr_t)(__bridge void *)t;}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
 (void)event;
 for(UITouch *t in touches){
  CGPoint p=[t locationInView:self];int role=0;uint16_t bit=0;
  for(unsigned i=0;i<sizeof buttons/sizeof buttons[0];i++){
   CGPoint c=[self centerFor:buttons[i]];
   if(hypot(p.x-c.x,p.y-c.y)<=self.radius){role=buttons[i].role;bit=buttons[i].bit;break;}
  }
  CGPoint origin=p;
  if(!role){role=p.x<self.bounds.size.width*.44?IOS_TOUCH_MOVE:IOS_TOUCH_LOOK;
   if(role==IOS_TOUCH_MOVE) origin=CGPointMake(.12*self.bounds.size.width,.72*self.bounds.size.height);
  }
  _model.radius=(float)MIN(.095*self.bounds.size.width,.23*self.bounds.size.height);
  ios_touch_begin(&_model,[self ident:t],role,bit,p.x,p.y,origin.x,origin.y);
 }
 [self setNeedsDisplay];
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
 (void)event;for(UITouch *t in touches){CGPoint p=[t locationInView:self];ios_touch_move(&_model,[self ident:t],p.x,p.y);}
 [self setNeedsDisplay];
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
 (void)event;for(UITouch *t in touches)ios_touch_end(&_model,[self ident:t]);[self setNeedsDisplay];
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {[self touchesEnded:touches withEvent:event];}
@end

@interface SkyrimTouchLab ()
@property(nonatomic,strong) LabSurface *surface;
@property(nonatomic,strong) UILabel *status;
@property(nonatomic,strong) NSTimer *timer;
@end
@implementation SkyrimTouchLab
- (void)viewDidLoad {
 [super viewDidLoad];self.view.backgroundColor=UIColor.blackColor;
 self.surface=[[LabSurface alloc]initWithFrame:CGRectZero];
 self.status=[UILabel new];self.status.textColor=UIColor.whiteColor;self.status.font=[UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];self.status.numberOfLines=2;
 UIButton *close=[UIButton buttonWithType:UIButtonTypeSystem];[close setTitle:@"Close" forState:UIControlStateNormal];[close addTarget:self action:@selector(closeLab) forControlEvents:UIControlEventTouchUpInside];
 UIStackView *top=[[UIStackView alloc]initWithArrangedSubviews:@[close,self.status]];top.spacing=10;
 UIStackView *settings=[UIStackView new];settings.distribution=UIStackViewDistributionFillEqually;settings.spacing=10;
 NSArray *keys=@[@"Touch size",@"Opacity",@"Look sensitivity"];
 NSArray *savedKeys=@[@"touch.size",@"touch.opacity",@"touch.sensitivity"];
 for(int i=0;i<3;i++){
  UILabel *label=[UILabel new];label.text=keys[i];label.textColor=UIColor.lightGrayColor;label.font=[UIFont systemFontOfSize:11];
  UISlider *s=[UISlider new];s.tag=i;s.minimumValue=i==1?.25:.7;s.maximumValue=i==2?2:i==1?1:1.4;
  NSNumber *saved=[NSUserDefaults.standardUserDefaults objectForKey:savedKeys[i]];
  s.value=saved?saved.floatValue:(i==1?.75:1);
  [s addTarget:self action:@selector(changeSetting:) forControlEvents:UIControlEventValueChanged];[self changeSetting:s];
  UIStackView *col=[[UIStackView alloc]initWithArrangedSubviews:@[label,s]];col.axis=UILayoutConstraintAxisVertical;[settings addArrangedSubview:col];
 }
 UIStackView *all=[[UIStackView alloc]initWithArrangedSubviews:@[top,self.surface,settings]];all.axis=UILayoutConstraintAxisVertical;all.spacing=4;all.translatesAutoresizingMaskIntoConstraints=NO;[self.view addSubview:all];
 UILayoutGuide *safe=self.view.safeAreaLayoutGuide;
 [NSLayoutConstraint activateConstraints:@[[all.topAnchor constraintEqualToAnchor:safe.topAnchor],[all.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],[all.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:8],[all.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-8],[self.surface.heightAnchor constraintGreaterThanOrEqualToConstant:100]]];
}
- (void)changeSetting:(UISlider *)s {
 NSArray *keys=@[@"touch.size",@"touch.opacity",@"touch.sensitivity"];
 [NSUserDefaults.standardUserDefaults setFloat:s.value forKey:keys[s.tag]];
 if(s.tag==0)self.surface.buttonScale=s.value;else if(s.tag==1)self.surface.controlOpacity=s.value;else self.surface.sensitivity=s.value;
}
- (void)viewDidAppear:(BOOL)animated {
 [super viewDidAppear:animated];[self.surface reset];
 [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(inactive:) name:UIApplicationWillResignActiveNotification object:nil];
 __weak typeof(self) weakSelf=self;self.timer=[NSTimer scheduledTimerWithTimeInterval:1.0/30 repeats:YES block:^(NSTimer *t){(void)t;[weakSelf refresh];}];
}
- (void)viewWillDisappear:(BOOL)animated {
 [super viewWillDisappear:animated];[self.timer invalidate];self.timer=nil;[self.surface reset];[NSNotificationCenter.defaultCenter removeObserver:self];
}
- (void)inactive:(NSNotification *)n {(void)n;[self.surface reset];}
- (void)closeLab {[self dismissViewControllerAnimated:YES completion:nil];}
- (void)refresh {
 IOSTouchModel m=self.surface.model;IOSTouchState s=ios_touch_state(&m);
 GCController *controller=GCController.controllers.firstObject;GCExtendedGamepad *p=controller.extendedGamepad;
 NSString *pad=p?[NSString stringWithFormat:@"Pad %@ L %.2f/%.2f R %.2f/%.2f A %d",controller.vendorName?:@"",p.leftThumbstick.xAxis.value,p.leftThumbstick.yAxis.value,p.rightThumbstick.xAxis.value,p.rightThumbstick.yAxis.value,p.buttonA.isPressed]:@"No extended gamepad";
 self.status.text=[NSString stringWithFormat:@"Touch L %d/%d R %d/%d B %04x LT %u RT %u\n%@",s.lx,s.ly,s.rx,s.ry,(unsigned)s.buttons,(unsigned)s.lt,(unsigned)s.rt,pad];
}
@end
