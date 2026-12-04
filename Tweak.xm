// lang: Logos/ObjC++, file: Tweak.xm, target: iOS 14-15 arm64, Theos/Substrate
// build: make package FINALPACKAGE=1
// links: MobileSubstrate, Foundation, UIKit, AdSupport, CoreTelephony, libdl

#import <substrate.h>
#import <UIKit/UIKit.h>
#import <AdSupport/ASIdentifierManager.h>
#import <CoreTelephony/CTTelephonyNetworkInfo.h>
#import <CoreTelephony/CTCarrier.h>
#include <sys/sysctl.h>
#include <sys/stat.h>
#include <dlfcn.h>
#include <string.h>
#include <errno.h>
#include <stdio.h>

// ==================== PATHS ====================

#define PREFS_ROOTFUL  @"/var/mobile/Library/Preferences/com.noob.iclean.plist"
#define PREFS_ROOTLESS @"/var/jb/var/mobile/Library/Preferences/com.noob.iclean.plist"

static NSString *prefs_path(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    return [fm fileExistsAtPath:PREFS_ROOTLESS] ? PREFS_ROOTLESS : PREFS_ROOTFUL;
}

// ==================== STATE ====================

static NSDictionary *gProfile      = nil;
static BOOL          gHideJB       = NO;
static BOOL          gEnabled      = NO;

// ==================== JB PATH TABLE ====================

