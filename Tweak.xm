// lang: Logos/ObjC++, file: Tweak.xm, target: iOS 14-17 arm64 Rootless/Rootful
// build: make package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=rootless
// links: Substrate/ElleKit, Foundation, UIKit, AdSupport, CoreTelephony,
//        CoreLocation, AppTrackingTransparency, IOKit, Security

#import <substrate.h>
#import <UIKit/UIKit.h>
#import <AdSupport/ASIdentifierManager.h>
#import <CoreTelephony/CTCarrier.h>
#import <CoreLocation/CoreLocation.h>
#import <IOKit/IOKitLib.h>
#import <Security/Security.h>
#include "fishhook.h"
#include <os/log.h>
#include <pthread.h>
#include <sys/sysctl.h>
#include <sys/utsname.h>
#include <sys/time.h>
#include <string.h>
#include <errno.h>
#include <unistd.h>

// ==================== PATHS ====================

#define PREFS_ROOTFUL  @"/var/mobile/Library/Preferences/com.noob.iclean.plist"
#define PREFS_ROOTLESS @"/var/jb/var/mobile/Library/Preferences/com.noob.iclean.plist"

static BOOL is_own_prefs_c(const char *p) {
    return p && strstr(p, "com.noob.iclean.plist") != NULL;
}

// ==================== DEVICE SPEC TABLE ====================
// Every declared hw.machine maps to a consistent hardware profile.
// Shopee reads hw.memsize, physicalcpu, kern.boottime, IOPlatformSerialNumber.
// If these don't match the declared model the fingerprint score spikes.

typedef struct {
    const char *machine;      // hw.machine  (e.g. "iPhone14,6")
    uint64_t    ram_bytes;    // hw.memsize
    uint32_t    phys_cpu;     // hw.physicalcpu / hw.physicalcpu_max
    uint32_t    log_cpu;      // hw.logicalcpu / hw.logicalcpu_max / hw.ncpu
    uint64_t    cpu_freq;     // hw.cpufrequency_max (Hz)
} DeviceSpec;

static const DeviceSpec kDeviceSpecs[] = {
    // machine           ram              p  l   cpu_freq
    {"iPhone9,1",  2147483648ULL,  6, 6, 2340000000ULL}, // iPhone 7
    {"iPhone9,3",  2147483648ULL,  6, 6, 2340000000ULL},
    {"iPhone10,1", 2147483648ULL,  6, 6, 2100000000ULL}, // iPhone 8
    {"iPhone10,4", 2147483648ULL,  6, 6, 2100000000ULL},
    {"iPhone10,3", 3221225472ULL,  6, 6, 2390000000ULL}, // iPhone X
    {"iPhone10,6", 3221225472ULL,  6, 6, 2390000000ULL},
    {"iPhone11,2", 4294967296ULL,  6, 6, 2490000000ULL}, // iPhone XS
    {"iPhone11,8", 3221225472ULL,  6, 6, 2490000000ULL}, // iPhone XR
    {"iPhone12,1", 4294967296ULL,  6, 6, 2650000000ULL}, // iPhone 11
    {"iPhone12,3", 4294967296ULL,  6, 6, 2650000000ULL}, // iPhone 11 Pro
    {"iPhone12,8", 3221225472ULL,  6, 6, 2650000000ULL}, // iPhone SE 2
    {"iPhone13,2", 4294967296ULL,  6, 6, 3100000000ULL}, // iPhone 12
    {"iPhone13,3", 6442450944ULL,  6, 6, 3100000000ULL}, // iPhone 12 Pro
    {"iPhone14,2", 6442450944ULL,  6, 6, 3230000000ULL}, // iPhone 13 Pro
    {"iPhone14,5", 4294967296ULL,  6, 6, 3230000000ULL}, // iPhone 13
    {"iPhone14,6", 4294967296ULL,  6, 6, 3230000000ULL}, // iPhone SE 3
    {"iPhone14,7", 6442450944ULL,  6, 6, 3460000000ULL}, // iPhone 14
    {"iPhone15,2", 6442450944ULL,  6, 6, 3460000000ULL}, // iPhone 14 Pro
    {"iPhone15,3", 6442450944ULL,  6, 6, 3460000000ULL}, // iPhone 14 Pro Max
    {"iPhone15,4", 6442450944ULL,  6, 6, 3580000000ULL}, // iPhone 15
    {"iPhone15,5", 6442450944ULL,  6, 6, 3580000000ULL}, // iPhone 15 Plus
    {"iPhone16,1", 8589934592ULL,  6, 6, 3780000000ULL}, // iPhone 15 Pro
    {"iPhone16,2", 8589934592ULL,  6, 6, 3780000000ULL}, // iPhone 15 Pro Max
    {NULL, 0, 0, 0, 0}
};

