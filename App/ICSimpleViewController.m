// lang: ObjC, file: ICSimpleViewController.m
// CHANGE button: wipes ALL Shopee local data + generates new identity.
// Shopee relaunches thinking it's a brand new device on a fresh install.

#import "ICSimpleViewController.h"
#import <CoreFoundation/CoreFoundation.h>
#import <Security/Security.h>
#include <unistd.h>
#include <spawn.h>

// ==================== PATHS ====================

static NSString *IC_prefs_path(void) {
    return access("/var/jb/var/mobile/Library/Preferences", F_OK) == 0
        ? @"/var/jb/var/mobile/Library/Preferences/com.noob.iclean.plist"
        : @"/var/mobile/Library/Preferences/com.noob.iclean.plist";
}

static NSString *IC_dylib_dir(void) {
    return access("/var/jb", F_OK) == 0
        ? @"/var/jb/Library/MobileSubstrate/DynamicLibraries"
        : @"/Library/MobileSubstrate/DynamicLibraries";
}

// ==================== PREFS ====================

static NSMutableDictionary *IC_load(void) {
    NSDictionary *raw = [NSDictionary dictionaryWithContentsOfFile:IC_prefs_path()];
    NSMutableDictionary *d = raw ? [raw mutableCopy] : [NSMutableDictionary dictionary];
    if (![d[@"seed"] length]) d[@"seed"] = [[NSUUID UUID] UUIDString];
    return d;
}

static void IC_save(NSDictionary *d) {
    NSString *dir = IC_prefs_path().stringByDeletingLastPathComponent;
    [[NSFileManager defaultManager]
        createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    [d writeToFile:IC_prefs_path() atomically:YES];
    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        CFSTR("com.noob.iclean.reload"), NULL, NULL, TRUE);
}

// ==================== INSTALLER ====================

static BOOL IC_tweakInstalled(void) {
    NSString *p = [IC_dylib_dir() stringByAppendingPathComponent:@"iCleanTweak.dylib"];
    return [[NSFileManager defaultManager] fileExistsAtPath:p];
}

static void IC_respring(void) {
    pid_t pid;
    const char *args[] = { "killall", "-9", "SpringBoard", NULL };
    if (posix_spawn(&pid, "/var/jb/usr/bin/killall", NULL, NULL, (char *const *)args, NULL) != 0)
        posix_spawn(&pid, "/usr/bin/killall", NULL, NULL, (char *const *)args, NULL);
}

// ==================== NUCLEAR WIPE ====================

static NSArray *IC_shopee_bundles(void) {
    return @[
        @"com.shopee.vn",   @"com.shopee.ShopeeSG", @"com.shopee.ShopeeTH",
        @"com.shopee.ShopeeID", @"com.shopee.ShopeePH", @"com.shopee.ShopeeMY",
        @"com.shopeebr.app", @"com.shopee.ShopeeVN",
    ];
}

// Find app/group container UUID by bundle ID
static NSString *IC_findContainer(NSString *baseDir, NSString *bundleId) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *items = [fm contentsOfDirectoryAtPath:baseDir error:nil];
    for (NSString *uuid in items) {
        NSString *meta = [NSString stringWithFormat:
            @"%@/%@/.com.apple.mobile_container_manager.metadata.plist",
            baseDir, uuid];
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:meta];
        if ([d[@"MCMMetadataIdentifier"] isEqualToString:bundleId])
            return [baseDir stringByAppendingPathComponent:uuid];
    }
    return nil;
}

// Wipe Library/ inside a container (preserves directory, deletes contents)
static void IC_clearLibrary(NSString *containerPath) {
    if (!containerPath) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *lib = [containerPath stringByAppendingPathComponent:@"Library"];
    NSArray *contents = [fm contentsOfDirectoryAtPath:lib error:nil];
    for (NSString *item in contents)
        [fm removeItemAtPath:[lib stringByAppendingPathComponent:item] error:nil];
}

