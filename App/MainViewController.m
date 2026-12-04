// MainViewController.m
#import "MainViewController.h"
#import "ProfileManager.h"
#import "ProfileViewController.h"
#import "AppListViewController.h"

typedef NS_ENUM(NSInteger, Sec) {
    SecSettings = 0, SecProfiles, SecApps, SecCount
};

@implementation MainViewController {
    ProfileManager *_pm;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    _pm = ProfileManager.shared;
    self.title = @"iClean";
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
                                                      target:self action:@selector(addProfile)];
    self.navigationItem.leftBarButtonItem = self.editButtonItem;
}

- (void)viewWillAppear:(BOOL)a {
    [super viewWillAppear:a];
    [self.tableView reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return SecCount; }

- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)s {
    return (@[@"Settings", @"Profiles", @"App Mappings"])[s];
}

- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)s {
    if (s == SecApps) return @"Tap + to add an app, tap a row to change its profile.";
    return nil;
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    if (s == SecSettings)  return 2;
    if (s == SecProfiles)  return _pm.profiles.count;
    return _pm.appMappings.count + 1; // +1 -> Add App button
}

- (UITableViewCell *)tableView:(UITableView *)tv
         cellForRowAtIndexPath:(NSIndexPath *)ip {

    if (ip.section == SecSettings) {
        UITableViewCell *c = [[UITableViewCell alloc]
            initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        UISwitch *sw = [UISwitch new];
        c.accessoryView      = sw;
        c.selectionStyle     = UITableViewCellSelectionStyleNone;
        if (ip.row == 0) {
            c.textLabel.text = @"Enabled";
            sw.on = _pm.enabled;
            [sw addTarget:self action:@selector(toggleEnabled:)
         forControlEvents:UIControlEventValueChanged];
        } else {
            c.textLabel.text = @"Hide Jailbreak";
            sw.on = _pm.hideJailbreak;
            [sw addTarget:self action:@selector(toggleHideJB:)
         forControlEvents:UIControlEventValueChanged];
        }
        return c;
    }

    if (ip.section == SecProfiles) {
        UITableViewCell *c = [[UITableViewCell alloc]
            initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
        Profile *p = _pm.profiles[ip.row];
        c.textLabel.text       = p.name;
        c.detailTextLabel.text = [NSString stringWithFormat:@"%@ · iOS %@ · %@…",
            p.model, p.systemVersion, [p.idfv substringToIndex:MIN(8U, p.idfv.length)]];
        c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return c;
    }

    // SecApps
    NSArray *keys = [_pm.appMappings.allKeys sortedArrayUsingSelector:@selector(compare:)];
    if (ip.row == (NSInteger)keys.count) {
        UITableViewCell *c = [[UITableViewCell alloc]
            initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        c.textLabel.text      = @"+ Add App";
        c.textLabel.textColor = tv.tintColor;
        return c;
    }
    NSString *bid = keys[ip.row];
    Profile  *p   = [_pm profileWithId:_pm.appMappings[bid]];
    UITableViewCell *c = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    c.textLabel.text       = bid;
    c.detailTextLabel.text = p ? p.name : @"(no profile)";
    c.accessoryType        = UITableViewCellAccessoryDisclosureIndicator;
    return c;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];

    if (ip.section == SecProfiles) {
        [self.navigationController pushViewController:
            [[ProfileViewController alloc] initWithProfile:_pm.profiles[ip.row]]
                                             animated:YES];
        return;
    }
    if (ip.section == SecApps) {
        NSArray *keys = [_pm.appMappings.allKeys sortedArrayUsingSelector:@selector(compare:)];
        if (ip.row == (NSInteger)keys.count) { [self pickApp]; return; }
        [self pickProfileForBundleId:keys[ip.row]];
    }
}

- (BOOL)tableView:(UITableView *)tv canEditRowAtIndexPath:(NSIndexPath *)ip {
    return ip.section == SecProfiles ||
          (ip.section == SecApps &&
           ip.row < (NSInteger)_pm.appMappings.count);
}

- (void)tableView:(UITableView *)tv
commitEditingStyle:(UITableViewCellEditingStyle)style
forRowAtIndexPath:(NSIndexPath *)ip {
    if (style != UITableViewCellEditingStyleDelete) return;
    if (ip.section == SecProfiles) {
        [_pm deleteProfile:_pm.profiles[ip.row]];
    } else {
        NSArray *keys = [_pm.appMappings.allKeys sortedArrayUsingSelector:@selector(compare:)];
        [_pm.appMappings removeObjectForKey:keys[ip.row]];
        [_pm save];
    }
    [tv deleteRowsAtIndexPaths:@[ip] withRowAnimation:UITableViewRowAnimationAutomatic];
}

// MARK: - Actions

- (void)toggleEnabled:(UISwitch *)sw { _pm.enabled       = sw.on; [_pm save]; }
- (void)toggleHideJB:(UISwitch *)sw  { _pm.hideJailbreak = sw.on; [_pm save]; }

- (void)addProfile {
    Profile *p = Profile.newRandom;
    [_pm addProfile:p];
    [self.navigationController pushViewController:
        [[ProfileViewController alloc] initWithProfile:p] animated:YES];
}

- (void)pickApp {
    AppListViewController *vc = [[AppListViewController alloc] initWithStyle:UITableViewStylePlain];
    vc.onSelect = ^(NSString *bid) {
        if (!self->_pm.appMappings[bid])
            self->_pm.appMappings[bid] = @"";
        [self->_pm save];
        [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:SecApps]
                      withRowAnimation:UITableViewRowAnimationAutomatic];
        [self pickProfileForBundleId:bid];
    };
    [self presentViewController:[[UINavigationController alloc] initWithRootViewController:vc]
                       animated:YES completion:nil];
}

- (void)pickProfileForBundleId:(NSString *)bid {
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:bid message:@"Select profile"
        preferredStyle:UIAlertControllerStyleActionSheet];

    for (Profile *p in _pm.profiles)
        [sheet addAction:[UIAlertAction actionWithTitle:p.name style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [self->_pm assignProfileId:p.profileId toBundleId:bid];
            [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:SecApps]
                          withRowAnimation:UITableViewRowAnimationAutomatic];
        }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"Remove Profile" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        [self->_pm assignProfileId:nil toBundleId:bid];
        [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:SecApps]
                      withRowAnimation:UITableViewRowAnimationAutomatic];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:sheet animated:YES completion:nil];
}

@end
