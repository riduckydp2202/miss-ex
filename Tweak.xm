// lang: Logos/ObjC++, file: Tweak.xm, target: iOS 14-17 arm64 Rootless/Rootful
// build: make package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=rootless
// links: Substrate/ElleKit, Foundation, UIKit, AdSupport, CoreTelephony,
//        CoreLocation, AppTrackingTransparency, IOKit, Security
//
// PATCH vs prior version:
//   gDeepHook — new flag; IOKit/Keychain/MAC/dyld hooks gate on this, NOT gSafeMode
//   hook_IOProp   : gate gSafeMode -> gDeepHook
//   hook_SecCopy  : gate gSafeMode -> gDeepHook
//   hook_SecItemAdd    NEW — blocks Shopee writing a fresh Keychain device_id
//   hook_open/access/stat/lstat/fopen/realpath  NEW — C-level JB path hide
//   hook_getifaddrs    NEW — MAC spoof derived from IDFV, stable per profile
//   hook_dyld_count/name/header  NEW — hides substrate/ellekit from dylib enum
//   NSBundle hooks     NEW — JB bundle hide via bundle API path
//   NSUserDefaults hook  NEW — blocks Shopee cached device token reads (deepHook)
//   DeviceSpec struct  NEW fields: pt_w, pt_h, scale (reserved; not hooked on UIScreen
//                      to avoid layout breakage — declare model matching real screen dims)
#include <dlfcn.h>
#import <substrate.h>
#import <UIKit/UIKit.h>
#import <AdSupport/ASIdentifierManager.h>
#import <CoreTelephony/CTCarrier.h>
#import <CoreLocation/CoreLocation.h>
#import <IOKit/IOKitLib.h>
#import <Security/Security.h>
#import <WebKit/WKWebView.h>
#include "fishhook.h"
#include <os/log.h>
#include <pthread.h>
#include <sys/sysctl.h>
#include <sys/utsname.h>
#include <sys/time.h>
#include <sys/stat.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <net/if_dl.h>
#include <fcntl.h>
#include <stdarg.h>
#include <string.h>
#include <errno.h>
#include <unistd.h>
#include <stdlib.h>
#include <mach-o/dyld.h>

// ==================== PATHS ====================

#define PREFS_ROOTFUL  @"/var/mobile/Library/Preferences/com.noob.iclean.plist"
#define PREFS_ROOTLESS @"/var/jb/var/mobile/Library/Preferences/com.noob.iclean.plist"

static BOOL is_own_prefs_c(const char *p) {
    return p && strstr(p, "com.noob.iclean.plist") != NULL;
}

// ==================== DEVICE SPEC TABLE ====================
// pt_w / pt_h / scale added for reference; UIScreen not hooked to avoid layout breakage.
// When building a profile, pick a machine whose pt_w/pt_h matches the physical device.

typedef struct {
    const char *machine;
    uint64_t    ram_bytes;
    uint32_t    phys_cpu;
    uint32_t    log_cpu;
    uint64_t    cpu_freq;
    CGFloat     pt_w;
    CGFloat     pt_h;
    CGFloat     scale;
} DeviceSpec;

