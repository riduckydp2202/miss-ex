// lang: ObjC, file: ICRootViewController.m
// Sections: Global Toggles / Profiles / App Assignments
#import "ICRootViewController.h"
#import "ICPrefsManager.h"
#import "ICProfileEditorViewController.h"
#import "ICAppAssignViewController.h"

typedef NS_ENUM(NSInteger, Section) {
    SectionGlobal = 0,
    SectionProfiles,
    SectionAssignments,
    SectionCount
};

static NSArray<NSDictionary *> *gGlobalRows;

@interface ICRootViewController ()
@property (nonatomic, strong) NSArray<NSString *> *profileIds;
@property (nonatomic, strong) NSArray<NSString *> *assignedBundles;
@end

@implementation ICRootViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"iClean";
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
                                                      target:self action:@selector(addTapped)];

    gGlobalRows = @[
        @{@"key": @"enabled",       @"title": @"Enabled",          @"detail": @"Master switch"},
        @{@"key": @"hideJailbreak", @"title": @"Hide Jailbreak",   @"detail": @"C-level + ObjC path hide"},
        @{@"key": @"useFishhook",   @"title": @"Use Fishhook",     @"detail": @"GOT rebind (recommended)"},
        @{@"key": @"deepHook",      @"title": @"Deep Hook",        @"detail": @"IOKit · Keychain · MAC · dyld filter"},
        @{@"key": @"safeMode",      @"title": @"Safe Mode",        @"detail": @"Disables MSHook path only"},
        @{@"key": @"debugLog",      @"title": @"Debug Log",        @"detail": @"os_log output"},
    ];
    [self reload];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reload];
}

- (void)reload {
    ICPrefsManager *pm = [ICPrefsManager shared];
    NSDictionary *profiles = [pm profiles];
    self.profileIds = [profiles.allKeys sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        return [profiles[a][@"name"] compare:profiles[b][@"name"]];
    }];
    NSDictionary *apps = [pm apps];
    self.assignedBundles = [apps.allKeys sortedArrayUsingSelector:@selector(compare:)];
    [self.tableView reloadData];
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return SectionCount; }

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)sec {
    if (sec == SectionGlobal)      return gGlobalRows.count;
    if (sec == SectionProfiles)    return self.profileIds.count;
    if (sec == SectionAssignments) return self.assignedBundles.count;
    return 0;
}

- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)sec {
    return @[@"Global", @"Profiles", @"App Assignments"][sec];
}

- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)sec {
    if (sec == SectionGlobal)
        return @"Recommended: Fishhook ON · Deep Hook ON · Safe Mode ON. "
               @"Pick a profile whose screen dims match your physical device.";
    if (sec == SectionProfiles)
        return @"Tap + to add a profile. Swipe to delete.";
    if (sec == SectionAssignments)
        return @"Swipe to remove an assignment.";
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    if (ip.section == SectionGlobal) {
        NSDictionary *row = gGlobalRows[ip.row];
        UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:@"Switch"];
        if (!cell) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                          reuseIdentifier:@"Switch"];
            UISwitch *sw = [[UISwitch alloc] init];
            [sw addTarget:self action:@selector(toggleChanged:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = sw;
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
        }
        cell.textLabel.text        = row[@"title"];
        cell.detailTextLabel.text  = row[@"detail"];
        cell.tag                   = ip.row;
        ((UISwitch *)cell.accessoryView).on = [[ICPrefsManager shared] boolForKey:row[@"key"]];
        ((UISwitch *)cell.accessoryView).tag = ip.row;
        return cell;
    }

    if (ip.section == SectionProfiles) {
        UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:@"Profile"];
        if (!cell) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                          reuseIdentifier:@"Profile"];
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        }
        NSString *pid = self.profileIds[ip.row];
        NSDictionary *prof = [ICPrefsManager shared].profiles[pid];
        cell.textLabel.text       = prof[@"name"] ?: @"Unnamed";
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%@  iOS %@  %@",
            prof[@"model"] ?: @"?", prof[@"systemVersion"] ?: @"?", prof[@"idfv"] ?: @""];
        return cell;
    }

    if (ip.section == SectionAssignments) {
        UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:@"Assign"];
        if (!cell) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1
                                          reuseIdentifier:@"Assign"];
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        }
        ICPrefsManager *pm = [ICPrefsManager shared];
        NSString *bundle   = self.assignedBundles[ip.row];
        NSString *pid      = pm.apps[bundle];
        NSString *pname    = pm.profiles[pid][@"name"] ?: @"(none)";
        cell.textLabel.text       = bundle;
        cell.detailTextLabel.text = pname;
        return cell;
    }

    return [UITableViewCell new];
}

