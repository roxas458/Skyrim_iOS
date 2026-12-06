#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
@interface SkyrimGameData : NSObject
+ (NSURL *)gameURL;
+ (NSURL *)saveURL;
+ (BOOL)prepareDirectories:(NSError **)error;
+ (BOOL)validateImportedGame:(NSError **)error;
+ (NSString *)status;
+ (BOOL)importFolder:(NSURL *)source error:(NSError **)error;
@end
NS_ASSUME_NONNULL_END
