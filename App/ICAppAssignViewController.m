// lang: ObjC, file: ICAppAssignViewController.m
// Shows all profiles as a radio list; user picks which profile to assign to the bundle.
#import "ICAppAssignViewController.h"
#import "ICPrefsManager.h"

@interface ICAppAssignViewController ()
@property (nonatomic, copy)   NSString             *bundleId;
@property (nonatomic, strong) NSArray<NSString *>  *profileIds;
@property (nonatomic, strong) NSArray<NSDictionary *> *profiles;
@property (nonatomic, copy)   NSString             *selectedId;
@end

@implementation ICAppAssignViewController

- (instancetype)initWithBundleId:(NSString *)bundleId {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    _bundleId = bundleId;
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = _bundleId;
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"Save"
                                         style:UIBarButtonItemStyleDone
                                        target:self action:@selector(save)];

    ICPrefsManager *pm = [ICPrefsManager shared];
    NSDictionary *allProfiles = pm.profiles;
    _profileIds = [allProfiles.allKeys sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        return [allProfiles[a][@"name"] compare:allProfiles[b][@"name"]];
    }];
    NSMutableArray *arr = [NSMutableArray array];
    for (NSString *pid in _profileIds) [arr addObject:allProfiles[pid]];
    _profiles   = arr;
    _selectedId = pm.apps[_bundleId];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return 2; }

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    return s == 0 ? 1 : _profileIds.count;
}

- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)s {
    return s == 0 ? @"App" : @"Assign Profile";
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];

    if (ip.section == 0) {
        cell.textLabel.text       = _bundleId;
        cell.detailTextLabel.text = @"Bundle Identifier";
        cell.selectionStyle       = UITableViewCellSelectionStyleNone;
        return cell;
    }

    NSString *pid    = _profileIds[ip.row];
    NSDictionary *p  = _profiles[ip.row];
    cell.textLabel.text       = p[@"name"] ?: @"Unnamed";
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@  iOS %@",
        p[@"model"] ?: @"?", p[@"systemVersion"] ?: @"?"];
    cell.accessoryType = [pid isEqualToString:_selectedId]
        ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    if (ip.section != 1) return;
    _selectedId = _profileIds[ip.row];
    [tv reloadSections:[NSIndexSet indexSetWithIndex:1]
      withRowAnimation:UITableViewRowAnimationNone];
}

- (void)save {
    [[ICPrefsManager shared] setProfileId:_selectedId forApp:_bundleId];
    [self.navigationController popViewControllerAnimated:YES];
}

@end
