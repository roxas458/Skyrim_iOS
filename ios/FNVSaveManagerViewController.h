#pragma once
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface FNVSaveManagerViewController : UITableViewController
- (instancetype)initWithGameRoot:(NSURL *)gameRoot;
@end

// Run on a worker before entering the game. Also drains any in-flight save commit.
void FNVBackupLatestSave(NSURL *gameRoot);

// Called under the shared save write lock before a Cloud download replaces an ESS.
NSURL * _Nullable FNVBackupCloudSave(NSURL *save, NSError **error);
NSArray<NSURL *> *FNVSaveCompanions(NSURL *save);

NS_ASSUME_NONNULL_END
