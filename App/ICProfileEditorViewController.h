#import <UIKit/UIKit.h>

@interface ICProfileEditorViewController : UITableViewController
- (instancetype)initWithProfileId:(NSString *)pid profile:(NSMutableDictionary *)profile;
@end
