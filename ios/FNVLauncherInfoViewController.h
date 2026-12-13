#pragma once
#import <UIKit/UIKit.h>

typedef NS_ENUM(NSInteger, FNVLauncherPage) {
    FNVLauncherPageFiles, FNVLauncherPageSupport, FNVLauncherPageAbout
};

@interface FNVLauncherInfoViewController : UITableViewController
- (instancetype)initWithPage:(FNVLauncherPage)page root:(NSURL *)root expectedHash:(NSString *)hash;
@property (nonatomic, copy) void (^onRecheck)(void);
@end