static const char *kJBPaths[] = {
    "/Applications/Cydia.app",
    "/Applications/Sileo.app",
    "/Applications/Zebra.app",
    "/Applications/Installer.app",
    "/Library/MobileSubstrate",
    "/Library/MobileSubstrate/MobileSubstrate.dylib",
    "/Library/MobileSubstrate/DynamicLibraries",
    "/usr/libexec/cydia",
    "/usr/sbin/sshd",
    "/usr/bin/ssh",
    "/bin/bash",
    "/bin/sh",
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

static const char *kJBDylibs[] = {
    "MobileSubstrate",
    "TweakInject",
    "SubstrateInserter",
    "SubstrateBootstrap",
    "Substitute",
    "libsubstitute",
    "CydiaSubstrate",
    "libcycript",
    "cynject",
    "RocketBootstrap",
    "AppSyncUnified",
    "libjailbreak",
    "iCleanTweak",   // hide self
    NULL
};

static BOOL jb_path(const char *p) {
    if (!p) return NO;
    for (int i = 0; kJBPaths[i]; i++)
        if (strncmp(p, kJBPaths[i], strlen(kJBPaths[i])) == 0) return YES;
    return NO;
}

static BOOL jb_dylib(const char *name) {
    if (!name) return NO;
    for (int i = 0; kJBDylibs[i]; i++)
        if (strstr(name, kJBDylibs[i])) return YES;
    return NO;
}

// ==================== CONFIG LOAD ====================

static void load_config(void) {
    @autoreleasepool {
        NSDictionary *raw = [NSDictionary dictionaryWithContentsOfFile:prefs_path()];
        gEnabled   = [raw[@"enabled"]       boolValue];
        gHideJB    = [raw[@"hideJailbreak"] boolValue];
        gProfile   = nil;

        if (!gEnabled || !raw) return;

        NSString *bid = NSBundle.mainBundle.bundleIdentifier;
        NSDictionary *apps     = raw[@"apps"];
        NSString     *pid      = apps[bid];
        NSDictionary *profiles = raw[@"profiles"];
        if (pid.length) gProfile = profiles[pid];
    }
}

static void reload_callback(CFNotificationCenterRef c, void *o,
                             CFStringRef n, const void *obj,
                             CFDictionaryRef i) {
    load_config();
}

// ==================== C HOOKS ====================

// --- stat family ---
static int (*orig_stat)(const char *, struct stat *);
static int hook_stat(const char *p, struct stat *b) {
    if (gHideJB && jb_path(p)) { errno = ENOENT; return -1; }
    return orig_stat(p, b);
}

static int (*orig_lstat)(const char *, struct stat *);
static int hook_lstat(const char *p, struct stat *b) {
    if (gHideJB && jb_path(p)) { errno = ENOENT; return -1; }
    return orig_lstat(p, b);
}

// --- access ---
static int (*orig_access)(const char *, int);
static int hook_access(const char *p, int m) {
    if (gHideJB && jb_path(p)) { errno = ENOENT; return -1; }
    return orig_access(p, m);
}

// --- fopen ---
static FILE *(*orig_fopen)(const char *, const char *);
static FILE *hook_fopen(const char *p, const char *m) {
    if (gHideJB && jb_path(p)) { errno = ENOENT; return NULL; }
    return orig_fopen(p, m);
}

// --- sysctlbyname: model spoof ---
static int (*orig_sctl)(const char *, void *, size_t *, void *, size_t);
static int hook_sctl(const char *name, void *oldp, size_t *oldlen,
                      void *newp, size_t newlen) {
    if (gProfile && oldp) {
        // hw.machine -> "iPhone14,5"
        if (strcmp(name, "hw.machine") == 0) {
            NSString *m = gProfile[@"model"];
            if (m.length) {
                const char *s = m.UTF8String;
                strlcpy((char *)oldp, s, *oldlen);
                *oldlen = strlen(s) + 1;
                return 0;
            }
        }
        // hw.model -> internal board id "D16AP"
        if (strcmp(name, "hw.model") == 0) {
            NSString *b = gProfile[@"boardId"];
            if (b.length) {
                const char *s = b.UTF8String;
                strlcpy((char *)oldp, s, *oldlen);
                *oldlen = strlen(s) + 1;
                return 0;
            }
        }
    }
    return orig_sctl(name, oldp, oldlen, newp, newlen);
}

// --- dyld image list: filter JB dylibs ---
static uint32_t    (*orig_img_count)(void);
static const char *(*orig_img_name)(uint32_t);

static uint32_t visible_count(void) {
    if (!gHideJB) return orig_img_count();
    uint32_t n = 0, total = orig_img_count();
    for (uint32_t i = 0; i < total; i++)
        if (!jb_dylib(orig_img_name(i))) n++;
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

static uint32_t    hook_img_count(void)        { return gHideJB ? visible_count() : orig_img_count(); }
static const char *hook_img_name(uint32_t idx) { return orig_img_name(gHideJB ? real_index(idx) : idx); }

// ==================== OBJC HOOKS ====================

%group JBHider

%hook NSFileManager
- (BOOL)fileExistsAtPath:(NSString *)p {
    if (gHideJB && jb_path(p.UTF8String)) return NO;
    return %orig;
}
- (BOOL)fileExistsAtPath:(NSString *)p isDirectory:(BOOL *)d {
    if (gHideJB && jb_path(p.UTF8String)) return NO;
    return %orig;
}
- (NSArray<NSString *> *)contentsOfDirectoryAtPath:(NSString *)p error:(NSError **)e {
    NSArray *items = %orig;
    if (!gHideJB) return items;
    return [items filteredArrayUsingPredicate:
        [NSPredicate predicateWithBlock:^BOOL(NSString *name, NSDictionary *b) {
            NSString *full = [p stringByAppendingPathComponent:name];
            return !jb_path(full.UTF8String);
        }]];
}
%end

%hook UIApplication
- (BOOL)canOpenURL:(NSURL *)url {
    if (gHideJB) {
        NSString *s = url.scheme.lowercaseString;
        if ([s isEqualToString:@"cydia"] || [s isEqualToString:@"sileo"] ||
            [s isEqualToString:@"zbra"]  || [s isEqualToString:@"installer"])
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
    NSString *v = gProfile[@"idfv"];
    return (v.length) ? [[NSUUID alloc] initWithUUIDString:v] : %orig;
}
- (NSString *)name          { NSString *v = gProfile[@"deviceName"];    return v.length ? v : %orig; }
- (NSString *)systemVersion { NSString *v = gProfile[@"systemVersion"]; return v.length ? v : %orig; }
- (NSString *)model         { NSString *v = gProfile[@"modelDisplay"];  return v.length ? v : %orig; }
- (NSString *)localizedModel{ NSString *v = gProfile[@"modelDisplay"];  return v.length ? v : %orig; }
%end

%hook ASIdentifierManager
- (NSUUID *)advertisingIdentifier {
    NSString *v = gProfile[@"idfa"];
    return (v.length) ? [[NSUUID alloc] initWithUUIDString:v] : %orig;
}
- (BOOL)isAdvertisingTrackingEnabled { return YES; }
%end

%hook ATTrackingManager
// ATTrackingManagerAuthorizationStatusAuthorized = 3
+ (NSUInteger)trackingAuthorizationStatus { return 3; }
%end

%end // DeviceSpoof

// ---- Carrier spoof ----
%group CarrierSpoof

%hook CTCarrier
- (NSString *)carrierName      { NSString *v=gProfile[@"carrierName"]; return v.length?v:%orig; }
- (NSString *)mobileCountryCode{ NSString *v=gProfile[@"mcc"];         return v.length?v:%orig; }
- (NSString *)mobileNetworkCode{ NSString *v=gProfile[@"mnc"];         return v.length?v:%orig; }
- (BOOL)allowsVOIP             { return YES; }
%end

%end // CarrierSpoof

// ==================== CONSTRUCTOR ====================

%ctor {
    // Skip our own app — no hooks needed there
    NSString *bid = NSBundle.mainBundle.bundleIdentifier;
    if ([bid isEqualToString:@"com.noob.iclean"]) return;

    @autoreleasepool { load_config(); }

    if (!gEnabled && !gHideJB) return;

    // C hooks — always install when either flag is live
    MSHookFunction((void *)stat,          (void *)hook_stat,   (void **)&orig_stat);
    MSHookFunction((void *)lstat,         (void *)hook_lstat,  (void **)&orig_lstat);
    MSHookFunction((void *)access,        (void *)hook_access, (void **)&orig_access);
    MSHookFunction((void *)fopen,         (void *)hook_fopen,  (void **)&orig_fopen);
    MSHookFunction((void *)sysctlbyname,  (void *)hook_sctl,   (void **)&orig_sctl);

    if (gHideJB) {
        void *fn_count = dlsym(RTLD_DEFAULT, "_dyld_image_count");
        void *fn_name  = dlsym(RTLD_DEFAULT, "_dyld_get_image_name");
        if (fn_count) MSHookFunction(fn_count,(void*)hook_img_count,(void**)&orig_img_count);
        if (fn_name)  MSHookFunction(fn_name, (void*)hook_img_name, (void**)&orig_img_name);
        %init(JBHider);
    }

    if (gProfile) {
        %init(DeviceSpoof);
        %init(CarrierSpoof);
    }

    // Live reload when app writes new config
    CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(),
        NULL, reload_callback,
        CFSTR("com.noob.iclean.reload"),
        NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately);
}
