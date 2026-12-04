// lang: Logos/ObjC++, file: Tweak.xm, target: iOS 14-15 arm64 Rootless/Rootful, Theos/ElleKit/Substrate
// build: make package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=rootless
// links: Substrate/ElleKit, Foundation, UIKit, AdSupport, CoreTelephony, CoreLocation, AppTrackingTransparency

#import <substrate.h>
#import <UIKit/UIKit.h>
#import <AdSupport/ASIdentifierManager.h>
#import <CoreTelephony/CTCarrier.h>
#import <CoreLocation/CoreLocation.h>
#include "fishhook.h"
#include <os/log.h>
#include <pthread.h>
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

static pthread_mutex_t gLock        = PTHREAD_MUTEX_INITIALIZER;
static NSDictionary   *gProfile     = nil;
static BOOL            gHideJB      = NO;
static BOOL            gEnabled     = NO;
static BOOL            gSafeMode    = YES;
static BOOL            gUseFishhook = NO;
static BOOL            gDebugLog    = NO;
static BOOL            gLoadingCfg  = NO;

#define IC_LOG(fmt, ...) do { \
    if (gDebugLog) { \
        NSString *_msg = [NSString stringWithFormat:fmt, ##__VA_ARGS__]; \
        os_log_with_type(OS_LOG_DEFAULT, OS_LOG_TYPE_ERROR, "[iClean] %{public}@", _msg); \
    } \
} while (0)

static NSDictionary *snapshot_profile(void) {
    pthread_mutex_lock(&gLock);
    NSDictionary *p = gProfile;
    pthread_mutex_unlock(&gLock);
    return p;
}

