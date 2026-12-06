// lang: ObjC, file: ICSimpleViewController.m
// 2 switches (Enabled + Hide JB) + seed display + Regenerate button.
// Prefs saved to com.noob.iclean.plist; Darwin notification reloads tweak.

#import "ICSimpleViewController.h"
#import <CoreFoundation/CoreFoundation.h>
#include <unistd.h>

// ==================== PREFS ====================

static NSString *IC_prefs_path(void) {
    return access("/var/jb/var/mobile/Library/Preferences", F_OK) == 0
        ? @"/var/jb/var/mobile/Library/Preferences/com.noob.iclean.plist"
        : @"/var/mobile/Library/Preferences/com.noob.iclean.plist";
}

static NSMutableDictionary *IC_load(void) {
    NSDictionary *raw = [NSDictionary dictionaryWithContentsOfFile:IC_prefs_path()];
    NSMutableDictionary *d = raw ? [raw mutableCopy] : [NSMutableDictionary dictionary];
    if (![d[@"seed"] length])
        d[@"seed"] = [[NSUUID UUID] UUIDString];
    return d;
}

static void IC_save(NSDictionary *d) {
    NSString *dir = IC_prefs_path().stringByDeletingLastPathComponent;
    [[NSFileManager defaultManager]
        createDirectoryAtPath:dir
   withIntermediateDirectories:YES
                   attributes:nil
                        error:nil];
    [d writeToFile:IC_prefs_path() atomically:YES];
    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        CFSTR("com.noob.iclean.reload"),
        NULL, NULL, TRUE);
}

// ==================== SECTION ENUM ====================

typedef NS_ENUM(NSInteger, ICSection) {
    ICSectionToggles  = 0,
    ICSectionIdentity = 1,
    ICSectionInfo     = 2,
    ICSectionCount    = 3
};

// ==================== VIEW CONTROLLER ====================

@interface ICSimpleViewController ()
@property (nonatomic, strong) NSMutableDictionary *prefs;
@end

@implementation ICSimpleViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"iClean";
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 60;

    self.prefs = IC_load();
    IC_save(self.prefs);   // persist auto-generated seed on first launch
}

// ==================== TABLE DATA ====================

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv {
    return ICSectionCount;
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    switch ((ICSection)s) {
        case ICSectionToggles:  return 2;
        case ICSectionIdentity: return 2;   // current IDFV + Regenerate button
        case ICSectionInfo:     return 1;
        default:                return 0;
    }
}

- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)s {
    switch ((ICSection)s) {
        case ICSectionToggles:  return @"Protection";
        case ICSectionIdentity: return @"Device Identity";
        default:                return nil;
    }
}

- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)s {
    switch ((ICSection)s) {
        case ICSectionToggles:
            return @"Enabled: presents a fresh device fingerprint (IDFV, serial, MAC, "
                   @"Keychain, UserDefaults) to fraud detection systems.\n"
                   @"Hide JB: hides jailbreak indicators at C-level and ObjC-level.";
        case ICSectionIdentity:
            return @"The seed is your current device identity. IDFV, serial and MAC "
                   @"are derived from it — consistent per session, invisible to Shopee.\n"
                   @"Regenerate when you need a completely fresh identity.";
        case ICSectionInfo:
            return @"25 fishhook symbols active. No network traffic. "
                   @"No data leaves the device.";
        default:
            return nil;
    }
}

