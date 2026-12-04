// lang: Logos/ObjC++, file: Tweak.xm, target: iOS 14-15 arm64 Rootless/Rootful, Theos/ElleKit/Substrate
// build: make package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=rootless
// links: Substrate/ElleKit, Foundation, UIKit, AdSupport, CoreTelephony, AppTrackingTransparency

#import <substrate.h>
#import <UIKit/UIKit.h>
#import <AdSupport/ASIdentifierManager.h>
#import <CoreTelephony/CTCarrier.h>
#include <sys/sysctl.h>
#include <sys/utsname.h>
#include <string.h>
#include <errno.h>
#include <unistd.h>

// ==================== PATHS ====================

#define PREFS_ROOTFUL  @"/var/mobile/Library/Preferences/com.noob.iclean.plist"
#define PREFS_ROOTLESS @"/var/jb/var/mobile/Library/Preferences/com.noob.iclean.plist"

static BOOL is_own_prefs_c(const char *p) {
    return p && strstr(p, "com.noob.iclean.plist") != NULL;
}

// ==================== STATE ====================

static NSDictionary *gProfile    = nil;
static BOOL          gHideJB     = NO;
static BOOL          gEnabled    = NO;
static BOOL          gDebugLog   = NO;
static BOOL          gLoadingCfg = NO;

#define IC_LOG(fmt, ...) do { if (gDebugLog) NSLog(@"[iClean] " fmt, ##__VA_ARGS__); } while (0)

// ==================== JB PATH TABLE ====================

static const char *kJBPaths[] = {
    "/Applications/Cydia.app",
    "/Applications/Sileo.app",
    "/Applications/Zebra.app",
    "/Applications/Installer.app",
    "/Applications/Filza.app",
    "/Applications/NewTerm.app",
    "/Applications/TrollStore.app",
    "/Library/MobileSubstrate",
    "/Library/Frameworks/CydiaSubstrate.framework",
    "/usr/libexec/cydia",
    "/usr/sbin/sshd",
    "/usr/bin/sshd",
    "/etc/apt",
    "/private/var/lib/apt",
    "/private/var/lib/cydia",
    "/private/var/stash",
    "/private/etc/apt",
    "/var/jb",
    "/var/checkra1n",
    "/tmp/cydia.log",
    NULL
};

static BOOL jb_path(const char *p) {
    if (!p || gLoadingCfg || is_own_prefs_c(p)) return NO;

    for (int i = 0; kJBPaths[i]; i++) {
        size_t len = strlen(kJBPaths[i]);
        if (strncmp(p, kJBPaths[i], len) == 0 && (p[len] == '\0' || p[len] == '/')) {
            return YES;
        }
    }

    if (strncmp(p, "/private/preboot/", 17) == 0) {
        if (strstr(p, "jb-") || strstr(p, "procursus") || strstr(p, "dopamine") || strstr(p, "palera1n")) {
            return YES;
        }
    }
    return NO;
}

// ==================== CONFIG LOAD ====================

static NSString *resolve_prefs_path(void) {
    if (access(PREFS_ROOTLESS.UTF8String, F_OK) == 0 ||
        access("/var/jb/var/mobile/Library/Preferences", F_OK) == 0) {
        return PREFS_ROOTLESS;
    }
    return PREFS_ROOTFUL;
}

static void load_config(void) {
    @autoreleasepool {
        gLoadingCfg = YES;
        NSDictionary *raw = [NSDictionary dictionaryWithContentsOfFile:resolve_prefs_path()];
        gLoadingCfg = NO;

        gEnabled  = [raw[@"enabled"] boolValue];
        gHideJB   = [raw[@"hideJailbreak"] boolValue];
        gDebugLog = [raw[@"debugLog"] boolValue];
        gProfile  = nil;

        if (!gEnabled || !raw) return;

        NSString *bid = NSBundle.mainBundle.bundleIdentifier;
        if (!bid.length) return;
        NSDictionary *apps     = raw[@"apps"];
        NSString     *pid      = apps[bid];
        NSDictionary *profiles = raw[@"profiles"];
        if (pid.length && profiles[pid]) {
            gProfile = [profiles[pid] copy];
        }
        IC_LOG(@"config loaded bid=%@ enabled=%d hideJB=%d profile=%@",
               bid, gEnabled, gHideJB, gProfile[@"name"] ?: @"(none)");
    }
}