// Delete Keychain entries for Shopee-related services
static void IC_nukeKeychain(void) {
    NSArray *classes = @[
        (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecClassInternetPassword,
    ];
    // Known service / account patterns Shopee uses
    NSArray *services = @[
        @"shopee", @"Shopee", @"shopeevn", @"ShopeeVN",
        @"device_id", @"deviceId", @"fingerprint", @"finger_print",
        @"client_id", @"clientId", @"install_id", @"installId",
        @"userid", @"user_id", @"token", @"session", @"did", @"DID",
    ];
    for (id cls in classes) {
        // Delete by service name
        for (NSString *svc in services) {
            NSDictionary *q = @{
                (__bridge id)kSecClass: cls,
                (__bridge id)kSecAttrService: svc,
                (__bridge id)kSecAttrSynchronizable:
                    (__bridge id)kSecAttrSynchronizableAny,
            };
            SecItemDelete((__bridge CFDictionaryRef)q);
        }
        // Delete by bundle ID as service (Shopee sometimes uses bundle as service key)
        for (NSString *bid in IC_shopee_bundles()) {
            NSDictionary *q = @{
                (__bridge id)kSecClass: cls,
                (__bridge id)kSecAttrService: bid,
                (__bridge id)kSecAttrSynchronizable:
                    (__bridge id)kSecAttrSynchronizableAny,
            };
            SecItemDelete((__bridge CFDictionaryRef)q);
        }
    }
}

// Kill Shopee process (before wipe so it can't write during deletion)
static void IC_killShopee(void) {
    NSArray *names = @[@"Shopee", @"shopee", @"ShopeeVN"];
    for (NSString *name in names) {
        pid_t pid;
        const char *args[] = { "killall", "-9", name.UTF8String, NULL };
        posix_spawn(&pid, "/var/jb/usr/bin/killall", NULL, NULL, (char *const *)args, NULL);
        posix_spawn(&pid, "/usr/bin/killall", NULL, NULL, (char *const *)args, NULL);
    }
}

// MAIN NUKE — wipes all Shopee local state
static NSDictionary *IC_nuke(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableDictionary *report = [NSMutableDictionary dictionary];
    int containers_wiped = 0;
    int prefs_deleted = 0;
    int groups_wiped = 0;

    for (NSString *bid in IC_shopee_bundles()) {
        // 1. App data container → wipe Library/
        NSString *appContainer = IC_findContainer(
            @"/var/mobile/Containers/Data/Application", bid);
        if (appContainer) {
            IC_clearLibrary(appContainer);
            // Also wipe Documents/ (cached order data, encrypted device tokens)
            NSString *docs = [appContainer stringByAppendingPathComponent:@"Documents"];
            NSArray *items = [fm contentsOfDirectoryAtPath:docs error:nil];
            for (NSString *f in items)
                [fm removeItemAtPath:[docs stringByAppendingPathComponent:f] error:nil];
            containers_wiped++;
        }

        // 2. UserDefaults plist (outside the container)
        NSArray *prefsDirs = @[
            @"/var/mobile/Library/Preferences",
            @"/var/jb/var/mobile/Library/Preferences",
        ];
        for (NSString *dir in prefsDirs) {
            NSString *plist = [NSString stringWithFormat:@"%@/%@.plist", dir, bid];
            if ([fm removeItemAtPath:plist error:nil]) prefs_deleted++;
            // Also try suite variants
            NSString *suite = [NSString stringWithFormat:@"%@/group.%@.plist", dir, bid];
            [fm removeItemAtPath:suite error:nil];
        }

        // 3. Shared App Group container → wipe Library/
        for (NSString *prefix in @[@"", @"group."]) {
            NSString *groupId = [prefix stringByAppendingString:bid];
            NSString *groupContainer = IC_findContainer(
                @"/var/mobile/Containers/Shared/AppGroup", groupId);
            if (groupContainer) {
                IC_clearLibrary(groupContainer);
                groups_wiped++;
            }
        }
    }

    // 4. Nuke Keychain
    IC_nukeKeychain();

    // 5. Wipe shared WebKit storage (cross-app cookies)
    NSArray *webkitPaths = @[
        @"/var/mobile/Library/WebKit",
        @"/var/mobile/Library/Cookies",
    ];
    for (NSString *wkPath in webkitPaths) {
        NSArray *items = [fm contentsOfDirectoryAtPath:wkPath error:nil];
        for (NSString *f in items) {
            NSString *full = [wkPath stringByAppendingPathComponent:f];
            if ([f containsString:@"shopee"] || [f containsString:@"Shopee"])
                [fm removeItemAtPath:full error:nil];
        }
    }

    report[@"containers"] = @(containers_wiped);
    report[@"prefs"]      = @(prefs_deleted);
    report[@"groups"]     = @(groups_wiped);
    return report;
}

// ==================== SECTION ENUM ====================

typedef NS_ENUM(NSInteger, ICSection) {
    ICSectionChange   = 0,
    ICSectionInstall  = 1,
    ICSectionToggles  = 2,
    ICSectionIdentity = 3,
    ICSectionInfo     = 4,
    ICSectionCount    = 5
};

// ==================== VIEW CONTROLLER ====================

@interface ICSimpleViewController ()
@property (nonatomic, strong) NSMutableDictionary *prefs;
@property (nonatomic, assign) BOOL installed;
@end

@implementation ICSimpleViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title   = @"iClean";
    self.prefs   = IC_load();
    self.installed = IC_tweakInstalled();
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 60;
    IC_save(self.prefs);
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.installed = IC_tweakInstalled();
    [self.tableView reloadData];
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return ICSectionCount; }

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    switch ((ICSection)s) {
        case ICSectionChange:   return 1;
        case ICSectionInstall:  return self.installed ? 3 : 2;
        case ICSectionToggles:  return 2;
        case ICSectionIdentity: return 2;
        case ICSectionInfo:     return 1;
        default: return 0;
    }
}

- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)s {
    switch ((ICSection)s) {
        case ICSectionChange:   return @"Nuclear Option";
        case ICSectionInstall:  return @"Tweak";
        case ICSectionToggles:  return @"Protection";
        case ICSectionIdentity: return @"Device Identity";
        default: return nil;
    }
}

- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)s {
    switch ((ICSection)s) {
        case ICSectionChange:
            return @"Xóa sạch toàn bộ data Shopee (container, Keychain, cookies, prefs), "
                   @"tạo IDFV + serial + MAC mới. Shopee sẽ coi đây là thiết bị hoàn toàn mới "
                   @"khi mở lại.";
        case ICSectionToggles:
            return @"Enabled: fresh IDFV · IOKit · Keychain · UserDefaults · MAC.\n"
                   @"Hide JB: file system · dylib · fork · environ · dlopen · shell.";
        case ICSectionIdentity:
            return @"Seed = nguồn gốc của IDFV, serial, MAC. "
                   @"Regenerate khi cần identity mới mà không xóa data.";
        default: return nil;
    }
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {

    // ---- CHANGE section ----
    if (ip.section == ICSectionChange) {
        UITableViewCell *cell = [[UITableViewCell alloc]
            initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
        cell.textLabel.text = @"🔄  Thay Máy Mới";
        cell.textLabel.font = [UIFont systemFontOfSize:18 weight:UIFontWeightBold];
        cell.textLabel.textColor = UIColor.systemOrangeColor;
        cell.textLabel.textAlignment = NSTextAlignmentCenter;
        cell.detailTextLabel.text = @"Xóa data · Keychain · Cookies · Identity mới → Mở Shopee";
        cell.detailTextLabel.textAlignment = NSTextAlignmentCenter;
        cell.detailTextLabel.font = [UIFont systemFontOfSize:12];
        cell.backgroundColor = [UIColor.systemOrangeColor colorWithAlphaComponent:0.07];
        return cell;
    }

    // ---- Install section ----
    if (ip.section == ICSectionInstall) {
        UITableViewCell *cell = [[UITableViewCell alloc]
            initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
        if (ip.row == 0) {
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            cell.textLabel.text = self.installed ? @"✅  Installed" : @"⚠️  Not Installed";
            cell.textLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
            cell.detailTextLabel.text = IC_dylib_dir();
        } else if (ip.row == 1) {
            cell.textLabel.text = self.installed ? @"Update Tweak" : @"Install Tweak";
            cell.textLabel.textColor = UIColor.systemBlueColor;
            cell.textLabel.textAlignment = NSTextAlignmentCenter;
            cell.textLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
        } else {
            cell.textLabel.text = @"Respring Device";
            cell.textLabel.textColor = UIColor.systemOrangeColor;
            cell.textLabel.textAlignment = NSTextAlignmentCenter;
            cell.textLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
        }
        return cell;
    }

    // ---- Toggles section ----
    if (ip.section == ICSectionToggles) {
        UITableViewCell *cell = [[UITableViewCell alloc]
            initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        UISwitch *sw = [[UISwitch alloc] init];
        sw.tag = ip.row;
        [sw addTarget:self action:@selector(switchToggled:)
     forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
        if (ip.row == 0) {
            cell.textLabel.text = @"Enabled";
            cell.detailTextLabel.text = @"Fresh IDFV · IOKit · Keychain · UserDefaults · MAC";
            sw.on = [self.prefs[@"enabled"] boolValue];
        } else {
            cell.textLabel.text = @"Hide Jailbreak";
            cell.detailTextLabel.text = @"File system · dylib · fork · environ · dlopen · shell";
            sw.on = [self.prefs[@"hideJB"] boolValue];
        }
        return cell;
    }

    // ---- Identity section ----
    if (ip.section == ICSectionIdentity) {
        UITableViewCell *cell = [[UITableViewCell alloc]
            initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
        if (ip.row == 0) {
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            cell.textLabel.text = @"Current IDFV (Seed)";
            cell.textLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
            cell.detailTextLabel.text = self.prefs[@"seed"] ?: @"—";
            cell.detailTextLabel.font =
                [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
            cell.detailTextLabel.numberOfLines = 2;
        } else {
            cell.textLabel.text = @"Regenerate Identity Only";
            cell.textLabel.textColor = UIColor.systemRedColor;
            cell.textLabel.textAlignment = NSTextAlignmentCenter;
            cell.textLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
        }
        return cell;
    }

    // ---- Info ----
    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.textLabel.text = @"25 fishhook · MobileGestalt · SecItemDelete";
    cell.textLabel.font = [UIFont systemFontOfSize:12];
    cell.detailTextLabel.text =
        @"IOKit · Keychain · UserDefaults · MAC · dyld · "
         "JB paths · fork · dlopen · system · environ";
    cell.detailTextLabel.numberOfLines = 0;
    cell.detailTextLabel.font = [UIFont systemFontOfSize:11];
    return cell;
}

#pragma mark - Actions

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];

    if (ip.section == ICSectionChange && ip.row == 0)
        [self confirmChange];

    if (ip.section == ICSectionInstall) {
        if (ip.row == 1) [self performInstall];
        if (ip.row == 2 && self.installed) IC_respring();
    }

    if (ip.section == ICSectionIdentity && ip.row == 1)
        [self confirmRegenerate];
}

- (void)switchToggled:(UISwitch *)sw {
    self.prefs[sw.tag == 0 ? @"enabled" : @"hideJB"] = @(sw.isOn);
    IC_save(self.prefs);
}

#pragma mark - CHANGE

- (void)confirmChange {
    UIAlertController *a = [UIAlertController
        alertControllerWithTitle:@"🔄 Thay Máy Mới?"
        message:@"Thao tác này sẽ:\n\n"
                 @"• Tắt Shopee ngay lập tức\n"
                 @"• Xóa toàn bộ data Shopee\n"
                 @"  (container, Keychain, cookies, prefs)\n"
                 @"• Tạo IDFV / serial / MAC mới\n\n"
                 @"Shopee sẽ coi đây là thiết bị\n"
                 @"hoàn toàn mới khi mở lại."
        preferredStyle:UIAlertControllerStyleAlert];

    [a addAction:[UIAlertAction actionWithTitle:@"Làm Ngay 🔄"
        style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction *_) { [self performChange]; }]];
    [a addAction:[UIAlertAction actionWithTitle:@"Hủy"
        style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)performChange {
    // Show progress
    UIAlertController *progress = [UIAlertController
        alertControllerWithTitle:@"Đang xóa..."
        message:@"Vui lòng chờ"
        preferredStyle:UIAlertControllerStyleAlert];
    [self presentViewController:progress animated:YES completion:nil];

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
        // Step 1: Kill Shopee process
        IC_killShopee();
        [NSThread sleepForTimeInterval:0.5]; // let it die cleanly

        // Step 2: Nuke all Shopee data
        NSDictionary *report = IC_nuke();

        // Step 3: New identity
        self.prefs[@"seed"] = [[NSUUID UUID] UUIDString];
        IC_save(self.prefs);

        dispatch_async(dispatch_get_main_queue(), ^{
            [progress dismissViewControllerAnimated:YES completion:^{
                [self.tableView reloadData];

                NSString *msg = [NSString stringWithFormat:
                    @"Hoàn thành!\n\n"
                     @"• %@ app container đã xóa\n"
                     @"• %@ prefs file đã xóa\n"
                     @"• Keychain đã xóa\n"
                     @"• Identity mới: %@\n\n"
                     @"Mở Shopee — nó sẽ coi đây là thiết bị mới.",
                    report[@"containers"], report[@"prefs"],
                    [self.prefs[@"seed"] substringToIndex:8]];

                UIAlertController *done = [UIAlertController
                    alertControllerWithTitle:@"✅ Xong!"
                    message:msg
                    preferredStyle:UIAlertControllerStyleAlert];
                [done addAction:[UIAlertAction actionWithTitle:@"Mở Shopee"
                    style:UIAlertActionStyleDefault
                    handler:^(UIAlertAction *_) {
                        [[UIApplication sharedApplication]
                            openURL:[NSURL URLWithString:@"shopee://"]
                            options:@{}
                         completionHandler:nil];
                    }]];
                [done addAction:[UIAlertAction actionWithTitle:@"OK"
                    style:UIAlertActionStyleCancel handler:nil]];
                [self presentViewController:done animated:YES completion:nil];
            }];
        });
    });
}

#pragma mark - Install

- (void)performInstall {
    NSBundle *bundle = [NSBundle mainBundle];
    NSString *src = [bundle pathForResource:@"iCleanTweak" ofType:@"dylib"];
    NSString *src_plist = [bundle pathForResource:@"iCleanTweak" ofType:@"plist"];

    if (!src) {
        [self alert:@"Error"
            message:@"iCleanTweak.dylib không có trong bundle.\nRebuild bằng GitHub Actions."];
        return;
    }

    NSString *dir = IC_dylib_dir();
    NSString *dst = [dir stringByAppendingPathComponent:@"iCleanTweak.dylib"];
    NSString *dst_pls = [dir stringByAppendingPathComponent:@"iCleanTweak.plist"];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSError *err = nil;

    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    [fm removeItemAtPath:dst error:nil];
    [fm removeItemAtPath:dst_pls error:nil];

    if (![fm copyItemAtPath:src toPath:dst error:&err]) {
        [self alert:@"Install Failed" message:err.localizedDescription ?: @"Copy failed"];
        return;
    }
    if (src_plist) [fm copyItemAtPath:src_plist toPath:dst_pls error:nil];

    if (![self.prefs[@"enabled"] boolValue]) {
        self.prefs[@"enabled"] = @YES;
        self.prefs[@"hideJB"]  = @YES;
        IC_save(self.prefs);
    }
    self.installed = YES;
    [self.tableView reloadData];

    UIAlertController *a = [UIAlertController
        alertControllerWithTitle:@"Installed ✅"
        message:@"Respring để activate tweak."
        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"Respring Now"
        style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction *_) { IC_respring(); }]];
    [a addAction:[UIAlertAction actionWithTitle:@"Later"
        style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

#pragma mark - Regenerate

- (void)confirmRegenerate {
    UIAlertController *a = [UIAlertController
        alertControllerWithTitle:@"Regenerate Identity?"
        message:@"Chỉ đổi IDFV / serial / MAC.\n"
                 @"Không xóa data Shopee.\n\n"
                 @"Dùng 🔄 Thay Máy Mới nếu muốn xóa sạch hoàn toàn."
        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"Regenerate"
        style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction *_) {
            self.prefs[@"seed"] = [[NSUUID UUID] UUIDString];
            IC_save(self.prefs);
            [self.tableView reloadSections:
                [NSIndexSet indexSetWithIndex:ICSectionIdentity]
                          withRowAnimation:UITableViewRowAnimationFade];
        }]];
    [a addAction:[UIAlertAction actionWithTitle:@"Hủy"
        style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

#pragma mark - Helper

- (void)alert:(NSString *)title message:(NSString *)msg {
    UIAlertController *a = [UIAlertController
        alertControllerWithTitle:title message:msg
        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"OK"
        style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

@end