- (UITableViewCell *)tableView:(UITableView *)tv
         cellForRowAtIndexPath:(NSIndexPath *)ip {

    // ---- Toggles section ----
    if (ip.section == ICSectionToggles) {
        NSString *cellID = @"ToggleCell";
        UITableViewCell *cell =
            [tv dequeueReusableCellWithIdentifier:cellID];
        if (!cell) {
            cell = [[UITableViewCell alloc]
                        initWithStyle:UITableViewCellStyleSubtitle
                      reuseIdentifier:cellID];
            UISwitch *sw = [[UISwitch alloc] init];
            [sw addTarget:self action:@selector(switchToggled:)
         forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = sw;
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
        }
        UISwitch *sw = (UISwitch *)cell.accessoryView;
        if (ip.row == 0) {
            cell.textLabel.text       = @"Enabled";
            cell.detailTextLabel.text = @"Fresh IDFV · IOKit serial · Keychain · UserDefaults · MAC";
            sw.tag = 0;
            sw.on  = [self.prefs[@"enabled"] boolValue];
        } else {
            cell.textLabel.text       = @"Hide Jailbreak";
            cell.detailTextLabel.text = @"File system · dylib list · fork · environ · dlopen · shell";
            sw.tag = 1;
            sw.on  = [self.prefs[@"hideJB"] boolValue];
        }
        return cell;
    }

    // ---- Identity section ----
    if (ip.section == ICSectionIdentity) {
        if (ip.row == 0) {
            // Current seed display
            UITableViewCell *cell = [[UITableViewCell alloc]
                initWithStyle:UITableViewCellStyleSubtitle
              reuseIdentifier:nil];
            cell.selectionStyle    = UITableViewCellSelectionStyleNone;
            cell.textLabel.text    = @"Current IDFV";
            cell.textLabel.font    = [UIFont systemFontOfSize:14
                                                       weight:UIFontWeightMedium];
            NSString *seed = self.prefs[@"seed"] ?: @"—";
            cell.detailTextLabel.text = seed;
            cell.detailTextLabel.font =
                [UIFont monospacedSystemFontOfSize:11
                                            weight:UIFontWeightRegular];
            cell.detailTextLabel.numberOfLines    = 2;
            cell.detailTextLabel.lineBreakMode    = NSLineBreakByCharWrapping;
            return cell;
        } else {
            // Regenerate button
            UITableViewCell *cell = [[UITableViewCell alloc]
                initWithStyle:UITableViewCellStyleDefault
              reuseIdentifier:nil];
            cell.textLabel.text          = @"Regenerate Identity";
            cell.textLabel.textColor     = UIColor.systemRedColor;
            cell.textLabel.textAlignment = NSTextAlignmentCenter;
            cell.textLabel.font          = [UIFont systemFontOfSize:16
                                                             weight:UIFontWeightMedium];
            return cell;
        }
    }

    // ---- Info section ----
    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleSubtitle
      reuseIdentifier:nil];
    cell.selectionStyle    = UITableViewCellSelectionStyleNone;
    cell.textLabel.text    = @"Hooks active";
    cell.textLabel.font    = [UIFont systemFontOfSize:13];
    cell.detailTextLabel.text =
        @"fishhook · IOKit · Keychain · UserDefaults · MAC · "
         "dyld filter · JB paths · fork · dlopen · "
         "system · popen · opendir · getppid · MobileGestalt";
    cell.detailTextLabel.numberOfLines = 0;
    cell.detailTextLabel.font = [UIFont systemFontOfSize:11];
    return cell;
}

// ==================== ACTIONS ====================

- (void)tableView:(UITableView *)tv
didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    if (ip.section == ICSectionIdentity && ip.row == 1)
        [self confirmRegenerate];
}

- (void)switchToggled:(UISwitch *)sw {
    NSString *key = sw.tag == 0 ? @"enabled" : @"hideJB";
    self.prefs[key] = @(sw.isOn);
    IC_save(self.prefs);
}

- (void)confirmRegenerate {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"Regenerate Identity?"
        message:
            @"Creates a new IDFV, serial number and MAC address. "
            @"Use this if Shopee has already seen the current identity.\n\n"
            @"Force-kill Shopee after regenerating."
        preferredStyle:UIAlertControllerStyleAlert];

    [alert addAction:[UIAlertAction
        actionWithTitle:@"Regenerate"
                  style:UIAlertActionStyleDestructive
                handler:^(UIAlertAction *a) {
            self.prefs[@"seed"] = [[NSUUID UUID] UUIDString];
            IC_save(self.prefs);

            [self.tableView reloadSections:
                [NSIndexSet indexSetWithIndex:ICSectionIdentity]
                          withRowAnimation:UITableViewRowAnimationFade];

            UIAlertController *done = [UIAlertController
                alertControllerWithTitle:@"Done"
                message:@"New identity active. Force-kill Shopee and reopen."
                preferredStyle:UIAlertControllerStyleAlert];
            [done addAction:[UIAlertAction
                actionWithTitle:@"OK"
                          style:UIAlertActionStyleDefault
                        handler:nil]];
            [self presentViewController:done animated:YES completion:nil];
        }]];

    [alert addAction:[UIAlertAction
        actionWithTitle:@"Cancel"
                  style:UIAlertActionStyleCancel
                handler:nil]];

    [self presentViewController:alert animated:YES completion:nil];
}

@end
