// lang: ObjC, file: ICSimpleViewController.m
// 2 switches + seed display + regenerate button. No profiles. No assignments.
#import "ICSimpleViewController.h"
#import <CoreFoundation/CoreFoundation.h>
#include <unistd.h>

// ==================== PREFS ====================

static NSString *prefs_path(void) {
    return access("/var/jb/var/mobile/Library/Preferences", F_OK) == 0
        ? @"/var/jb/var/mobile/Library/Preferences/com.noob.iclean.plist"
        : @"/var/mobile/Library/Preferences/com.noob.iclean.plist";
}

static NSMutableDictionary *load_prefs(void) {
    NSDictionary *raw = [NSDictionary dictionaryWithContentsOfFile:prefs_path()];
    NSMutableDictionary *d = raw ? [raw mutableCopy] : [NSMutableDictionary dictionary];
    // Generate seed on first run
    if (![d[@"seed"] length]) {
        d[@"seed"] = [[NSUUID UUID] UUIDString];
    }
    return d;
}

static void save_prefs(NSDictionary *d) {
    NSString *path = prefs_path();
    [[NSFileManager defaultManager]
        createDirectoryAtPath:path.stringByDeletingLastPathComponent
   withIntermediateDirectories:YES attributes:nil error:nil];
    [d writeToFile:path atomically:YES];
    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        CFSTR("com.noob.iclean.reload"),
        NULL, NULL, TRUE);
}

// ==================== VC ====================

typedef NS_ENUM(NSInteger, Section) {
    SectionToggles = 0,
    SectionIdentity,
    SectionInfo,
    SectionCount
};

@interface ICSimpleViewController ()
@property (nonatomic, strong) NSMutableDictionary *prefs;
@end

@implementation ICSimpleViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"iClean";
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 56;
    self.prefs = load_prefs();
    save_prefs(self.prefs); // persist generated seed immediately
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return SectionCount; }

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    if (s == SectionToggles)  return 2;
    if (s == SectionIdentity) return 2;  // current IDFV + regenerate
    if (s == SectionInfo)     return 1;
    return 0;
}

- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)s {
    return @[@"Protection", @"Device Identity", @""][s];
}

- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)s {
    if (s == SectionToggles)
        return @"Enabled: presents a fresh device fingerprint to fraud systems. "
               @"Hide JB: hides jailbreak indicators (required for most apps).";
    if (s == SectionIdentity)
        return @"Your IDFV, serial, and MAC are derived from this seed. "
               @"Regenerate creates a completely new device identity — "
               @"use this if Shopee has already seen the current one.";
    if (s == SectionInfo)
        return @"Keychain and UserDefaults identity storage is blocked while "
               @"Enabled is ON. No configuration needed beyond these two switches.";
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    if (ip.section == SectionToggles) {
        UITableViewCell *cell = [[UITableViewCell alloc]
            initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;

        UISwitch *sw = [[UISwitch alloc] init];
        [sw addTarget:self action:@selector(toggled:)
         forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
        sw.tag = ip.row;

        if (ip.row == 0) {
            cell.textLabel.text       = @"Enabled";
            cell.detailTextLabel.text = @"Fresh device identity — IDFV, serial, MAC, Keychain";
            sw.on = [self.prefs[@"enabled"] boolValue];
        } else {
            cell.textLabel.text       = @"Hide Jailbreak";
            cell.detailTextLabel.text = @"File system, process, dylib, environment hiding";
            sw.on = [self.prefs[@"hideJB"] boolValue];
        }
        return cell;
    }

    if (ip.section == SectionIdentity) {
        if (ip.row == 0) {
            // Current IDFV
            UITableViewCell *cell = [[UITableViewCell alloc]
                initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            cell.textLabel.text = @"Current IDFV";
            cell.textLabel.font = [UIFont systemFontOfSize:14];
            NSString *seed = self.prefs[@"seed"] ?: @"—";
            cell.detailTextLabel.text = seed;
            cell.detailTextLabel.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
            cell.detailTextLabel.numberOfLines = 2;
            cell.detailTextLabel.adjustsFontSizeToFitWidth = YES;
            return cell;
        } else {
            // Regenerate button
            UITableViewCell *cell = [[UITableViewCell alloc]
                initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
            cell.textLabel.text            = @"Regenerate Identity";
            cell.textLabel.textColor       = UIColor.systemRedColor;
            cell.textLabel.textAlignment   = NSTextAlignmentCenter;
            cell.textLabel.font            = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
            return cell;
        }
    }

    if (ip.section == SectionInfo) {
        UITableViewCell *cell = [[UITableViewCell alloc]
            initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.textLabel.text = @"Hooks active";
        cell.textLabel.font = [UIFont systemFontOfSize:14];
        cell.detailTextLabel.text =
            @"19 fishhook symbols · IDFV · IOKit serial · Keychain "
             "· UserDefaults · MAC · dyld filter · JB path hide · fork";
        cell.detailTextLabel.numberOfLines = 0;
        cell.detailTextLabel.font = [UIFont systemFontOfSize:11];
        return cell;
    }

    return [UITableViewCell new];
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    if (ip.section != SectionIdentity || ip.row != 1) return;
    [self confirmRegenerate];
}

#pragma mark - Actions

- (void)toggled:(UISwitch *)sw {
    NSString *key = sw.tag == 0 ? @"enabled" : @"hideJB";
    self.prefs[key] = @(sw.isOn);
    save_prefs(self.prefs);
    // Visual feedback — brief tint flash
    sw.onTintColor = sw.isOn ? UIColor.systemGreenColor : UIColor.systemGrayColor;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        sw.onTintColor = nil;
    });
}

- (void)confirmRegenerate {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"Regenerate Identity?"
        message:@"This creates a new IDFV, serial, and MAC. "
                 @"Use this only if Shopee has already flagged the current identity. "
                 @"Force-kill Shopee after regenerating."
        preferredStyle:UIAlertControllerStyleAlert];

    [alert addAction:[UIAlertAction
        actionWithTitle:@"Regenerate" style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction *a) {
            self.prefs[@"seed"] = [[NSUUID UUID] UUIDString];
            save_prefs(self.prefs);
            [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:SectionIdentity]
                          withRowAnimation:UITableViewRowAnimationFade];
            // Show confirmation
            UIAlertController *done = [UIAlertController
                alertControllerWithTitle:@"Done"
                message:@"New identity generated. Force-kill Shopee and reopen."
                preferredStyle:UIAlertControllerStyleAlert];
            [done addAction:[UIAlertAction actionWithTitle:@"OK"
                style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:done animated:YES completion:nil];
        }]];

    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel"
        style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