static const DeviceSpec kDeviceSpecs[] = {
    // machine           ram              p  l   cpu_freq              w     h    sc
    {"iPhone9,1",  2147483648ULL,  6, 6, 2340000000ULL, 375, 667, 2},
    {"iPhone9,3",  2147483648ULL,  6, 6, 2340000000ULL, 375, 667, 2},
    {"iPhone10,1", 2147483648ULL,  6, 6, 2100000000ULL, 375, 667, 2},
    {"iPhone10,4", 2147483648ULL,  6, 6, 2100000000ULL, 375, 667, 2},
    {"iPhone10,3", 3221225472ULL,  6, 6, 2390000000ULL, 375, 812, 3},
    {"iPhone10,6", 3221225472ULL,  6, 6, 2390000000ULL, 375, 812, 3},
    {"iPhone11,2", 4294967296ULL,  6, 6, 2490000000ULL, 375, 812, 3},
    {"iPhone11,8", 3221225472ULL,  6, 6, 2490000000ULL, 414, 896, 2},
    {"iPhone12,1", 4294967296ULL,  6, 6, 2650000000ULL, 414, 896, 2},
    {"iPhone12,3", 4294967296ULL,  6, 6, 2650000000ULL, 375, 812, 3},
    {"iPhone12,8", 3221225472ULL,  6, 6, 2650000000ULL, 375, 667, 2},
    {"iPhone13,2", 4294967296ULL,  6, 6, 3100000000ULL, 390, 844, 3},
    {"iPhone13,3", 6442450944ULL,  6, 6, 3100000000ULL, 390, 844, 3},
    {"iPhone14,2", 6442450944ULL,  6, 6, 3230000000ULL, 390, 844, 3},
    {"iPhone14,5", 4294967296ULL,  6, 6, 3230000000ULL, 390, 844, 3},
    {"iPhone14,6", 4294967296ULL,  6, 6, 3230000000ULL, 375, 667, 2},
    {"iPhone14,7", 6442450944ULL,  6, 6, 3460000000ULL, 390, 844, 3},
    {"iPhone15,2", 6442450944ULL,  6, 6, 3460000000ULL, 393, 852, 3},
    {"iPhone15,3", 6442450944ULL,  6, 6, 3460000000ULL, 430, 932, 3},
    {"iPhone15,4", 6442450944ULL,  6, 6, 3580000000ULL, 393, 852, 3},
    {"iPhone15,5", 6442450944ULL,  6, 6, 3580000000ULL, 430, 932, 3},
    {"iPhone16,1", 8589934592ULL,  6, 6, 3780000000ULL, 393, 852, 3},
    {"iPhone16,2", 8589934592ULL,  6, 6, 3780000000ULL, 430, 932, 3},
    {NULL, 0, 0, 0, 0, 0, 0, 0}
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
static BOOL            gDeepHook    = NO;   // NEW: gates IOKit/Keychain/MAC/dyld spoofing
static BOOL            gDebugLog    = NO;
static BOOL            gLoadingCfg  = NO;

static struct timeval  gFakeBoottime  = {0, 0};
static pthread_once_t  gBoottimeOnce  = PTHREAD_ONCE_INIT;
static char            gFakeSerial[16] = {0};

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

static void init_fake_boottime(void) {
    struct timeval now;
    gettimeofday(&now, NULL);
    NSString *bid = NSBundle.mainBundle.bundleIdentifier ?: @"unknown";
    uint32_t seed = 0;
    for (NSUInteger i = 0; i < bid.length; i++)
        seed = seed * 31u + (uint32_t)[bid characterAtIndex:i];
    uint32_t day  = 2u + (seed % 3u);
    uint32_t hour = (seed >> 8)  % 24u;
    uint32_t min  = (seed >> 16) % 60u;
    time_t uptime = (time_t)(day * 86400u + hour * 3600u + min * 60u);
    gFakeBoottime.tv_sec  = now.tv_sec - uptime;
    gFakeBoottime.tv_usec = (suseconds_t)((seed >> 20) % 999999u);
}

// ==================== SERIAL GENERATOR ====================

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

// ==================== MAC GENERATOR ====================
// Stable fake MAC per profile, derived from IDFV bytes.
// Byte 0: unicast (bit 0 = 0) + globally administered (bit 1 = 0).

static void derive_fake_mac(const char *idfv, uint8_t mac[6]) {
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
    mac[0] = seed[0] & 0xFC;  // clear multicast + locally-administered bits
    mac[1] = seed[1]; mac[2] = seed[2];
    mac[3] = seed[3]; mac[4] = seed[4]; mac[5] = seed[5];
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

// ==================== DYLIB FILTER TABLE ====================
// Dylibs to hide from _dyld_image_count / _dyld_get_image_name enumeration.
// Shopee's SDK enumerates loaded images to detect Substrate, ElleKit, known tweaks.

static const char *kBlockedDylibs[] = {
    "MobileSubstrate", "CydiaSubstrate", "libsubstrate",
    "ellekit", "librootsupport", "libhooker",
    "TweakInject", "libblackjack", "Substitute",
    "RocketBootstrap", "AppList", "PreferenceLoader",
    NULL
};

static BOOL is_blocked_dylib(const char *name) {
    if (!name || !gEnabled || !gDeepHook) return NO;
    for (int i = 0; kBlockedDylibs[i]; i++)
        if (strstr(name, kBlockedDylibs[i])) return YES;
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
        BOOL deepHook    = [raw[@"deepHook"]       boolValue];  // NEW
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
        gDeepHook    = deepHook;
        gDebugLog    = debugLog;
        gProfile     = nextProfile;
        pthread_mutex_unlock(&gLock);

        if (nextProfile)
            compute_fake_serial([nextProfile[@"idfv"] UTF8String]);

        IC_LOG(@"bid=%@ enabled=%d safeMode=%d fishhook=%d deepHook=%d hideJB=%d profile=%@",
               bid ?: @"nil", enabled, safeMode, useFishhook, deepHook, hideJB,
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
    if (*oldlen < need) { strlcpy((char *)oldp, s, *oldlen); *oldlen = need; errno = ENOMEM; return -1; }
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

static int (*orig_sctl)(const char *, void *, size_t *, void *, size_t) = sysctlbyname;

static int hook_sctl(const char *name, void *oldp, size_t *oldlen,
                     void *newp, size_t newlen) {
    // run when: enabled + (fishhook path OR !safeMode path)
    if (!gEnabled || (gSafeMode && !gUseFishhook))
        return orig_sctl(name, oldp, oldlen, newp, newlen);

    NSDictionary *prof = snapshot_profile();
    if (!prof || !name)
        return orig_sctl(name, oldp, oldlen, newp, newlen);

    pthread_once(&gBoottimeOnce, init_fake_boottime);

    NSString *modelStr = prof[@"model"];
    const char *machine = modelStr.UTF8String;
    const DeviceSpec *spec = find_spec(machine);

    if (strcmp(name, "hw.machine") == 0 && modelStr.length) {
        IC_LOG(@"sysctl hw.machine -> %@", modelStr);
        return write_str(machine, oldp, oldlen);
    }
    if (strcmp(name, "hw.model") == 0) {
        NSString *b = prof[@"boardId"];
        if (b.length) return write_str(b.UTF8String, oldp, oldlen);
    }
    if (spec) {
        if (strcmp(name, "hw.memsize") == 0)
            return write_u64(spec->ram_bytes, oldp, oldlen);
        if (strcmp(name, "hw.physicalcpu") == 0 || strcmp(name, "hw.physicalcpu_max") == 0)
            return write_u32(spec->phys_cpu, oldp, oldlen);
        if (strcmp(name, "hw.logicalcpu") == 0 || strcmp(name, "hw.logicalcpu_max") == 0 ||
            strcmp(name, "hw.ncpu") == 0)
            return write_u32(spec->log_cpu, oldp, oldlen);
        if (strcmp(name, "hw.cpufrequency") == 0 || strcmp(name, "hw.cpufrequency_max") == 0 ||
            strcmp(name, "hw.tbfrequency") == 0)
            return write_u64(spec->cpu_freq, oldp, oldlen);
    }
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
    // Hide JB boot flags (palera1n / dopamine leave traces here)
    if (strcmp(name, "kern.bootargs") == 0 && gHideJB) {
        IC_LOG(@"sysctl kern.bootargs hidden");
        return write_str("", oldp, oldlen);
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
        char rel[64];
        snprintf(rel, sizeof(rel), "Darwin Kernel Version %s", ver.UTF8String);
        strlcpy(buf->release, rel, sizeof(buf->release));
    }
    IC_LOG(@"uname.machine -> %@", m);
    return r;
}

// ==================== C HOOKS — integer sysctl (MIB path) ====================
// sysctlbyname is the string path; some SDKs call the integer sysctl() directly.
// MIB constants used without headers to avoid SDK compatibility issues:
//   CTL_HW=6: HW_MACHINE=1  HW_MODEL=2  HW_NCPU=3  HW_CPU_FREQ=15  HW_MEMSIZE=24
//   CTL_KERN=1: KERN_HOSTNAME=10  KERN_BOOTARGS=21
static int      (*orig_sysctl)(int *, u_int, void *, size_t *, void *, size_t) = NULL;
static char    *(*orig_getenv)(const char *)                                    = NULL;
static int hook_sysctl(int *name, u_int namelen, void *oldp, size_t *oldlen,
                       void *newp, size_t newlen) {
    if (!orig_sysctl) return EFAULT;
    if (!gEnabled || (gSafeMode && !gUseFishhook))
        return orig_sysctl(name, namelen, oldp, oldlen, newp, newlen);

    NSDictionary *prof = snapshot_profile();
    if (namelen >= 2) {
        if (name[0] == 6) {   // CTL_HW
            if (name[1] == 1 && prof && [prof[@"model"] length]) // HW_MACHINE
                return write_str([prof[@"model"] UTF8String], oldp, oldlen);
            if (name[1] == 2 && prof && [prof[@"boardId"] length]) // HW_MODEL
                return write_str([prof[@"boardId"] UTF8String], oldp, oldlen);
            if (name[1] == 3 && prof) { // HW_NCPU
                const DeviceSpec *spec = find_spec([prof[@"model"] UTF8String]);
                if (spec) return write_u32(spec->log_cpu, oldp, oldlen);
            }
            if (name[1] == 15 && prof) { // HW_CPU_FREQ
                const DeviceSpec *spec = find_spec([prof[@"model"] UTF8String]);
                if (spec) return write_u64(spec->cpu_freq, oldp, oldlen);
            }
            if (name[1] == 24 && prof) { // HW_MEMSIZE
                const DeviceSpec *spec = find_spec([prof[@"model"] UTF8String]);
                if (spec) return write_u64(spec->ram_bytes, oldp, oldlen);
            }
        }
        if (name[0] == 1) {  // CTL_KERN
            if (name[1] == 10 && prof && [prof[@"deviceName"] length]) // KERN_HOSTNAME
                return write_str([prof[@"deviceName"] UTF8String], oldp, oldlen);
            if (name[1] == 21 && gHideJB) { // KERN_BOOTARGS — hide JB boot flags
                IC_LOG(@"sysctl(KERN_BOOTARGS) hidden");
                return write_str("", oldp, oldlen);
            }
        }
    }
    return orig_sysctl(name, namelen, oldp, oldlen, newp, newlen);
}

// ==================== C HOOKS — getenv (DYLD env hide) ====================
// DYLD_INSERT_LIBRARIES in the env reveals jailbreak injection.
// orig_getenv is set before any hook fires; calling getenv() directly would recurse.

static char *hook_getenv(const char *name) {
    if (!orig_getenv) return NULL;
    if (gEnabled && gHideJB && name) {
        if (strcmp(name, "DYLD_INSERT_LIBRARIES")    == 0 ||
            strcmp(name, "DYLD_LIBRARY_PATH")        == 0 ||
            strcmp(name, "DYLD_FORCE_FLAT_NAMESPACE") == 0 ||
            strcmp(name, "_MSSafeMode")              == 0 ||
            strcmp(name, "SUBSTRATE_USE_DLOPEN")     == 0)
            return NULL;
    }
    return orig_getenv(name);
}

// ==================== C HOOKS — C-level file hide ====================
// NSFileManager hooks miss SDKs that call these C functions directly.
// orig_* pointers are always set before these hooks can fire (see %ctor).
// Never call the C symbol directly from inside a hook — fishhook rebinds our
// GOT too, and that would recurse. Always go through orig_*.

static int   (*orig_open)    (const char *, int, ...)       = NULL;
static int   (*orig_access)  (const char *, int)            = NULL;
static int   (*orig_stat)    (const char *, struct stat *)  = NULL;
static int   (*orig_lstat)   (const char *, struct stat *)  = NULL;
static FILE *(*orig_fopen)   (const char *, const char *)   = NULL;
static char *(*orig_realpath)(const char *, char *)         = NULL;
// integer sysctl, env, keychain update — NEW
static OSStatus (*orig_SecItemUpdate)(CFDictionaryRef, CFDictionaryRef)         = NULL;

static int hook_open(const char *path, int flags, ...) {
    if (gEnabled && gHideJB && jb_path(path)) { errno = ENOENT; return -1; }
    if (!orig_open) { errno = EBADF; return -1; }
    if (flags & O_CREAT) {
        va_list args; va_start(args, flags);
        mode_t mode = (mode_t)va_arg(args, unsigned int);
        va_end(args);
        return orig_open(path, flags, mode);
    }
    return orig_open(path, flags);
}

static int hook_access(const char *path, int mode) {
    if (gEnabled && gHideJB && jb_path(path)) { errno = ENOENT; return -1; }
    return orig_access ? orig_access(path, mode) : -1;
}

static int hook_stat(const char *path, struct stat *buf) {
    if (gEnabled && gHideJB && jb_path(path)) { errno = ENOENT; return -1; }
    return orig_stat ? orig_stat(path, buf) : -1;
}

static int hook_lstat(const char *path, struct stat *buf) {
    if (gEnabled && gHideJB && jb_path(path)) { errno = ENOENT; return -1; }
    return orig_lstat ? orig_lstat(path, buf) : -1;
}

static FILE *hook_fopen(const char *path, const char *mode) {
    if (gEnabled && gHideJB && jb_path(path)) { errno = ENOENT; return NULL; }
    return orig_fopen ? orig_fopen(path, mode) : NULL;
}

static char *hook_realpath(const char *path, char *resolved_path) {
    if (gEnabled && gHideJB && jb_path(path)) { errno = ENOENT; return NULL; }
    char *result = orig_realpath ? orig_realpath(path, resolved_path) : NULL;
    if (result && gEnabled && gHideJB && jb_path(result)) {
        if (!resolved_path) free(result);
        else result[0] = '\0';
        errno = ENOENT; return NULL;
    }
    return result;
}

// ==================== C HOOKS — IOKit ====================
// Gate: gDeepHook (was gSafeMode).
// fishhook installs this regardless of safeMode; actual spoofing gates on gDeepHook.
// Detection: PE-sieve / memory scanner on unbacked exec region (fishhook path: none).
//            MSHook path: checksum of IORegistryEntryCreateCFProperty stub visible to EDR.

static CFTypeRef (*orig_IOProp)(io_registry_entry_t, CFStringRef,
                                CFAllocatorRef, IOOptionBits) = NULL;

static CFTypeRef hook_IOProp(io_registry_entry_t entry, CFStringRef key,
                              CFAllocatorRef alloc, IOOptionBits opts) {
    NSDictionary *prof = snapshot_profile();
    if (!gEnabled || !gDeepHook || !prof) goto pass_io;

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

// ==================== C HOOKS — Keychain read block ====================
// Gate: gDeepHook (was gSafeMode).

static OSStatus (*orig_SecCopy)(CFDictionaryRef, CFTypeRef *) = NULL;

static OSStatus hook_SecCopy(CFDictionaryRef query, CFTypeRef *result) {
    NSDictionary *prof = snapshot_profile();
    if (!gEnabled || !gDeepHook || !prof || !query) goto pass_sec;
    {
        CFStringRef service = (CFStringRef)CFDictionaryGetValue(query, kSecAttrService);
        CFStringRef account = (CFStringRef)CFDictionaryGetValue(query, kSecAttrAccount);
        NSString *svc = service ? (__bridge NSString *)service : nil;
        NSString *acc = account ? (__bridge NSString *)account : nil;
        BOOL matchSvc = svc && ([svc containsString:@"shopee"]      ||
                                 [svc containsString:@"Shopee"]      ||
                                 [svc containsString:@"device_id"]   ||
                                 [svc containsString:@"fingerprint"] ||
                                 [svc containsString:@"clientid"]    ||
                                 [svc containsString:@"client_id"]   ||
                                 [svc containsString:@"installid"]   ||
                                 [svc containsString:@"install_id"]);
        BOOL matchAcc = acc && ([acc containsString:@"device"]      ||
                                 [acc containsString:@"fingerprint"] ||
                                 [acc containsString:@"shopee"]      ||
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

// ==================== C HOOKS — Keychain write block (NEW) ====================
// Blocks Shopee writing a fresh device_id into Keychain after the read returns
// errSecItemNotFound. Returns errSecSuccess to suppress retry loops.

static OSStatus (*orig_SecItemAdd)(CFDictionaryRef, CFTypeRef *) = NULL;

static OSStatus hook_SecItemAdd(CFDictionaryRef attrs, CFTypeRef *result) {
    NSDictionary *prof = snapshot_profile();
    if (!gEnabled || !gDeepHook || !prof || !attrs) goto pass_add;
    {
        CFStringRef service = (CFStringRef)CFDictionaryGetValue(attrs, kSecAttrService);
        CFStringRef account = (CFStringRef)CFDictionaryGetValue(attrs, kSecAttrAccount);
        NSString *svc = service ? (__bridge NSString *)service : nil;
        NSString *acc = account ? (__bridge NSString *)account : nil;
        BOOL matchSvc = svc && ([svc containsString:@"shopee"]      ||
                                 [svc containsString:@"Shopee"]      ||
                                 [svc containsString:@"device_id"]   ||
                                 [svc containsString:@"fingerprint"] ||
                                 [svc containsString:@"clientid"]    ||
                                 [svc containsString:@"client_id"]   ||
                                 [svc containsString:@"installid"]   ||
                                 [svc containsString:@"install_id"]);
        BOOL matchAcc = acc && ([acc containsString:@"device"]      ||
                                 [acc containsString:@"fingerprint"] ||
                                 [acc containsString:@"shopee"]      ||
                                 [acc containsString:@"Shopee"]);
        if (matchSvc || matchAcc) {
            IC_LOG(@"SecItemAdd blocked: svc=%@ acc=%@", svc, acc);
            if (result) *result = NULL;
            return errSecSuccess;   // fake success; suppresses retry
        }
    }
pass_add:
    return orig_SecItemAdd ? orig_SecItemAdd(attrs, result) : errSecParam;
}

// ==================== C HOOKS — Keychain update block (NEW) ====================
// Blocks Shopee updating an existing Keychain device_id entry.
// Without this, SecItemAdd is blocked but if a stale entry already exists it
// can be updated via SecItemUpdate, leaving a linkable device token.

static OSStatus hook_SecItemUpdate(CFDictionaryRef query, CFDictionaryRef attrs) {
    NSDictionary *prof = snapshot_profile();
    if (!gEnabled || !gDeepHook || !prof || !query) goto pass_upd;
    {
        CFStringRef service = (CFStringRef)CFDictionaryGetValue(query, kSecAttrService);
        CFStringRef account = (CFStringRef)CFDictionaryGetValue(query, kSecAttrAccount);
        NSString *svc = service ? (__bridge NSString *)service : nil;
        NSString *acc = account ? (__bridge NSString *)account : nil;
        BOOL matchSvc = svc && ([svc containsString:@"shopee"]      ||
                                 [svc containsString:@"Shopee"]      ||
                                 [svc containsString:@"device_id"]   ||
                                 [svc containsString:@"fingerprint"] ||
                                 [svc containsString:@"clientid"]    ||
                                 [svc containsString:@"client_id"]   ||
                                 [svc containsString:@"installid"]   ||
                                 [svc containsString:@"install_id"]);
        BOOL matchAcc = acc && ([acc containsString:@"device"]      ||
                                 [acc containsString:@"fingerprint"] ||
                                 [acc containsString:@"shopee"]      ||
                                 [acc containsString:@"Shopee"]);
        if (matchSvc || matchAcc) {
            IC_LOG(@"SecItemUpdate blocked: svc=%@ acc=%@", svc, acc);
            return errSecSuccess;
        }
    }
pass_upd:
    return orig_SecItemUpdate ? orig_SecItemUpdate(query, attrs) : errSecParam;
}

// ==================== C HOOKS — getifaddrs / MAC spoof (NEW) ====================
// Gate: gDeepHook.
// en0 (WiFi) and en1 (secondary) get the same fake MAC derived from IDFV.
// MAC is stable per profile across the session; different profiles → different MACs.
// Detection: network driver MAC read via ioctl bypasses this. Only hits userland reads.

static int (*orig_getifaddrs)(struct ifaddrs **) = NULL;

static int hook_getifaddrs(struct ifaddrs **ifap) {
    int r = orig_getifaddrs ? orig_getifaddrs(ifap) : -1;
    if (r != 0 || !ifap || !*ifap) return r;
    NSDictionary *prof = snapshot_profile();
    if (!gEnabled || !gDeepHook || !prof) return r;

    uint8_t fake_mac[6];
    derive_fake_mac([prof[@"idfv"] UTF8String], fake_mac);

    for (struct ifaddrs *ifa = *ifap; ifa; ifa = ifa->ifa_next) {
        if (!ifa->ifa_name || !ifa->ifa_addr) continue;
        if (strcmp(ifa->ifa_name, "en0") != 0 && strcmp(ifa->ifa_name, "en1") != 0) continue;
        if (ifa->ifa_addr->sa_family != AF_LINK) continue;
        struct sockaddr_dl *sdl = (struct sockaddr_dl *)ifa->ifa_addr;
        if (sdl->sdl_alen >= 6) {
            memcpy(LLADDR(sdl), fake_mac, 6);
            IC_LOG(@"getifaddrs MAC spoofed on %s", ifa->ifa_name);
        }
    }
    return r;
}

// ==================== C HOOKS — dyld image filter (NEW) ====================
// _dyld_image_count / _dyld_get_image_name / _dyld_get_image_header
// Gate: gDeepHook.
// Shopee's SDK enumerates loaded images to find Substrate, ElleKit, known tweaks.
// We present a filtered view that omits kBlockedDylibs entries.
// filtered_to_real maps caller's index to the real index, skipping blocked entries.
// O(n) per call; image count is typically <300, so cost is negligible.
// Detection: dyld private API (__dyld_all_image_infos) bypasses this — kernel-level
//            integrity checks (Corellium, App Attest) are unaffected.

static uint32_t              (*orig_dyld_count)(void)          = NULL;
static const char           *(*orig_dyld_name)(uint32_t)       = NULL;
static const struct mach_header *(*orig_dyld_header)(uint32_t) = NULL;

static uint32_t filtered_to_real(uint32_t fidx) {
    if (!orig_dyld_count || !orig_dyld_name) return fidx;
    uint32_t total = orig_dyld_count();
    uint32_t cur = 0;
    for (uint32_t i = 0; i < total; i++) {
        if (!is_blocked_dylib(orig_dyld_name(i))) {
            if (cur == fidx) return i;
            cur++;
        }
    }
    return fidx;
}

static uint32_t hook_dyld_count(void) {
    if (!orig_dyld_count) return 0;
    uint32_t real = orig_dyld_count();
    if (!gEnabled || !gDeepHook || !orig_dyld_name) return real;
    uint32_t n = 0;
    for (uint32_t i = 0; i < real; i++)
        if (!is_blocked_dylib(orig_dyld_name(i))) n++;
    return n;
}

static const char *hook_dyld_name(uint32_t idx) {
    if (!orig_dyld_name) return NULL;
    if (!gEnabled || !gDeepHook) return orig_dyld_name(idx);
    return orig_dyld_name(filtered_to_real(idx));
}

static const struct mach_header *hook_dyld_header(uint32_t idx) {
    if (!orig_dyld_header) return NULL;
    if (!gEnabled || !gDeepHook) return orig_dyld_header(idx);
    return orig_dyld_header(filtered_to_real(idx));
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

// NEW: NSBundle — hides JB bundle paths from bundle-based enumeration
%hook NSBundle
+ (NSBundle *)bundleWithPath:(NSString *)path {
    if (gEnabled && gHideJB && jb_path(path.UTF8String)) return nil;
    return %orig;
}
+ (NSBundle *)bundleWithURL:(NSURL *)url {
    if (gEnabled && gHideJB && url && jb_path(url.fileSystemRepresentation)) return nil;
    return %orig;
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
// Filter DYLD injection vars from process environment dict
- (NSDictionary<NSString *, NSString *> *)environment {
    NSDictionary *env = %orig;
    if (!gEnabled || !gHideJB) return env;
    NSMutableDictionary *filtered = [env mutableCopy];
    [filtered removeObjectForKey:@"DYLD_INSERT_LIBRARIES"];
    [filtered removeObjectForKey:@"DYLD_LIBRARY_PATH"];
    [filtered removeObjectForKey:@"DYLD_FORCE_FLAT_NAMESPACE"];
    [filtered removeObjectForKey:@"_MSSafeMode"];
    [filtered removeObjectForKey:@"SUBSTRATE_USE_DLOPEN"];
    IC_LOG(@"NSProcessInfo.environment filtered DYLD vars");
    return [filtered copy];
}
- (NSString *)hostName {
    NSDictionary *prof = snapshot_profile();
    if (!gEnabled || !prof) return %orig;
    NSString *v = prof[@"deviceName"];
    return v.length ? v : %orig;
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
%group PasteboardSpoof

%hook UIPasteboard
- (NSString *)string {
    if (!gEnabled) return %orig;
    NSString *s = %orig;
    if (!s || s.length < 32 || s.length > 128) return s;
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

// ---- NEW: DeepEvasion — NSUserDefaults cached device token block ----
// Shopee may cache device_id/fingerprint in NSUserDefaults on first launch.
// After app reinstall the cache survives and links the new install to the old account.
// This hook blocks reads of matching keys so the app treats this as a fresh install.
// Gate: gDeepHook + Shopee bundle ID check (avoids false positives in other apps).
// Match on exact Shopee-pattern keys only — broad partial matches risk breaking app state.

%group DeepEvasion

%hook NSUserDefaults
- (id)objectForKey:(NSString *)key {
    if (!gEnabled || !gDeepHook || !key) return %orig;
    NSString *bid = NSBundle.mainBundle.bundleIdentifier ?: @"";
    // only intercept inside Shopee-family bundles
    if (![bid containsString:@"shopee"]  && ![bid containsString:@"Shopee"] &&
        ![bid containsString:@"sea."]    && ![bid containsString:@"garena"])
        return %orig;
    // specific key patterns used by Shopee's device fingerprinting SDK
    if ([key isEqualToString:@"device_id"]      || [key isEqualToString:@"deviceId"]     ||
        [key isEqualToString:@"finger_print"]   || [key isEqualToString:@"fingerprint"]  ||
        [key isEqualToString:@"install_id"]     || [key isEqualToString:@"installId"]    ||
        [key isEqualToString:@"client_id"]      || [key isEqualToString:@"clientId"]     ||
        [key isEqualToString:@"did"]            || [key isEqualToString:@"DID"]          ||
        [key hasPrefix:@"sp_device_"]           || [key hasPrefix:@"sdk_device_"]) {
        IC_LOG(@"NSUserDefaults blocked: %@", key);
        return nil;
    }
    return %orig;
}
- (NSString *)stringForKey:(NSString *)key {
    return (NSString *)[self objectForKey:key];
}
- (id)valueForKey:(NSString *)key {
    return [self objectForKey:key];
}
// Block Shopee writing device tokens to UserDefaults (survives reinstall)
- (void)setObject:(id)value forKey:(NSString *)key {
    if (!gEnabled || !gDeepHook || !key) { %orig; return; }
    NSString *bid = NSBundle.mainBundle.bundleIdentifier ?: @"";
    if (![bid containsString:@"shopee"] && ![bid containsString:@"Shopee"] &&
        ![bid containsString:@"sea."]   && ![bid containsString:@"garena"])
        { %orig; return; }
    if ([key isEqualToString:@"device_id"]      || [key isEqualToString:@"deviceId"]    ||
        [key isEqualToString:@"finger_print"]   || [key isEqualToString:@"fingerprint"] ||
        [key isEqualToString:@"install_id"]     || [key isEqualToString:@"installId"]   ||
        [key isEqualToString:@"client_id"]      || [key isEqualToString:@"clientId"]    ||
        [key isEqualToString:@"did"]            || [key isEqualToString:@"DID"]         ||
        [key hasPrefix:@"sp_device_"]           || [key hasPrefix:@"sdk_device_"]) {
        IC_LOG(@"NSUserDefaults setObject blocked: %@", key);
        return;
    }
    %orig;
}
- (void)setValue:(id)value forKey:(NSString *)key {
    [self setObject:value forKey:key];
}
%end

%end // DeepEvasion

// ---- NEW: WebSpoof — WKWebView user-agent consistency ----
// Shopee's webview sends a UA containing real iOS version + device model.
// If sysctl reports iPhone 13 / iOS 15.0 but UA says iPhone 15 / iOS 17.4,
// that cross-vector mismatch is a fingerprint signal.
// Gate: enabled + profile active. safeMode does not apply — this is ObjC only.

static NSString *build_ua(NSDictionary *prof) {
    NSString *ver = prof[@"systemVersion"] ?: @"16.7";
    NSString *verU = [ver stringByReplacingOccurrencesOfString:@"." withString:@"_"];
    return [NSString stringWithFormat:
        @"Mozilla/5.0 (iPhone; CPU iPhone OS %@ like Mac OS X) "
         "AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148", verU];
}

%group WebSpoof

%hook WKWebView
- (NSString *)customUserAgent {
    NSDictionary *prof = snapshot_profile();
    if (!gEnabled || !prof) return %orig;
    IC_LOG(@"WKWebView.customUserAgent spoofed");
    return build_ua(prof);
}
- (void)setCustomUserAgent:(NSString *)ua {
    NSDictionary *prof = snapshot_profile();
    if (!gEnabled || !prof) { %orig; return; }
    %orig(build_ua(prof));
}
%end

%end // WebSpoof

// ==================== CONSTRUCTOR ====================
//
// Hook installation matrix (read top-to-bottom for each config):
//
//   useFishhook=YES             : GOT rebind, 15 symbols, no library code patched.
//                                 IOProp/SecItemAdd/getifaddrs/dyld gate on gDeepHook.
//                                 open/access/stat/lstat/fopen/realpath gate on gHideJB.
//                                 safeMode has no effect on this path.
//
//   useFishhook=NO, safeMode=NO : MSHookFunction, 12 symbols (no dyld hooks — dyld
//                                 is not hookable via MSHook safely).
//                                 Same internal gates apply.
//
//   useFishhook=NO, safeMode=YES: no C hooks installed. ObjC groups only.
//                                 deepHook=YES has no effect without C hook path.
//
// Recommended config for Shopee evasion:
//   useFishhook=YES  deepHook=YES  safeMode=YES (safeMode is irrelevant on fishhook path)
//   Pick a profile device model whose pt_w/pt_h matches the physical device screen.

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
        NSDictionary *prof = snapshot_profile();
        compute_fake_serial([prof[@"idfv"] UTF8String]);
        pthread_once(&gBoottimeOnce, init_fake_boottime);

        if (gUseFishhook) {
            struct rebinding rebinds[] = {
                // sysctl / uname: always active when fishhook+enabled+profile
                {"sysctlbyname",                    (void *)hook_sctl,         (void **)&orig_sctl},
                {"uname",                           (void *)hook_uname,        (void **)&orig_uname},
                // JB path hide: active when gHideJB (gates inside each hook)
                {"open",                            (void *)hook_open,         (void **)&orig_open},
                {"access",                          (void *)hook_access,       (void **)&orig_access},
                {"stat",                            (void *)hook_stat,         (void **)&orig_stat},
                {"lstat",                           (void *)hook_lstat,        (void **)&orig_lstat},
                {"fopen",                           (void *)hook_fopen,        (void **)&orig_fopen},
                {"realpath",                        (void *)hook_realpath,     (void **)&orig_realpath},
                // deep spoof: active when gDeepHook (gates inside each hook)
                {"IORegistryEntryCreateCFProperty", (void *)hook_IOProp,       (void **)&orig_IOProp},
                {"SecItemCopyMatching",             (void *)hook_SecCopy,      (void **)&orig_SecCopy},
                {"SecItemAdd",                      (void *)hook_SecItemAdd,   (void **)&orig_SecItemAdd},
                {"getifaddrs",                      (void *)hook_getifaddrs,   (void **)&orig_getifaddrs},
                {"_dyld_image_count",               (void *)hook_dyld_count,      (void **)&orig_dyld_count},
                {"_dyld_get_image_name",            (void *)hook_dyld_name,       (void **)&orig_dyld_name},
                {"_dyld_get_image_header",          (void *)hook_dyld_header,     (void **)&orig_dyld_header},
                // NEW: integer sysctl, env, keychain update
                {"sysctl",                          (void *)hook_sysctl,          (void **)&orig_sysctl},
                {"getenv",                          (void *)hook_getenv,           (void **)&orig_getenv},
                {"SecItemUpdate",                   (void *)hook_SecItemUpdate,    (void **)&orig_SecItemUpdate},
            };
            rebind_symbols(rebinds, sizeof(rebinds) / sizeof(rebinds[0]));
            IC_LOG(@"fishhook: 21 symbols installed for %@", bid);
        } else if (!gSafeMode) {
            // MSHookFunction: patches library code directly.
            // No dyld hooks here — dyld is not safely hookable via MSHook.
            MSHookFunction((void *)sysctlbyname,                    (void *)hook_sctl,        (void **)&orig_sctl);
            MSHookFunction((void *)uname,                           (void *)hook_uname,       (void **)&orig_uname);
            MSHookFunction((void *)open,                            (void *)hook_open,        (void **)&orig_open);
            MSHookFunction((void *)access,                          (void *)hook_access,      (void **)&orig_access);
            MSHookFunction((void *)stat,                            (void *)hook_stat,        (void **)&orig_stat);
            MSHookFunction((void *)lstat,                           (void *)hook_lstat,       (void **)&orig_lstat);
            MSHookFunction((void *)fopen,                           (void *)hook_fopen,       (void **)&orig_fopen);
            MSHookFunction((void *)realpath,                        (void *)hook_realpath,    (void **)&orig_realpath);
            MSHookFunction((void *)IORegistryEntryCreateCFProperty, (void *)hook_IOProp,      (void **)&orig_IOProp);
            MSHookFunction((void *)SecItemCopyMatching,             (void *)hook_SecCopy,     (void **)&orig_SecCopy);
            MSHookFunction((void *)SecItemAdd,                      (void *)hook_SecItemAdd,  (void **)&orig_SecItemAdd);
            MSHookFunction((void *)getifaddrs,                      (void *)hook_getifaddrs,   (void **)&orig_getifaddrs);
            MSHookFunction((void *)sysctl,                          (void *)hook_sysctl,       (void **)&orig_sysctl);
            MSHookFunction((void *)getenv,                          (void *)hook_getenv,        (void **)&orig_getenv);
            MSHookFunction((void *)SecItemUpdate,                   (void *)hook_SecItemUpdate, (void **)&orig_SecItemUpdate);
            IC_LOG(@"MSHookFunction: 15 symbols installed for %@", bid);
        }

        %init(DeviceSpoof);
        %init(CarrierSpoof);
        %init(EnvSpoof);
        %init(PasteboardSpoof);
        if (gDeepHook) %init(DeepEvasion);

        // WebKit may be lazy-loaded; dlopen ensures the class exists before hooking
        dlopen("/System/Library/Frameworks/WebKit.framework/WebKit", RTLD_LAZY | RTLD_NOLOAD);
        %init(WebSpoof);
    }

    if (gHideJB)
        %init(JBHider);
}