#pragma mark - Actions

- (void)toggleChanged:(UISwitch *)sw {
    NSDictionary *row = gGlobalRows[sw.tag];
    [[ICPrefsManager shared] setBool:sw.isOn forKey:row[@"key"]];
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];

    if (ip.section == SectionProfiles) {
        NSString *pid   = self.profileIds[ip.row];
        NSDictionary *p = [ICPrefsManager shared].profiles[pid];
        ICProfileEditorViewController *vc = [[ICProfileEditorViewController alloc]
            initWithProfileId:pid profile:[p mutableCopy]];
        [self.navigationController pushViewController:vc animated:YES];
    }

    if (ip.section == SectionAssignments) {
        NSString *bundle = self.assignedBundles[ip.row];
        ICAppAssignViewController *vc = [[ICAppAssignViewController alloc]
            initWithBundleId:bundle];
        [self.navigationController pushViewController:vc animated:YES];
    }
}

- (void)tableView:(UITableView *)tv commitEditingStyle:(UITableViewCellEditingStyle)style
forRowAtIndexPath:(NSIndexPath *)ip {
    if (style != UITableViewCellEditingStyleDelete) return;
    if (ip.section == SectionProfiles) {
        [[ICPrefsManager shared] deleteProfileId:self.profileIds[ip.row]];
    }
    if (ip.section == SectionAssignments) {
        [[ICPrefsManager shared] removeApp:self.assignedBundles[ip.row]];
    }
    [self reload];
}

- (void)addTapped {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"Add" message:nil
        preferredStyle:UIAlertControllerStyleActionSheet];
    [alert addAction:[UIAlertAction actionWithTitle:@"New Profile" style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *a) { [self addProfile]; }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"New App Assignment" style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *a) { [self addAssignment]; }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)addProfile {
    NSString *pid = [[NSUUID UUID] UUIDString];
    NSMutableDictionary *prof = [@{
        @"name":          @"New Profile",
        @"model":         @"iPhone14,5",
        @"idfv":          [[NSUUID UUID] UUIDString],
        @"idfa":          [[NSUUID UUID] UUIDString],
        @"deviceName":    @"iPhone",
        @"systemVersion": @"16.7.5",
        @"modelDisplay":  @"iPhone",
        @"carrierName":   @"Viettel",
        @"mcc":           @"452",
        @"mnc":           @"01",
        @"timezone":      @"Asia/Ho_Chi_Minh",
        @"locale":        @"vi_VN",
        @"lat":           @"10.823099",
        @"lon":           @"106.629664",
    } mutableCopy];
    [[ICPrefsManager shared] setProfile:prof forId:pid];
    ICProfileEditorViewController *vc = [[ICProfileEditorViewController alloc]
        initWithProfileId:pid profile:prof];
    [self.navigationController pushViewController:vc animated:YES];
}

- (void)addAssignment {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"Bundle ID" message:@"Enter the target app's bundle identifier"
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder      = @"com.shopee.vn";
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"Add" style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *a) {
            NSString *bundle = alert.textFields.firstObject.text;
            if (!bundle.length) return;
            [[ICPrefsManager shared] setProfileId:nil forApp:bundle];
            [self reload];
            // Open the assignment editor immediately
            ICAppAssignViewController *vc = [[ICAppAssignViewController alloc]
                initWithBundleId:bundle];
            [self.navigationController pushViewController:vc animated:YES];
        }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
