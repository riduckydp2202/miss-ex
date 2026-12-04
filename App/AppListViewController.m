// AppListViewController.m
#import "AppListViewController.h"

@interface AppInfo : NSObject
@property NSString *name;
@property NSString *bid;
@end
@implementation AppInfo @end

@implementation AppListViewController {
    NSArray<AppInfo *> *_all;
    NSArray<AppInfo *> *_shown;
    UISearchController *_sc;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Select App";
    self.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemCancel
                                                      target:self action:@selector(dismiss)];
    _sc = [[UISearchController alloc] initWithSearchResultsController:nil];
    _sc.searchResultsUpdater = self;
    _sc.obscuresBackgroundDuringPresentation = NO;
    self.navigationItem.searchController = _sc;
    [self loadApps];
}

- (void)loadApps {
    NSMutableArray *apps = [NSMutableArray array];

    // LSApplicationWorkspace — available on jailbreak
    Class WS = NSClassFromString(@"LSApplicationWorkspace");
    if (WS) {
        NSArray *list = [[WS performSelector:@selector(defaultWorkspace)]
                              performSelector:@selector(allApplications)];
        for (id proxy in list) {
            AppInfo *a = [AppInfo new];
            a.bid  = [proxy performSelector:@selector(applicationIdentifier)];
            a.name = ([proxy performSelector:@selector(localizedName)] ?: a.bid);
            if (a.bid.length) [apps addObject:a];
        }
    } else {
        // Fallback: scan bundle containers
        for (NSString *dir in @[@"/var/containers/Bundle/Application",
                                @"/private/var/containers/Bundle/Application"]) {
            for (NSString *uuid in [NSFileManager.defaultManager
                                        contentsOfDirectoryAtPath:dir error:nil]) {
                NSString *base = [dir stringByAppendingPathComponent:uuid];
                for (NSString *item in [NSFileManager.defaultManager
                                            contentsOfDirectoryAtPath:base error:nil]) {
                    if (![item hasSuffix:@".app"]) continue;
                    NSDictionary *plist = [NSDictionary dictionaryWithContentsOfFile:
                        [[[base stringByAppendingPathComponent:item]
                            stringByAppendingPathComponent:@"Info.plist"] copy]];
                    if (!plist[@"CFBundleIdentifier"]) continue;
                    AppInfo *a = [AppInfo new];
                    a.bid  = plist[@"CFBundleIdentifier"];
                    a.name = plist[@"CFBundleDisplayName"] ?: plist[@"CFBundleName"] ?: a.bid;
                    [apps addObject:a];
                }
            }
        }
    }

    _all = _shown = [apps sortedArrayUsingComparator:^(AppInfo *x, AppInfo *y){
        return [x.name localizedCaseInsensitiveCompare:y.name];
    }];
    [self.tableView reloadData];
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    return _shown.count;
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *c = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    AppInfo *a = _shown[ip.row];
    c.textLabel.text       = a.name;
    c.detailTextLabel.text = a.bid;
    return c;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    if (self.onSelect) self.onSelect(_shown[ip.row].bid);
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)updateSearchResultsForSearchController:(UISearchController *)sc {
    NSString *q = sc.searchBar.text;
    _shown = q.length ? [_all filteredArrayUsingPredicate:
        [NSPredicate predicateWithFormat:@"name CONTAINS[cd] %@ OR bid CONTAINS[cd] %@",q,q]]
                      : _all;
    [self.tableView reloadData];
}

- (void)dismiss { [self dismissViewControllerAnimated:YES completion:nil]; }

@end