static NSUUID *safe_uuid(NSString *str) {
    if (!str.length) return nil;
    NSString *trimmed = [str stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return [[NSUUID alloc] initWithUUIDString:trimmed];
}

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
        NSString *path = resolve_prefs_path();
        gLoadingCfg = YES;
        NSDictionary *raw = [NSDictionary dictionaryWithContentsOfFile:path];
        gLoadingCfg = NO;

        BOOL enabled     = [raw[@"enabled"] boolValue];
        BOOL hideJB      = [raw[@"hideJailbreak"] boolValue];
        BOOL safeMode    = (raw[@"safeMode"] != nil) ? [raw[@"safeMode"] boolValue] : YES;
        BOOL useFishhook = [raw[@"useFishhook"] boolValue];
        BOOL debugLog    = [raw[@"debugLog"] boolValue];

        NSDictionary *nextProfile = nil;
        NSString *bid = NSBundle.mainBundle.bundleIdentifier;
        if (enabled && raw && bid.length) {
            NSDictionary *apps     = raw[@"apps"];
            NSString     *pid      = apps[bid];
            NSDictionary *profiles = raw[@"profiles"];
            if (pid.length && [profiles[pid] isKindOfClass:[NSDictionary class]]) {
                nextProfile = [profiles[pid] copy];
            }
        }

        pthread_mutex_lock(&gLock);
        gEnabled     = enabled;
        gHideJB      = hideJB;
        gSafeMode    = safeMode;
        gUseFishhook = useFishhook;
        gDebugLog    = debugLog;
        gProfile     = nextProfile;
        pthread_mutex_unlock(&gLock);

        IC_LOG(@"bid=%@ raw=%d enabled=%d safeMode=%d fishhook=%d hideJB=%d profile=%@",
               bid ?: @"(nil)", raw != nil, enabled, safeMode, useFishhook, hideJB,
               nextProfile[@"name"] ?: @"(none)");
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

static int (*orig_sctl)(const char *, void *, size_t *, void *, size_t) = sysctlbyname;
static int hook_sctl(const char *name, void *oldp, size_t *oldlen,
                     void *newp, size_t newlen) {
    NSDictionary *prof = snapshot_profile();
    if (gEnabled && (!gSafeMode || gUseFishhook) && prof && name) {
        if (strcmp(name, "hw.machine") == 0) {
            NSString *m = prof[@"model"];
            if (m.length) {
                if (oldp) IC_LOG(@"sysctlbyname(hw.machine) -> %@", m);
                return write_sysctl_string(m.UTF8String, oldp, oldlen);
            }
        }
        if (strcmp(name, "hw.model") == 0) {
            NSString *b = prof[@"boardId"];
            if (b.length) {
                if (oldp) IC_LOG(@"sysctlbyname(hw.model) -> %@", b);
                return write_sysctl_string(b.UTF8String, oldp, oldlen);
            }
        }
    }
    return orig_sctl(name, oldp, oldlen, newp, newlen);
}

static int (*orig_uname)(struct utsname *) = uname;
static int hook_uname(struct utsname *buf) {
    int r = orig_uname(buf);
    NSDictionary *prof = snapshot_profile();
    if (r == 0 && buf && gEnabled && (!gSafeMode || gUseFishhook) && prof) {
        NSString *m = prof[@"model"];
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
    NSDictionary *prof = snapshot_profile();
    if (!gEnabled || !prof) return %orig;
    NSUUID *u = safe_uuid(prof[@"idfv"]);
    if (u) {
        IC_LOG(@"UIDevice.identifierForVendor -> %@", u.UUIDString);
        return u;
    }
    return %orig;
}
- (NSString *)name {
    NSDictionary *prof = snapshot_profile();
    if (!gEnabled || !prof) return %orig;
    NSString *v = prof[@"deviceName"];
    return v.length ? v : %orig;
}
- (NSString *)systemVersion {
    NSDictionary *prof = snapshot_profile();
    if (!gEnabled || !prof) return %orig;
    NSString *v = prof[@"systemVersion"];
    NSString *realVer = %orig;
    if (!v.length || [v isEqualToString:realVer]) return realVer;
    IC_LOG(@"UIDevice.systemVersion -> %@", v);
    return v;
}
- (NSString *)model {
    NSDictionary *prof = snapshot_profile();
    if (!gEnabled || !prof) return %orig;
    NSString *v = prof[@"modelDisplay"];
    return v.length ? v : %orig;
}
- (NSString *)localizedModel {
    NSDictionary *prof = snapshot_profile();
    if (!gEnabled || !prof) return %orig;
    NSString *v = prof[@"modelDisplay"];
    return v.length ? v : %orig;
}
%end

%hook NSProcessInfo
- (NSOperatingSystemVersion)operatingSystemVersion {
    NSOperatingSystemVersion ver = %orig;
    NSDictionary *prof = snapshot_profile();
    if (!gEnabled || !prof) return ver;
    NSString *v = prof[@"systemVersion"];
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
    NSDictionary *prof = snapshot_profile();
    if (!gEnabled || !prof) return orig;
    NSString *v = prof[@"systemVersion"];
    if (!v.length || [orig containsString:v]) return orig;
    return [NSString stringWithFormat:@"Version %@ (Build 21E236)", v];
}
%end

%hook ASIdentifierManager
- (NSUUID *)advertisingIdentifier {
    NSDictionary *prof = snapshot_profile();
    if (!gEnabled || !prof) return %orig;
    NSUUID *u = safe_uuid(prof[@"idfa"]);
    if (u) {
        IC_LOG(@"ASIdentifierManager.advertisingIdentifier -> %@", u.UUIDString);
        return u;
    }
    return %orig;
}
- (BOOL)isAdvertisingTrackingEnabled {
    NSDictionary *prof = snapshot_profile();
    if (gEnabled && !gSafeMode && prof && [prof[@"idfa"] length]) return YES;
    return %orig;
}
%end

%hook ATTrackingManager
+ (NSUInteger)trackingAuthorizationStatus {
    NSDictionary *prof = snapshot_profile();
    if (gEnabled && !gSafeMode && prof && [prof[@"idfa"] length]) return 3;
    return %orig;
}
%end

%end // DeviceSpoof

// ---- Carrier spoof ----
%group CarrierSpoof

%hook CTCarrier
- (NSString *)carrierName {
    NSDictionary *prof = snapshot_profile();
    if (!gEnabled || !prof) return %orig;
    NSString *v = prof[@"carrierName"];
    return v.length ? v : %orig;
}
- (NSString *)mobileCountryCode {
    NSDictionary *prof = snapshot_profile();
    if (!gEnabled || !prof) return %orig;
    NSString *v = prof[@"mcc"];
    return v.length ? v : %orig;
}
- (NSString *)mobileNetworkCode {
    NSDictionary *prof = snapshot_profile();
    if (!gEnabled || !prof) return %orig;
    NSString *v = prof[@"mnc"];
    return v.length ? v : %orig;
}
- (BOOL)allowsVOIP {
    NSDictionary *prof = snapshot_profile();
    if (gEnabled && prof && [prof[@"carrierName"] length]) return YES;
    return %orig;
}
%end

%end // CarrierSpoof

// ---- Locale, TimeZone, GPS spoof ----
%group EnvSpoof

%hook NSTimeZone
+ (NSTimeZone *)localTimeZone {
    NSDictionary *prof = snapshot_profile();
    if (gEnabled && prof) {
        NSString *tz = prof[@"timezone"];
        if (tz.length) {
            NSTimeZone *custom = [NSTimeZone timeZoneWithName:tz];
            if (custom) return custom;
        }
    }
    return %orig;
}
+ (NSTimeZone *)defaultTimeZone {
    NSDictionary *prof = snapshot_profile();
    if (gEnabled && prof) {
        NSString *tz = prof[@"timezone"];
        if (tz.length) {
            NSTimeZone *custom = [NSTimeZone timeZoneWithName:tz];
            if (custom) return custom;
        }
    }
    return %orig;
}
%end

%hook NSLocale
+ (NSLocale *)currentLocale {
    NSDictionary *prof = snapshot_profile();
    if (gEnabled && prof) {
        NSString *loc = prof[@"locale"];
        if (loc.length) return [NSLocale localeWithLocaleIdentifier:loc];
    }
    return %orig;
}
+ (NSLocale *)autoupdatingCurrentLocale {
    NSDictionary *prof = snapshot_profile();
    if (gEnabled && prof) {
        NSString *loc = prof[@"locale"];
        if (loc.length) return [NSLocale localeWithLocaleIdentifier:loc];
    }
    return %orig;
}
%end

%hook CLLocation
- (CLLocationCoordinate2D)coordinate {
    CLLocationCoordinate2D orig = %orig;
    NSDictionary *prof = snapshot_profile();
    if (gEnabled && prof) {
        NSString *latStr = prof[@"lat"];
        NSString *lonStr = prof[@"lon"];
        if (latStr.length && lonStr.length) {
            orig.latitude  = latStr.doubleValue;
            orig.longitude = lonStr.doubleValue;
        }
    }
    return orig;
}
%end

%hook CLLocationManager
- (CLLocation *)location {
    NSDictionary *prof = snapshot_profile();
    if (gEnabled && prof) {
        NSString *latStr = prof[@"lat"];
        NSString *lonStr = prof[@"lon"];
        if (latStr.length && lonStr.length) {
            return [[CLLocation alloc] initWithLatitude:latStr.doubleValue
                                              longitude:lonStr.doubleValue];
        }
    }
    return %orig;
}
%end

%end // EnvSpoof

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

    if (!gEnabled || (!snapshot_profile() && !gHideJB)) {
        return;
    }

    if (snapshot_profile()) {
        if (gUseFishhook) {
            struct rebinding rebinds[] = {
                {"sysctlbyname", (void *)hook_sctl,  (void **)&orig_sctl},
                {"uname",        (void *)hook_uname, (void **)&orig_uname},
            };
            rebind_symbols(rebinds, 2);
            IC_LOG(@"fishhook installed for %@", bid);
        } else if (!gSafeMode) {
            MSHookFunction((void *)sysctlbyname, (void *)hook_sctl,  (void **)&orig_sctl);
            MSHookFunction((void *)uname,        (void *)hook_uname, (void **)&orig_uname);
        }
        %init(DeviceSpoof);
        %init(CarrierSpoof);
        %init(EnvSpoof);
    }

    if (gHideJB) {
        %init(JBHider);
    }
}