static void reload_callback(CFNotificationCenterRef c, void *o,
                            CFStringRef n, const void *obj,
                            CFDictionaryRef i) {
    load_config();
}

// ==================== C HOOKS ====================

static int write_sysctl_string(const char *s, void *oldp, size_t *oldlen) {
    size_t need = strlen(s) + 1;
    if (!oldlen) return 0;
    if (!oldp) {
        *oldlen = need;
        return 0;
    }
    if (*oldlen < need) {
        strlcpy((char *)oldp, s, *oldlen);
        *oldlen = need;
        errno = ENOMEM;
        return -1;
    }
    memcpy(oldp, s, need);
    *oldlen = need;
    return 0;
}

static int (*orig_sctl)(const char *, void *, size_t *, void *, size_t);
static int hook_sctl(const char *name, void *oldp, size_t *oldlen,
                     void *newp, size_t newlen) {
    if (gEnabled && gProfile && name) {
        if (strcmp(name, "hw.machine") == 0) {
            NSString *m = gProfile[@"model"];
            if (m.length) {
                if (oldp) IC_LOG(@"sysctlbyname(hw.machine) -> %@", m);
                return write_sysctl_string(m.UTF8String, oldp, oldlen);
            }
        }
        if (strcmp(name, "hw.model") == 0) {
            NSString *b = gProfile[@"boardId"];
            if (b.length) {
                if (oldp) IC_LOG(@"sysctlbyname(hw.model) -> %@", b);
                return write_sysctl_string(b.UTF8String, oldp, oldlen);
            }
        }
    }
    return orig_sctl(name, oldp, oldlen, newp, newlen);
}

static int (*orig_uname)(struct utsname *);
static int hook_uname(struct utsname *buf) {
    int r = orig_uname(buf);
    if (r == 0 && buf && gEnabled && gProfile) {
        NSString *m = gProfile[@"model"];
        if (m.length) {
            IC_LOG(@"uname.machine -> %@", m);
            strlcpy(buf->machine, m.UTF8String, sizeof(buf->machine));
        }
    }
    return r;
}

// ==================== OBJC HOOKS ====================

%group JBHider

%hook NSFileManager
- (BOOL)fileExistsAtPath:(NSString *)p {
    if (gEnabled && gHideJB && jb_path(p.UTF8String)) return NO;
    return %orig;
}
- (BOOL)fileExistsAtPath:(NSString *)p isDirectory:(BOOL *)d {
    if (gEnabled && gHideJB && jb_path(p.UTF8String)) return NO;
    return %orig;
}
- (NSArray<NSString *> *)contentsOfDirectoryAtPath:(NSString *)p error:(NSError **)e {
    NSArray *items = %orig;
    if (!gEnabled || !gHideJB || !items) return items;
    return [items filteredArrayUsingPredicate:
        [NSPredicate predicateWithBlock:^BOOL(NSString *name, NSDictionary *b) {
            NSString *full = [p stringByAppendingPathComponent:name];
            return !jb_path(full.UTF8String);
        }]];
}
%end

%hook UIApplication
- (BOOL)canOpenURL:(NSURL *)url {
    if (gEnabled && gHideJB) {
        NSString *s = url.scheme.lowercaseString;
        if ([s isEqualToString:@"cydia"]    || [s isEqualToString:@"sileo"]      ||
            [s isEqualToString:@"zbra"]     || [s isEqualToString:@"installer"]  ||
            [s isEqualToString:@"filza"]    || [s isEqualToString:@"trollstore"] ||
            [s isEqualToString:@"dopamine"] || [s isEqualToString:@"undecimus"])
            return NO;
    }
    return %orig;
}
%end

%end // JBHider

// ---- Device identifier spoof ----
%group DeviceSpoof

%hook UIDevice
- (NSUUID *)identifierForVendor {
    if (!gEnabled || !gProfile) return %orig;
    NSString *v = gProfile[@"idfv"];
    if (v.length) IC_LOG(@"UIDevice.identifierForVendor -> %@", v);
    return (v.length) ? [[NSUUID alloc] initWithUUIDString:v] : %orig;
}
- (NSString *)name {
    if (!gEnabled || !gProfile) return %orig;
    NSString *v = gProfile[@"deviceName"];
    return v.length ? v : %orig;
}
- (NSString *)systemVersion {
    if (!gEnabled || !gProfile) return %orig;
    NSString *v = gProfile[@"systemVersion"];
    NSString *realVer = %orig;
    if (!v.length || [v isEqualToString:realVer]) return realVer;
    IC_LOG(@"UIDevice.systemVersion -> %@", v);
    return v;
}
- (NSString *)model {
    if (!gEnabled || !gProfile) return %orig;
    NSString *v = gProfile[@"modelDisplay"];
    return v.length ? v : %orig;
}
- (NSString *)localizedModel {
    if (!gEnabled || !gProfile) return %orig;
    NSString *v = gProfile[@"modelDisplay"];
    return v.length ? v : %orig;
}
%end