static const DeviceSpec *find_spec(const char *machine) {
    if (!machine) return NULL;
    for (int i = 0; kDeviceSpecs[i].machine; i++)
        if (strcmp(kDeviceSpecs[i].machine, machine) == 0)
            return &kDeviceSpecs[i];
    return NULL;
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

// fake boottime — generated once per process, stable across the session
static struct timeval gFakeBoottime = {0, 0};
static pthread_once_t gBoottimeOnce = PTHREAD_ONCE_INIT;

// fake serial — derived from IDFV, 12-char Apple base-34 format
static char gFakeSerial[16] = {0};

#define IC_LOG(fmt, ...) do { \
    if (gDebugLog) { \
        NSString *_m = [NSString stringWithFormat:fmt, ##__VA_ARGS__]; \
        os_log_with_type(OS_LOG_DEFAULT, OS_LOG_TYPE_ERROR, "[iClean] %{public}@", _m); \
    } \
} while(0)

static NSDictionary *snapshot_profile(void) {
    pthread_mutex_lock(&gLock);
    NSDictionary *p = gProfile;
    pthread_mutex_unlock(&gLock);
    return p;
}

static NSUUID *safe_uuid(NSString *str) {
    if (!str.length) return nil;
    return [[NSUUID alloc] initWithUUIDString:
        [str stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]];
}

// ==================== BOOTTIME GENERATOR ====================
// Shopee reads kern.boottime via sysctl and flags devices that just rebooted
// (uptime < 10 min looks like an anti-detection reset).
// Generate a stable fake boottime seeded from the bundle ID so it's consistent
// within a process lifetime but different per app.

static void init_fake_boottime(void) {
    struct timeval now;
    gettimeofday(&now, NULL);

    NSString *bid = NSBundle.mainBundle.bundleIdentifier ?: @"unknown";
    uint32_t seed = 0;
    for (NSUInteger i = 0; i < bid.length; i++)
        seed = seed * 31u + (uint32_t)[bid characterAtIndex:i];

    // uptime: 2–4 days + variable hours/minutes so it doesn't look templated
    uint32_t day  = 2u + (seed % 3u);
    uint32_t hour = (seed >> 8)  % 24u;
    uint32_t min  = (seed >> 16) % 60u;
    time_t uptime = (time_t)(day * 86400u + hour * 3600u + min * 60u);

    gFakeBoottime.tv_sec  = now.tv_sec - uptime;
    gFakeBoottime.tv_usec = (suseconds_t)((seed >> 20) % 999999u);
}

// ==================== SERIAL GENERATOR ====================
// Apple serial format: 12 chars, base-34 (no I, O, U).
// Derived deterministically from IDFV so it stays consistent per profile.

static void compute_fake_serial(const char *idfv) {
    static const char b34[] = "ABCDEFGHJKLMNPQRSTVWXYZ0123456789";
    uint8_t seed[16] = {0};
    int b = 0;
    if (idfv) {
        const char *p = idfv;
        while (*p && b < 16) {
            if (*p == '-') { p++; continue; }
            if (!p[1]) break;
            char hex[3] = {p[0], p[1], 0};
            seed[b++] = (uint8_t)strtol(hex, NULL, 16);
            p += 2;
        }
    }
    for (int i = 0; i < 12; i++)
        gFakeSerial[i] = b34[seed[i % 16] % (uint8_t)(sizeof(b34) - 1)];
    gFakeSerial[12] = '\0';
}

// ==================== JB PATH TABLE ====================

static const char *kJBPaths[] = {
    "/Applications/Cydia.app",   "/Applications/Sileo.app",
    "/Applications/Zebra.app",   "/Applications/Installer.app",
    "/Applications/Filza.app",   "/Applications/NewTerm.app",
    "/Applications/TrollStore.app",
    "/Library/MobileSubstrate",
    "/Library/Frameworks/CydiaSubstrate.framework",
    "/usr/libexec/cydia", "/usr/sbin/sshd", "/usr/bin/sshd",
    "/etc/apt", "/private/var/lib/apt", "/private/var/lib/cydia",
    "/private/var/stash", "/private/etc/apt",
    "/var/jb", "/var/checkra1n", "/tmp/cydia.log",
    NULL
};

static BOOL jb_path(const char *p) {
    if (!p || gLoadingCfg || is_own_prefs_c(p)) return NO;
    for (int i = 0; kJBPaths[i]; i++) {
        size_t len = strlen(kJBPaths[i]);
        if (strncmp(p, kJBPaths[i], len) == 0 && (p[len] == '\0' || p[len] == '/'))
            return YES;
    }
    if (strncmp(p, "/private/preboot/", 17) == 0)
        if (strstr(p, "jb-") || strstr(p, "procursus") ||
            strstr(p, "dopamine") || strstr(p, "palera1n"))
            return YES;
    return NO;
}

// ==================== CONFIG LOAD ====================

static NSString *resolve_prefs_path(void) {
    if (access(PREFS_ROOTLESS.UTF8String, F_OK) == 0 ||
        access("/var/jb/var/mobile/Library/Preferences", F_OK) == 0)
        return PREFS_ROOTLESS;
    return PREFS_ROOTFUL;
}

static void load_config(void) {
    @autoreleasepool {
        NSString *path = resolve_prefs_path();
        gLoadingCfg = YES;
        NSDictionary *raw = [NSDictionary dictionaryWithContentsOfFile:path];
        gLoadingCfg = NO;

        BOOL enabled     = [raw[@"enabled"]       boolValue];
        BOOL hideJB      = [raw[@"hideJailbreak"]  boolValue];
        BOOL safeMode    = raw[@"safeMode"] ? [raw[@"safeMode"] boolValue] : YES;
        BOOL useFishhook = [raw[@"useFishhook"]   boolValue];
        BOOL debugLog    = [raw[@"debugLog"]       boolValue];

        NSDictionary *nextProfile = nil;
        NSString *bid = NSBundle.mainBundle.bundleIdentifier;
        if (enabled && raw && bid.length) {
            NSString *pid = raw[@"apps"][bid];
            if (pid.length && [raw[@"profiles"][pid] isKindOfClass:[NSDictionary class]])
                nextProfile = [raw[@"profiles"][pid] copy];
        }

        pthread_mutex_lock(&gLock);
        gEnabled     = enabled;
        gHideJB      = hideJB;
        gSafeMode    = safeMode;
        gUseFishhook = useFishhook;
        gDebugLog    = debugLog;
        gProfile     = nextProfile;
        pthread_mutex_unlock(&gLock);

        if (nextProfile)
            compute_fake_serial([nextProfile[@"idfv"] UTF8String]);

        IC_LOG(@"bid=%@ enabled=%d safeMode=%d fishhook=%d hideJB=%d profile=%@",
               bid ?: @"nil", enabled, safeMode, useFishhook, hideJB,
               nextProfile[@"name"] ?: @"none");
    }
}

static void reload_callback(CFNotificationCenterRef c, void *o,
                            CFStringRef n, const void *obj, CFDictionaryRef i) {
    load_config();
}

// ==================== C HOOKS — sysctl helpers ====================

static int write_str(const char *s, void *oldp, size_t *oldlen) {
    size_t need = strlen(s) + 1;
    if (!oldlen) return 0;
    if (!oldp)   { *oldlen = need; return 0; }
    if (*oldlen < need) {
        strlcpy((char *)oldp, s, *oldlen);
        *oldlen = need; errno = ENOMEM; return -1;
    }
    memcpy(oldp, s, need); *oldlen = need; return 0;
}

static int write_u32(uint32_t v, void *oldp, size_t *oldlen) {
    if (!oldlen) return 0;
    if (!oldp)   { *oldlen = sizeof(v); return 0; }
    if (*oldlen < sizeof(v)) { errno = ENOMEM; return -1; }
    memcpy(oldp, &v, sizeof(v)); *oldlen = sizeof(v); return 0;
}

static int write_u64(uint64_t v, void *oldp, size_t *oldlen) {
    if (!oldlen) return 0;
    if (!oldp)   { *oldlen = sizeof(v); return 0; }
    if (*oldlen < sizeof(v)) { errno = ENOMEM; return -1; }
    memcpy(oldp, &v, sizeof(v)); *oldlen = sizeof(v); return 0;
}

// ==================== C HOOKS — sysctlbyname ====================
// Extended over the original: now covers hw.memsize, physicalcpu, logicalcpu,
// cpufrequency, ncpu, kern.boottime, kern.uuid, kern.hostname.
// All values are consistent with the declared hw.machine via kDeviceSpecs.

static int (*orig_sctl)(const char *, void *, size_t *, void *, size_t) = sysctlbyname;

static int hook_sctl(const char *name, void *oldp, size_t *oldlen,
                     void *newp, size_t newlen) {
    if (!gEnabled || (gSafeMode && !gUseFishhook))
        return orig_sctl(name, oldp, oldlen, newp, newlen);

    NSDictionary *prof = snapshot_profile();
    if (!prof || !name)
        return orig_sctl(name, oldp, oldlen, newp, newlen);

    pthread_once(&gBoottimeOnce, init_fake_boottime);

    NSString *modelStr = prof[@"model"];
    const char *machine = modelStr.UTF8String;
    const DeviceSpec *spec = find_spec(machine);

    // ---- model identity ----
    if (strcmp(name, "hw.machine") == 0 && modelStr.length) {
        IC_LOG(@"sysctl hw.machine -> %@", modelStr);
        return write_str(machine, oldp, oldlen);
    }
    if (strcmp(name, "hw.model") == 0) {
        NSString *b = prof[@"boardId"];
        if (b.length) return write_str(b.UTF8String, oldp, oldlen);
    }

    // ---- hardware specs — consistent with declared model ----
    if (spec) {
        if (strcmp(name, "hw.memsize") == 0) {
            IC_LOG(@"sysctl hw.memsize -> %llu", spec->ram_bytes);
            return write_u64(spec->ram_bytes, oldp, oldlen);
        }
        if (strcmp(name, "hw.physicalcpu") == 0 ||
            strcmp(name, "hw.physicalcpu_max") == 0)
            return write_u32(spec->phys_cpu, oldp, oldlen);

        if (strcmp(name, "hw.logicalcpu") == 0 ||
            strcmp(name, "hw.logicalcpu_max") == 0 ||
            strcmp(name, "hw.ncpu") == 0)
            return write_u32(spec->log_cpu, oldp, oldlen);

        if (strcmp(name, "hw.cpufrequency") == 0 ||
            strcmp(name, "hw.cpufrequency_max") == 0 ||
            strcmp(name, "hw.tbfrequency") == 0)
            return write_u64(spec->cpu_freq, oldp, oldlen);
    }

    // ---- timing / identity ----
    if (strcmp(name, "kern.boottime") == 0) {
        if (!oldlen) return 0;
        if (!oldp)   { *oldlen = sizeof(struct timeval); return 0; }
        if (*oldlen >= sizeof(struct timeval)) {
            memcpy(oldp, &gFakeBoottime, sizeof(struct timeval));
            *oldlen = sizeof(struct timeval);
            IC_LOG(@"sysctl kern.boottime spoofed");
            return 0;
        }
    }
    if (strcmp(name, "kern.uuid") == 0) {
        NSString *idfv = prof[@"idfv"];
        if (idfv.length) return write_str(idfv.UTF8String, oldp, oldlen);
    }
    if (strcmp(name, "kern.hostname") == 0) {
        NSString *devName = prof[@"deviceName"];
        if (devName.length) return write_str(devName.UTF8String, oldp, oldlen);
    }

    return orig_sctl(name, oldp, oldlen, newp, newlen);
}

// ==================== C HOOKS — uname ====================

static int (*orig_uname)(struct utsname *) = uname;
static int hook_uname(struct utsname *buf) {
    int r = orig_uname(buf);
    NSDictionary *prof = snapshot_profile();
    if (r != 0 || !buf || !gEnabled || (gSafeMode && !gUseFishhook) || !prof) return r;
    NSString *m = prof[@"model"];
    if (m.length) strlcpy(buf->machine, m.UTF8String, sizeof(buf->machine));
    NSString *ver = prof[@"systemVersion"];
    if (ver.length) {
        // version string — format matches real kernel strings
        char rel[64];
        snprintf(rel, sizeof(rel), "Darwin Kernel Version %s", ver.UTF8String);
        strlcpy(buf->release, rel, sizeof(buf->release));
    }
    IC_LOG(@"uname.machine -> %@", m);
    return r;
}

// ==================== C HOOKS — IOKit ====================
// Shopee reads IOPlatformSerialNumber and IOPlatformUUID from the IOKit registry.
// These are hardware-level identifiers that survive app reinstall and even
// factory reset on some devices. Without spoofing these, the fingerprint
// report contains the real hardware serial even if every ObjC hook is in place.
//
// Hook: IORegistryEntryCreateCFProperty
// Gate: !gSafeMode only (requires MSHookFunction — not fishhook)
// IOPlatformSerialNumber -> gFakeSerial (derived from IDFV, stable per profile)
// IOPlatformUUID         -> IDFV value (makes UUID consistent with IDFV report)
// serial-number          -> same as IOPlatformSerialNumber

static CFTypeRef (*orig_IOProp)(io_registry_entry_t, CFStringRef,
                                CFAllocatorRef, IOOptionBits) = NULL;

static CFTypeRef hook_IOProp(io_registry_entry_t entry, CFStringRef key,
                              CFAllocatorRef alloc, IOOptionBits opts) {
    NSDictionary *prof = snapshot_profile();
    if (!gEnabled || gSafeMode || !prof) goto pass_io;

    if (CFStringCompare(key, CFSTR("IOPlatformSerialNumber"), 0) == kCFCompareEqualTo ||
        CFStringCompare(key, CFSTR("serial-number"),          0) == kCFCompareEqualTo ||
        CFStringCompare(key, CFSTR("hw-serialno"),            0) == kCFCompareEqualTo) {
        if (gFakeSerial[0]) {
            IC_LOG(@"IOKit(%@) -> %s", (__bridge NSString *)key, gFakeSerial);
            return CFStringCreateWithCString(alloc ?: kCFAllocatorDefault,
                                             gFakeSerial, kCFStringEncodingUTF8);
        }
    }
    if (CFStringCompare(key, CFSTR("IOPlatformUUID"), 0) == kCFCompareEqualTo) {
        NSString *idfv = prof[@"idfv"];
        if (idfv.length) {
            IC_LOG(@"IOKit(IOPlatformUUID) -> %@", idfv);
            return CFStringCreateCopy(alloc ?: kCFAllocatorDefault,
                                      (__bridge CFStringRef)idfv);
        }
    }

pass_io:
    return orig_IOProp ? orig_IOProp(entry, key, alloc, opts) : NULL;
}

// ==================== C HOOKS — Keychain ====================
// Shopee persists its device_id in the Keychain under service names matching
// its bundle ID or its internal SDK names. After an app wipe, if the Keychain
// entry survives (Keychain entries persist across app reinstall by default),
// Shopee reads the old device_id and ties this install to the previous account.
//
// Hook: SecItemCopyMatching
// Gate: !gSafeMode only
// Strategy: return errSecItemNotFound for any query whose kSecAttrService or
//   kSecAttrAccount contains shopee-pattern strings, forcing a fresh ID on
//   first launch. Conservative — does not intercept unrelated keychain reads.

static OSStatus (*orig_SecCopy)(CFDictionaryRef, CFTypeRef *) = NULL;

static OSStatus hook_SecCopy(CFDictionaryRef query, CFTypeRef *result) {
    NSDictionary *prof = snapshot_profile();
    if (!gEnabled || gSafeMode || !prof || !query) goto pass_sec;

    {
        // check kSecAttrService and kSecAttrAccount
        CFStringRef service = (CFStringRef)CFDictionaryGetValue(query, kSecAttrService);
        CFStringRef account = (CFStringRef)CFDictionaryGetValue(query, kSecAttrAccount);

        NSString *svc = service ? (__bridge NSString *)service : nil;
        NSString *acc = account ? (__bridge NSString *)account : nil;

        BOOL matchSvc = svc && ([svc containsString:@"shopee"] ||
                                 [svc containsString:@"Shopee"] ||
                                 [svc containsString:@"device_id"] ||
                                 [svc containsString:@"fingerprint"] ||
                                 [svc containsString:@"clientid"] ||
                                 [svc containsString:@"client_id"] ||
                                 [svc containsString:@"installid"] ||
                                 [svc containsString:@"install_id"]);

        BOOL matchAcc = acc && ([acc containsString:@"device"] ||
                                 [acc containsString:@"fingerprint"] ||
                                 [acc containsString:@"shopee"] ||
                                 [acc containsString:@"Shopee"]);

        if (matchSvc || matchAcc) {
            IC_LOG(@"SecItemCopyMatching blocked: svc=%@ acc=%@", svc, acc);
            if (result) *result = NULL;
            return errSecItemNotFound;
        }
    }

pass_sec:
    return orig_SecCopy ? orig_SecCopy(query, result) : errSecParam;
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
            return !jb_path([[p stringByAppendingPathComponent:name] UTF8String]);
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
    if (u) { IC_LOG(@"UIDevice.identifierForVendor -> %@", u.UUIDString); return u; }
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
    NSString *real = %orig;
    if (!v.length || [v isEqualToString:real]) return real;
    IC_LOG(@"UIDevice.systemVersion -> %@", v);
    return v;
}
- (NSString *)model         {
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
    if (maj == ver.majorVersion && min == ver.minorVersion && pat == ver.patchVersion) return ver;
    ver.majorVersion = maj; ver.minorVersion = min; ver.patchVersion = pat;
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
// These three bring NSProcessInfo in line with the sysctl spoof.
// Without them, NSProcessInfo.physicalMemory returns the real RAM
// while sysctl hw.memsize returns the spoofed value — a detectable mismatch.
- (NSUInteger)processorCount {
    NSDictionary *prof = snapshot_profile();
    if (!gEnabled || !prof) return %orig;
    const DeviceSpec *spec = find_spec([prof[@"model"] UTF8String]);
    return spec ? spec->phys_cpu : %orig;
}
- (NSUInteger)activeProcessorCount {
    NSDictionary *prof = snapshot_profile();
    if (!gEnabled || !prof) return %orig;
    const DeviceSpec *spec = find_spec([prof[@"model"] UTF8String]);
    return spec ? spec->log_cpu : %orig;
}
- (unsigned long long)physicalMemory {
    NSDictionary *prof = snapshot_profile();
    if (!gEnabled || !prof) return %orig;
    const DeviceSpec *spec = find_spec([prof[@"model"] UTF8String]);
    if (spec) { IC_LOG(@"NSProcessInfo.physicalMemory -> %llu", spec->ram_bytes); }
    return spec ? spec->ram_bytes : %orig;
}
%end

%hook ASIdentifierManager
- (NSUUID *)advertisingIdentifier {
    NSDictionary *prof = snapshot_profile();
    if (!gEnabled || !prof) return %orig;
    NSUUID *u = safe_uuid(prof[@"idfa"]);
    if (u) { IC_LOG(@"IDFA -> %@", u.UUIDString); return u; }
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
    if (gEnabled && !gSafeMode && prof && [prof[@"idfa"] length]) return 3; // authorized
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
        if (tz.length) { NSTimeZone *c = [NSTimeZone timeZoneWithName:tz]; if (c) return c; }
    }
    return %orig;
}
+ (NSTimeZone *)defaultTimeZone {
    NSDictionary *prof = snapshot_profile();
    if (gEnabled && prof) {
        NSString *tz = prof[@"timezone"];
        if (tz.length) { NSTimeZone *c = [NSTimeZone timeZoneWithName:tz]; if (c) return c; }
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
    CLLocationCoordinate2D c = %orig;
    NSDictionary *prof = snapshot_profile();
    if (gEnabled && prof) {
        NSString *lat = prof[@"lat"], *lon = prof[@"lon"];
        if (lat.length && lon.length) {
            c.latitude = lat.doubleValue; c.longitude = lon.doubleValue;
        }
    }
    return c;
}
%end

%hook CLLocationManager
- (CLLocation *)location {
    NSDictionary *prof = snapshot_profile();
    if (gEnabled && prof) {
        NSString *lat = prof[@"lat"], *lon = prof[@"lon"];
        if (lat.length && lon.length)
            return [[CLLocation alloc] initWithLatitude:lat.doubleValue
                                              longitude:lon.doubleValue];
    }
    return %orig;
}
%end

%end // EnvSpoof

// ---- Pasteboard fingerprint block ----
// Shopee's SDK may plant a device fingerprint token on the general pasteboard
// on first install, then read it back after reinstall to link identities.
// We block reads that match the UUID/hex-string pattern used for such tokens.
// String copy/paste from the user is not affected — we only block 32-64 char hex strings.

%group PasteboardSpoof

%hook UIPasteboard
- (NSString *)string {
    if (!gEnabled) return %orig;
    NSString *s = %orig;
    if (!s || s.length < 32 || s.length > 128) return s;
    // check for hex/UUID pattern — user text is unlikely to be pure hex of this length
    BOOL fp = YES;
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') ||
              (c >= 'A' && c <= 'F') || c == '-' || c == '_')) {
            fp = NO; break;
        }
    }
    if (fp) { IC_LOG(@"UIPasteboard.string blocked (fingerprint pattern)"); return nil; }
    return s;
}
- (NSData *)data {
    // block raw byte reads <= 256 bytes — typical size of an encoded device token
    if (!gEnabled) return %orig;
    NSData *d = %orig;
    if (d && d.length > 0 && d.length <= 256) {
        IC_LOG(@"UIPasteboard.data blocked (%lu bytes)", (unsigned long)d.length);
        return nil;
    }
    return d;
}
%end

