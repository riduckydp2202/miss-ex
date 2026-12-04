// lang: Logos/ObjC++, file: Tweak.xm, target: iOS 14-15 arm64 Rootless/Rootful, Theos/ElleKit/Substrate
// build: make package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=rootless
// links: Substrate/ElleKit, Foundation, UIKit, AdSupport, CoreTelephony, AppTrackingTransparency, libdl

#import <substrate.h>
#import <UIKit/UIKit.h>
#import <AdSupport/ASIdentifierManager.h>
#import <CoreTelephony/CTTelephonyNetworkInfo.h>
#import <CoreTelephony/CTCarrier.h>
#include <sys/sysctl.h>
#include <sys/stat.h>
#include <sys/utsname.h>
#include <mach-o/dyld.h>
#include <dlfcn.h>
#include <string.h>
#include <errno.h>
#include <stdio.h>
#include <unistd.h>

// ==================== PATHS ====================

#define PREFS_ROOTFUL  @"/var/mobile/Library/Preferences/com.noob.iclean.plist"
#define PREFS_ROOTLESS @"/var/jb/var/mobile/Library/Preferences/com.noob.iclean.plist"

// Guard against garbage pointers (e.g. 0x601 passed by Shopee to stat()).
// iOS user-space addresses are always >= one page (0x4000 on arm64).
// Anything below that is a file descriptor, errno code, or other integer
// cast to pointer — never a string — and strncmp/strstr on it = SIGSEGV.
static BOOL is_valid_ptr(const void *p) {
    return p != NULL && (uintptr_t)p >= 0x4000;
}

static BOOL is_own_prefs_c(const char *p) {
    // is_valid_ptr check here because this is called before the main jb_path
    // NULL / range check and p could already be garbage at this point.
    return is_valid_ptr(p) && strstr(p, "com.noob.iclean.plist") != NULL;
}

// ==================== STATE ====================

static NSDictionary *gProfile      = nil;
static BOOL          gHideJB       = NO;
static BOOL          gEnabled      = NO;
static BOOL          gDebugLog     = NO;
static BOOL          gLoadingCfg   = NO;

#define IC_LOG(fmt, ...) do { if (gDebugLog) NSLog(@"[iClean] " fmt, ##__VA_ARGS__); } while (0)

// ==================== JB PATH & DYLIB TABLES ====================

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
    "/usr/bin/ssh",
    "/bin/bash",
    "/bin/sh",
    "/etc/apt",
    "/private/var/lib/apt",
    "/private/var/lib/cydia",
    "/private/var/stash",
    "/private/etc/apt",
    "/var/jb",
    "/var/LIB",
    "/var/ulb",
    "/var/bin",
    "/var/sbin",
    "/var/cache",
    "/var/checkra1n",
    "/var/mobile/Library/Caches/com.saurik.Cydia",
    "/tmp/cydia.log",
    NULL
};

static const char *kJBDylibs[] = {
    "MobileSubstrate",
    "TweakInject",
    "SubstrateInserter",
    "SubstrateBootstrap",
    "SubstrateLoader",
    "Substitute",
    "libsubstitute",
    "CydiaSubstrate",
    "ElleKit",
    "ellekit",
    "libellekit",
    "libhooker",
    "TweakLoader",
    "libcycript",
    "cynject",
    "RocketBootstrap",
    "AppSyncUnified",
    "libjailbreak",
    "Dopamine",
    "roothide",
    "iCleanTweak",   // hide self
    NULL
};

static BOOL jb_path(const char *p) {
    // is_valid_ptr first — before ANY string op — because callers like
    // hook_stat receive whatever the app passed to stat(), including
    // integers cast to pointer (e.g. 0x601 seen in Shopee crash log).
    if (!is_valid_ptr(p) || gLoadingCfg || is_own_prefs_c(p)) return NO;

    for (int i = 0; kJBPaths[i]; i++) {
        size_t len = strlen(kJBPaths[i]);
        if (strncmp(p, kJBPaths[i], len) == 0 && (p[len] == '\0' || p[len] == '/')) {
            return YES;
        }
    }

    // Dopamine / palera1n randomized preboot jailbreak paths
    if (strncmp(p, "/private/preboot/", 17) == 0 || strncmp(p, "/var/jb/", 8) == 0) {
        if (strstr(p, "jb-") || strstr(p, "procursus") || strstr(p, "dopamine") || strstr(p, "palera1n")) {
            return YES;
        }
    }
    return NO;
}

static BOOL jb_dylib(const char *name) {
    if (!is_valid_ptr(name)) return NO;
    for (int i = 0; kJBDylibs[i]; i++) {
        if (strstr(name, kJBDylibs[i])) return YES;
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
        IC_LOG(@"config loaded bid=%@ enabled=%d hideJB=%d profile=%@", bid, gEnabled, gHideJB, gProfile[@"name"] ?: @"(none)");
    }
}

static void reload_callback(CFNotificationCenterRef c, void *o,
                            CFStringRef n, const void *obj,
                            CFDictionaryRef i) {
    load_config();
}

// ==================== C HOOKS ====================

// --- stat / lstat / access / fopen ---
static int (*orig_stat)(const char *, struct stat *);
static int hook_stat(const char *p, struct stat *b) {
    if (gEnabled && gHideJB && jb_path(p)) { errno = ENOENT; return -1; }
    return orig_stat(p, b);
}

static int (*orig_lstat)(const char *, struct stat *);
static int hook_lstat(const char *p, struct stat *b) {
    if (gEnabled && gHideJB && jb_path(p)) { errno = ENOENT; return -1; }
    return orig_lstat(p, b);
}