%hook NSProcessInfo
- (NSOperatingSystemVersion)operatingSystemVersion {
    NSOperatingSystemVersion ver = %orig;
    if (!gEnabled || !gProfile) return ver;
    NSString *v = gProfile[@"systemVersion"];
    if (!v.length) return ver;
    NSArray<NSString *> *parts = [v componentsSeparatedByString:@"."];
    NSInteger maj = parts.count >= 1 ? parts[0].integerValue : ver.majorVersion;
    NSInteger min = parts.count >= 2 ? parts[1].integerValue : 0;
    NSInteger pat = parts.count >= 3 ? parts[2].integerValue : 0;
    if (maj == ver.majorVersion && min == ver.minorVersion && pat == ver.patchVersion) {
        return ver;
    }
    ver.majorVersion = maj;
    ver.minorVersion = min;
    ver.patchVersion = pat;
    return ver;
}
- (NSString *)operatingSystemVersionString {
    NSString *orig = %orig;
    if (!gEnabled || !gProfile) return orig;
    NSString *v = gProfile[@"systemVersion"];
    if (!v.length || [orig containsString:v]) return orig;
    return [NSString stringWithFormat:@"Version %@ (Build 21E236)", v];
}
%end

%hook ASIdentifierManager
- (NSUUID *)advertisingIdentifier {
    if (!gEnabled || !gProfile) return %orig;
    NSString *v = gProfile[@"idfa"];
    if (v.length) IC_LOG(@"ASIdentifierManager.advertisingIdentifier -> %@", v);
    return (v.length) ? [[NSUUID alloc] initWithUUIDString:v] : %orig;
}
- (BOOL)isAdvertisingTrackingEnabled {
    if (gEnabled && gProfile && [gProfile[@"idfa"] length]) return YES;
    return %orig;
}
%end

%hook ATTrackingManager
+ (NSUInteger)trackingAuthorizationStatus {
    if (gEnabled && gProfile && [gProfile[@"idfa"] length]) return 3;
    return %orig;
}
%end

%end // DeviceSpoof

// ---- Carrier spoof ----
%group CarrierSpoof

%hook CTCarrier
- (NSString *)carrierName {
    if (!gEnabled || !gProfile) return %orig;
    NSString *v = gProfile[@"carrierName"];
    return v.length ? v : %orig;
}
- (NSString *)mobileCountryCode {
    if (!gEnabled || !gProfile) return %orig;
    NSString *v = gProfile[@"mcc"];
    return v.length ? v : %orig;
}
- (NSString *)mobileNetworkCode {
    if (!gEnabled || !gProfile) return %orig;
    NSString *v = gProfile[@"mnc"];
    return v.length ? v : %orig;
}
- (BOOL)allowsVOIP {
    if (gEnabled && gProfile && [gProfile[@"carrierName"] length]) return YES;
    return %orig;
}
%end

%end // CarrierSpoof

// ==================== CONSTRUCTOR ====================

%ctor {
    NSString *bid = NSBundle.mainBundle.bundleIdentifier;
    if (!bid.length ||
        [bid isEqualToString:@"com.noob.iclean"] ||
        [bid isEqualToString:@"com.apple.springboard"]) {
        return;
    }

    @autoreleasepool { load_config(); }

    CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(),
        NULL, reload_callback,
        CFSTR("com.noob.iclean.reload"),
        NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately);

    if (!gEnabled || (!gProfile && !gHideJB)) {
        return;
    }

    if (gProfile) {
        MSHookFunction((void *)sysctlbyname, (void *)hook_sctl,  (void **)&orig_sctl);
        MSHookFunction((void *)uname,        (void *)hook_uname, (void **)&orig_uname);
        %init(DeviceSpoof);
        %init(CarrierSpoof);
    }

    if (gHideJB) {
        %init(JBHider);
    }
}
