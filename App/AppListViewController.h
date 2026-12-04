// AppListViewController.h
#import <UIKit/UIKit.h>
@interface AppListViewController : UITableViewController <UISearchResultsUpdating>
@property (copy) void (^onSelect)(NSString *bundleId);
@end