%end // PasteboardSpoof

// ==================== CONSTRUCTOR ====================

%ctor {
    NSString *bid = NSBundle.mainBundle.bundleIdentifier;
    if (!bid.length ||
        [bid isEqualToString:@"com.noob.iclean"] ||
        [bid isEqualToString:@"com.apple.springboard"])
        return;

    @autoreleasepool { load_config(); }

    CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(),
        NULL, reload_callback,
        CFSTR("com.noob.iclean.reload"),
        NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately);

    if (!gEnabled || (!snapshot_profile() && !gHideJB))
        return;

    if (snapshot_profile()) {
        // pre-compute serial + boottime so they're ready before the first hook fires
        NSDictionary *prof = snapshot_profile();
        compute_fake_serial([prof[@"idfv"] UTF8String]);
        pthread_once(&gBoottimeOnce, init_fake_boottime);

        if (gUseFishhook) {
            // fishhook path: rebinds GOT entries in every loaded image.
            // IOKit and SecItem are included — catches apps that import them directly.
            struct rebinding rebinds[] = {
                {"sysctlbyname",                   (void *)hook_sctl,    (void **)&orig_sctl},
                {"uname",                          (void *)hook_uname,   (void **)&orig_uname},
                {"IORegistryEntryCreateCFProperty",(void *)hook_IOProp,  (void **)&orig_IOProp},
                {"SecItemCopyMatching",            (void *)hook_SecCopy, (void **)&orig_SecCopy},
            };
            rebind_symbols(rebinds, 4);
            IC_LOG(@"fishhook installed (4 symbols) for %@", bid);
        } else if (!gSafeMode) {
            // MSHookFunction path: patches the actual library function in memory.
            // Deeper than fishhook — catches indirect calls through frameworks too.
            MSHookFunction((void *)sysctlbyname,
                           (void *)hook_sctl,    (void **)&orig_sctl);
            MSHookFunction((void *)uname,
                           (void *)hook_uname,   (void **)&orig_uname);
            MSHookFunction((void *)IORegistryEntryCreateCFProperty,
                           (void *)hook_IOProp,  (void **)&orig_IOProp);
            MSHookFunction((void *)SecItemCopyMatching,
                           (void *)hook_SecCopy, (void **)&orig_SecCopy);
            IC_LOG(@"MSHookFunction installed (4 symbols) for %@", bid);
        }

        %init(DeviceSpoof);
        %init(CarrierSpoof);
        %init(EnvSpoof);
        %init(PasteboardSpoof);
    }

    if (gHideJB)
        %init(JBHider);
}
