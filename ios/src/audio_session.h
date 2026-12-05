#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
@interface SkyrimAudioSession : NSObject
+ (instancetype)shared;
- (void)startObserving;
- (void)playDiagnostic:(void (^)(NSString *status))completion;
@end
NS_ASSUME_NONNULL_END