static int (*orig_access)(const char *, int);
static int hook_access(const char *p, int m) {
    if (gEnabled && gHideJB && jb_path(p)) { errno = ENOENT; return -1; }
    return orig_access(p, m);
}

static FILE *(*orig_fopen)(const char *, const char *);
static FILE *hook_fopen(const char *p, const char *m) {
    if (gEnabled && gHideJB && jb_path(p)) { errno = ENOENT; return NULL; }
    return orig_fopen(p, m);
}

// --- sysctlbyname & uname: model / board spoof ---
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

// --- dyld image list: keep count, name, header, and slide synchronized ---
static uint32_t                  (*orig_img_count)(void);
static const char               *(*orig_img_name)(uint32_t);
static const struct mach_header *(*orig_img_header)(uint32_t);
static intptr_t                  (*orig_img_slide)(uint32_t);

static BOOL dyld_filter_active(void) {
    return gEnabled && gHideJB && orig_img_count && orig_img_name;
}

static uint32_t visible_count(void) {
    uint32_t n = 0, total = orig_img_count();
    for (uint32_t i = 0; i < total; i++) {
        if (!jb_dylib(orig_img_name(i))) n++;
    }
    return n;
}

static uint32_t real_index(uint32_t vis) {
    uint32_t v = 0, total = orig_img_count();
    for (uint32_t i = 0; i < total; i++) {
        if (!jb_dylib(orig_img_name(i))) {
            if (v == vis) return i;
            v++;
        }
    }
    return vis;
}

static uint32_t hook_img_count(void) {
    return dyld_filter_active() ? visible_count() : orig_img_count();
}
static const char *hook_img_name(uint32_t idx) {
    return orig_img_name(dyld_filter_active() ? real_index(idx) : idx);
}
static const struct mach_header *hook_img_header(uint32_t idx) {
    return orig_img_header(dyld_filter_active() ? real_index(idx) : idx);
}
static intptr_t hook_img_slide(uint32_t idx) {
    return orig_img_slide(dyld_filter_active() ? real_index(idx) : idx);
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
        if ([s isEqualToString:@"cydia"]     || [s isEqualToString:@"sileo"]     ||
            [s isEqualToString:@"zbra"]      || [s isEqualToString:@"installer"] ||
            [s isEqualToString:@"filza"]     || [s isEqualToString:@"trollstore"]||
            [s isEqualToString:@"dopamine"]  || [s isEqualToString:@"undecimus"])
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
    if (v.length) IC_LOG(@"UIDevice.systemVersion -> %@", v);
    return v.length ? v : %orig;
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
    if (parts.count >= 1) ver.majorVersion = parts[0].integerValue;
    ver.minorVersion = (parts.count >= 2) ? parts[1].integerValue : 0;
    ver.patchVersion = (parts.count >= 3) ? parts[2].integerValue : 0;
    return ver;
}
- (NSString *)operatingSystemVersionString {
    if (!gEnabled || !gProfile) return %orig;
    NSString *v = gProfile[@"systemVersion"];
    return v.length ? [NSString stringWithFormat:@"Version %@ (Build 19H422)", v] : %orig;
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
    return (gEnabled && gProfile) ? YES : %orig;
}
%end

%hook ATTrackingManager
+ (NSUInteger)trackingAuthorizationStatus {
    return (gEnabled && gProfile) ? 3 : %orig;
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
    return (gEnabled && gProfile) ? YES : %orig;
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

    if (!gEnabled) {
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            NULL, reload_callback,
            CFSTR("com.noob.iclean.reload"),
            NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
        return;
    }

    // Only hook safe libc / dyld functions (avoid raw libsystem_kernel syscall stubs on ElleKit)
    MSHookFunction((void *)stat,         (void *)hook_stat,    (void **)&orig_stat);
    MSHookFunction((void *)lstat,        (void *)hook_lstat,   (void **)&orig_lstat);
    MSHookFunction((void *)access,       (void *)hook_access,  (void **)&orig_access);
    MSHookFunction((void *)fopen,        (void *)hook_fopen,   (void **)&orig_fopen);
    MSHookFunction((void *)sysctlbyname, (void *)hook_sctl,    (void **)&orig_sctl);
    MSHookFunction((void *)uname,        (void *)hook_uname,   (void **)&orig_uname);

    if (gHideJB) {
        void *fn_count  = dlsym(RTLD_DEFAULT, "_dyld_image_count");
        void *fn_name   = dlsym(RTLD_DEFAULT, "_dyld_get_image_name");
        void *fn_header = dlsym(RTLD_DEFAULT, "_dyld_get_image_header");
        void *fn_slide  = dlsym(RTLD_DEFAULT, "_dyld_get_image_vmaddr_slide");
        if (fn_count)  MSHookFunction(fn_count,  (void *)hook_img_count,  (void **)&orig_img_count);
        if (fn_name)   MSHookFunction(fn_name,   (void *)hook_img_name,   (void **)&orig_img_name);
        if (fn_header) MSHookFunction(fn_header, (void *)hook_img_header, (void **)&orig_img_header);
        if (fn_slide)  MSHookFunction(fn_slide,  (void *)hook_img_slide,  (void **)&orig_img_slide);
        %init(JBHider);
    }

    %init(DeviceSpoof);
    %init(CarrierSpoof);

    CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(),
        NULL, reload_callback,
        CFSTR("com.noob.iclean.reload"),
        NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately);
}
