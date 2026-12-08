// lang: Logos/ObjC++, file: Tweak.xm, target: iOS 14-17 arm64 Rootless/Rootful
// v3 — 2 toggles (enabled + hideJB), seed-based identity, fishhook only
// Seed = IDFV UUID stored in prefs. Serial + MAC derived from seed.
// No profile system. No app assignments. Applies to all UIKit processes.
// When enabled: device appears completely fresh to Shopee's fraud system.

#import <substrate.h>
#import <UIKit/UIKit.h>
#import <AdSupport/ASIdentifierManager.h>
#import <Security/Security.h>
#import <IOKit/IOKitLib.h>
#include "fishhook.h"
#include <os/log.h>
#include <pthread.h>
#include <sys/sysctl.h>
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
#include <dirent.h>
#include <crt_externs.h>
#include <spawn.h>
#include <dlfcn.h>
// RTLD_* guards — Theos Ubuntu CI runner's iPhoneOS SDK cross-compile headers
// do not export these from dlfcn.h. Darwin values match iOS arm64 ABI exactly.
#ifndef RTLD_LAZY
#  define RTLD_LAZY   0x1
#endif
#ifndef RTLD_NOW
#  define RTLD_NOW    0x2
#endif
#ifndef RTLD_NOLOAD
#  define RTLD_NOLOAD 0x10
#endif
#import <CoreTelephony/CTTelephonyNetworkInfo.h>

// ==================== CONFIG ====================
#define PREFS_ROOTFUL  @"/var/mobile/Library/Preferences/com.noob.iclean.plist"
#define PREFS_ROOTLESS @"/var/jb/var/mobile/Library/Preferences/com.noob.iclean.plist"
#define NOTIF_RELOAD   "com.noob.iclean.reload"

// ==================== STATE ====================
static pthread_mutex_t gLock       = PTHREAD_MUTEX_INITIALIZER;
static BOOL            gEnabled    = NO;
static BOOL            gHideJB     = NO;
static BOOL            gDebugLog   = NO;
static BOOL            gLoadingCfg = NO;

// Seed: single UUID → IDFV shown to apps, serial + MAC derived from it
static char   gSeedStr[37] = {0};
static NSUUID *gSeedUUID   = nil;
static char   gSerial[13]  = {0};

#define IC_LOG(fmt, ...) do { \
    if (gDebugLog) { \
        NSString *_m = [NSString stringWithFormat:fmt, ##__VA_ARGS__]; \
        os_log_with_type(OS_LOG_DEFAULT, OS_LOG_TYPE_ERROR, "[iClean] %{public}@", _m); \
    } \
} while(0)

// ==================== GENERATORS ====================

static void derive_serial(void) {
    static const char b34[] = "ABCDEFGHJKLMNPQRSTVWXYZ0123456789";
    uint8_t bytes[16] = {0};
    int b = 0; const char *p = gSeedStr;
    while (*p && b < 16) {
        if (*p == '-') { p++; continue; }
        if (!p[1]) break;
        char hex[3] = {p[0], p[1], 0};
        bytes[b++] = (uint8_t)strtol(hex, NULL, 16);
        p += 2;
    }
    for (int i = 0; i < 12; i++)
        gSerial[i] = b34[bytes[i % 16] % (uint8_t)(sizeof(b34) - 1)];
    gSerial[12] = '\0';
}

static void derive_mac(uint8_t mac[6]) {
    uint8_t bytes[16] = {0};
    int b = 0; const char *p = gSeedStr;
    while (*p && b < 16) {
        if (*p == '-') { p++; continue; }
        if (!p[1]) break;
        char hex[3] = {p[0], p[1], 0};
        bytes[b++] = (uint8_t)strtol(hex, NULL, 16);
        p += 2;
    }
    mac[0] = bytes[0] & 0xFC;
    mac[1] = bytes[1]; mac[2] = bytes[2];
    mac[3] = bytes[3]; mac[4] = bytes[4]; mac[5] = bytes[5];
}

// IDFA: derived from seed by shifting each hex digit +7 mod 16.
// Different from IDFV (different UUID) but deterministic → stable per identity.
static NSUUID *idfa_from_seed(void) {
    if (!gSeedStr[0]) return nil;
    char buf[37]; memset(buf, 0, sizeof(buf));
    for (int i = 0; gSeedStr[i] && i < 36; i++) {
        char c = gSeedStr[i];
        if (c == '-') { buf[i] = '-'; continue; }
        int v;
        if      (c >= '0' && c <= '9') v = c - '0';
        else if (c >= 'a' && c <= 'f') v = c - 'a' + 10;
        else if (c >= 'A' && c <= 'F') v = c - 'A' + 10;
        else { buf[i] = c; continue; }
        v = (v + 7) % 16;
        buf[i] = v < 10 ? '0' + v : 'a' + (v - 10);
    }
    return [[NSUUID alloc] initWithUUIDString:@(buf)];
}

// Boottime: stable within session, derived from seed (consistent "recent reset")
static struct timeval gBoot     = {0, 0};
static pthread_once_t gBootOnce = PTHREAD_ONCE_INIT;
static void init_boottime(void) {
    struct timeval now; gettimeofday(&now, NULL);
    uint32_t seed = 0;
    for (int i = 0; gSeedStr[i]; i++) seed = seed * 31u + (uint8_t)gSeedStr[i];
    uint32_t day  = 1u + (seed % 3u);
    uint32_t hour = (seed >> 8) % 24u;
    uint32_t min  = (seed >> 16) % 60u;
    gBoot.tv_sec  = now.tv_sec - (time_t)(day * 86400u + hour * 3600u + min * 60u);
    gBoot.tv_usec = (suseconds_t)((seed >> 20) % 999999u);
}

// ==================== HELPERS ====================

static BOOL is_own_prefs(const char *p) { return p && strstr(p, "com.noob.iclean.plist"); }

// Shopee-family bundle check (for Keychain + UD targeting)
static BOOL is_shopee(void) {
    NSString *b = NSBundle.mainBundle.bundleIdentifier ?: @"";
    return [b containsString:@"shopee"] || [b containsString:@"Shopee"] ||
           [b containsString:@"sea."]   || [b containsString:@"garena"];
}

static int write_str(const char *s, void *oldp, size_t *oldlen) {
    size_t need = strlen(s) + 1;
    if (!oldlen) return 0;
    if (!oldp)   { *oldlen = need; return 0; }
    if (*oldlen < need) { strlcpy((char*)oldp, s, *oldlen); *oldlen = need; errno = ENOMEM; return -1; }
    memcpy(oldp, s, need); *oldlen = need; return 0;
}

// ==================== JB PATH TABLE ====================
static const char *kJBPaths[] = {
    "/Applications/Cydia.app",    "/Applications/Sileo.app",
    "/Applications/Zebra.app",    "/Applications/Installer.app",
    "/Applications/Filza.app",    "/Applications/NewTerm.app",
    "/Applications/TrollStore.app",
    "/Library/MobileSubstrate",   "/Library/MobileSubstrate/DynamicLibraries",
    "/Library/Frameworks/CydiaSubstrate.framework",
    "/Library/PreferenceLoader",  "/Library/PreferenceBundles",
    "/usr/libexec/cydia",         "/usr/bin/cycript",
    "/etc/apt",                   "/private/etc/apt",
    "/var/cache/apt",             "/var/lib/apt",
    "/private/var/lib/apt",       "/private/var/lib/cydia",
    "/private/var/stash",         "/var/lib/dpkg",
    "/var/mobile/Library/Caches/com.saurik.Cydia",
    "/usr/sbin/sshd",             "/usr/bin/sshd",
    "/etc/ssh",                   "/private/etc/ssh",
    "/usr/libexec/ssh-keysign",
    "/var/jb",                    "/var/checkra1n",
    "/var/binpack",               "/binpack",
    "/tmp/cydia.log",
    "/bin/bash",                  "/usr/bin/bash",
    "/usr/bin/python",            "/usr/bin/python3",
    "/System/Library/LaunchDaemons/com.saurik.Cydia.Startup.plist",
    NULL
};

static BOOL jb_path(const char *p) {
    if (!p || gLoadingCfg || is_own_prefs(p)) return NO;
    for (int i = 0; kJBPaths[i]; i++) {
        size_t len = strlen(kJBPaths[i]);
        if (strncmp(p, kJBPaths[i], len) == 0 && (p[len] == '\0' || p[len] == '/'))
            return YES;
    }
    if (strncmp(p, "/private/preboot/", 17) == 0)
        if (strstr(p, "jb-") || strstr(p, "procursus") ||
            strstr(p, "dopamine") || strstr(p, "palera1n")) return YES;
    return NO;
}

// ==================== DYLIB FILTER ====================
static const char *kBlockedDylibs[] = {
    "MobileSubstrate", "CydiaSubstrate", "libsubstrate",
    "ellekit", "librootsupport", "libhooker",
    "TweakInject", "libblackjack", "Substitute",
    NULL
};
static BOOL is_blocked_dylib(const char *name) {
    if (!name || !gEnabled || !gHideJB) return NO;
    for (int i = 0; kBlockedDylibs[i]; i++)
        if (strstr(name, kBlockedDylibs[i])) return YES;
    return NO;
}

// ==================== CONFIG LOAD ====================
static NSString *prefs_path(void) {
    return access("/var/jb/var/mobile/Library/Preferences", F_OK) == 0
        ? PREFS_ROOTLESS : PREFS_ROOTFUL;
}

static void load_config(void) {
    @autoreleasepool {
        gLoadingCfg = YES;
        NSDictionary *raw = [NSDictionary dictionaryWithContentsOfFile:prefs_path()];
        gLoadingCfg = NO;

        BOOL en   = [raw[@"enabled"]  boolValue];
        BOOL hjb  = [raw[@"hideJB"]   boolValue];
        BOOL dbg  = [raw[@"debugLog"] boolValue];
        NSString *seed = raw[@"seed"];

        pthread_mutex_lock(&gLock);
        gEnabled  = en;
        gHideJB   = hjb;
        gDebugLog = dbg;
        if (seed.length >= 36) {
            strlcpy(gSeedStr, seed.UTF8String, sizeof(gSeedStr));
            gSeedUUID = [[NSUUID alloc] initWithUUIDString:seed];
            derive_serial();
        }
        pthread_mutex_unlock(&gLock);

        if (gSeedStr[0]) pthread_once(&gBootOnce, init_boottime);
        IC_LOG(@"config: enabled=%d hideJB=%d seed=%s", en, hjb, gSeedStr);
    }
}

static void reload_cb(CFNotificationCenterRef c, void *o, CFStringRef n,
                      const void *obj, CFDictionaryRef i) { load_config(); }

// ==================== C HOOK VARS ====================
static int      (*orig_sctl)       (const char *, void *, size_t *, void *, size_t) = sysctlbyname;
static int      (*orig_sysctl)     (int *, u_int, void *, size_t *, void *, size_t) = NULL;
static char    *(*orig_getenv)     (const char *)                                   = NULL;
static int      (*orig_open)       (const char *, int, ...)                         = NULL;
static int      (*orig_access)     (const char *, int)                              = NULL;
static int      (*orig_stat)       (const char *, struct stat *)                    = NULL;
static int      (*orig_lstat)      (const char *, struct stat *)                    = NULL;
static FILE    *(*orig_fopen)      (const char *, const char *)                     = NULL;
static char    *(*orig_realpath)   (const char *, char *)                           = NULL;
static pid_t    (*orig_fork)       (void)                                           = NULL;
static pid_t    (*orig_vfork)      (void)                                           = NULL;
static CFTypeRef(*orig_IOProp)     (io_registry_entry_t, CFStringRef, CFAllocatorRef, IOOptionBits) = NULL;
static OSStatus (*orig_SecCopy)    (CFDictionaryRef, CFTypeRef *)                   = NULL;
static OSStatus (*orig_SecAdd)     (CFDictionaryRef, CFTypeRef *)                   = NULL;
static OSStatus (*orig_SecUpdate)  (CFDictionaryRef, CFDictionaryRef)               = NULL;
static OSStatus (*orig_SecDelete)  (CFDictionaryRef)                                = NULL;
// Process / shell / filesystem
static void    *(*orig_dlopen)    (const char *, int)                               = NULL;
static int      (*orig_system)    (const char *)                                    = NULL;
static FILE    *(*orig_popen)     (const char *, const char *)                      = NULL;
static DIR     *(*orig_opendir)   (const char *)                                    = NULL;
static pid_t    (*orig_getppid)   (void)                                            = NULL;
// MobileGestalt — private, hooked via MSHook in %ctor
typedef CFTypeRef (*MGCopyAnswerFn)(CFStringRef);
static MGCopyAnswerFn orig_MGCopyAnswer = NULL;
// posix_spawn family + fstatat
static int (*orig_posix_spawn) (pid_t *, const char *,
    const posix_spawn_file_actions_t *, const posix_spawnattr_t *,
    char *const [], char *const []) = NULL;
static int (*orig_posix_spawnp)(pid_t *, const char *,
    const posix_spawn_file_actions_t *, const posix_spawnattr_t *,
    char *const [], char *const []) = NULL;
static int (*orig_fstatat)(int, const char *, struct stat *, int) = NULL;
static int      (*orig_getifaddrs) (struct ifaddrs **)                              = NULL;
static uint32_t (*orig_dyld_count) (void)                                           = NULL;
static const char *(*orig_dyld_name)(uint32_t)                                      = NULL;
static const struct mach_header *(*orig_dyld_hdr)(uint32_t)                        = NULL;

// ==================== C HOOKS ====================

// sysctlbyname: only spoof boottime + bootargs (keep real model/RAM/CPU for consistency)
static int hook_sctl(const char *name, void *oldp, size_t *oldlen, void *newp, size_t newlen) {
    if (gEnabled && gSeedStr[0] && strcmp(name, "kern.boottime") == 0) {
        if (!oldlen) return 0;
        if (!oldp)   { *oldlen = sizeof(struct timeval); return 0; }
        if (*oldlen >= sizeof(struct timeval)) {
            pthread_once(&gBootOnce, init_boottime);
            memcpy(oldp, &gBoot, sizeof(struct timeval));
            *oldlen = sizeof(struct timeval); return 0;
        }
    }
    if (gEnabled && gHideJB && strcmp(name, "kern.bootargs") == 0)
        return write_str("", oldp, oldlen);
    return orig_sctl(name, oldp, oldlen, newp, newlen);
}

// sysctl (integer MIB): hide bootargs, hide kern.boottime
static int hook_sysctl(int *name, u_int namelen, void *oldp, size_t *oldlen, void *newp, size_t newlen) {
    if (!orig_sysctl) return EFAULT;
    if (gEnabled && namelen >= 2 && name[0] == 1) {
        if (name[1] == 21 && gHideJB) return write_str("", oldp, oldlen); // KERN_BOOTARGS
        if (name[1] == 71 && gSeedStr[0]) { // KERN_BOOTTIME
            if (!oldlen) return 0;
            if (!oldp)   { *oldlen = sizeof(struct timeval); return 0; }
            if (*oldlen >= sizeof(struct timeval)) {
                pthread_once(&gBootOnce, init_boottime);
                memcpy(oldp, &gBoot, sizeof(struct timeval));
                *oldlen = sizeof(struct timeval); return 0;
            }
        }
    }
    return orig_sysctl(name, namelen, oldp, oldlen, newp, newlen);
}

// getenv: hide DYLD injection vars
static char *hook_getenv(const char *name) {
    if (!orig_getenv) return NULL;
    if (gEnabled && gHideJB && name) {
        if (strcmp(name, "DYLD_INSERT_LIBRARIES")    == 0 ||
            strcmp(name, "DYLD_LIBRARY_PATH")        == 0 ||
            strcmp(name, "DYLD_FORCE_FLAT_NAMESPACE") == 0 ||
            strcmp(name, "_MSSafeMode")              == 0 ||
            strcmp(name, "SUBSTRATE_USE_DLOPEN")     == 0) return NULL;
    }
    return orig_getenv(name);
}

// C-level file hide
static int hook_open(const char *p, int f, ...) {
    if (gEnabled && gHideJB && jb_path(p)) { errno = ENOENT; return -1; }
    if (!orig_open) { errno = EBADF; return -1; }
    if (f & O_CREAT) { va_list a; va_start(a,f); mode_t m=(mode_t)va_arg(a,unsigned int); va_end(a); return orig_open(p,f,m); }
    return orig_open(p, f);
}
static int   hook_access  (const char *p, int m)          { if (gEnabled&&gHideJB&&jb_path(p)){errno=ENOENT;return -1;} return orig_access  ?orig_access(p,m)  :-1; }
static int   hook_stat    (const char *p, struct stat *b) { if (gEnabled&&gHideJB&&jb_path(p)){errno=ENOENT;return -1;} return orig_stat    ?orig_stat(p,b)    :-1; }
static int   hook_lstat   (const char *p, struct stat *b) { if (gEnabled&&gHideJB&&jb_path(p)){errno=ENOENT;return -1;} return orig_lstat   ?orig_lstat(p,b)  :-1; }
static FILE *hook_fopen   (const char *p, const char *m)  { if (gEnabled&&gHideJB&&jb_path(p)){errno=ENOENT;return NULL;}return orig_fopen   ?orig_fopen(p,m)  :NULL;}
static char *hook_realpath(const char *p, char *rp) {
    if (gEnabled&&gHideJB&&jb_path(p)){errno=ENOENT;return NULL;}
    char *r = orig_realpath?orig_realpath(p,rp):NULL;
    if (r&&gEnabled&&gHideJB&&jb_path(r)){if(!rp)free(r);else r[0]='\0';errno=ENOENT;return NULL;}
    return r;
}

// fork restriction: JB'd iOS allows fork, stock sandbox denies it
static pid_t hook_fork (void) { if (gEnabled&&gHideJB){errno=EPERM;return -1;} return orig_fork  ?orig_fork() :-1; }
static pid_t hook_vfork(void) { if (gEnabled&&gHideJB){errno=EPERM;return -1;} return orig_vfork ?orig_vfork():-1; }

// posix_spawn: closes the fork() bypass gap.
// fork/vfork are hooked but posix_spawn is a separate syscall path some JB
// detection SDKs use to spawn shell commands or test binary execution.
static BOOL should_block_spawn(const char *path) {
    if (!path) return NO;
    return jb_path(path) ||
           strstr(path, "bash")  || strstr(path, "sh\0")       ||
           strstr(path, "/sh")   || strstr(path, "cycript")    ||
           strstr(path, "MobileSubstrate") || strstr(path, "ellekit") ||
           strstr(path, "substrate") || strstr(path, "cydia");
}
static int hook_posix_spawn(pid_t *pid, const char *path,
    const posix_spawn_file_actions_t *fa, const posix_spawnattr_t *attr,
    char *const argv[], char *const envp[]) {
    if (gEnabled && gHideJB && should_block_spawn(path)) {
        IC_LOG(@"posix_spawn blocked: %s", path);
        if (pid) *pid = -1; errno = EPERM; return EPERM;
    }
    return orig_posix_spawn ? orig_posix_spawn(pid, path, fa, attr, argv, envp) : EPERM;
}
static int hook_posix_spawnp(pid_t *pid, const char *file,
    const posix_spawn_file_actions_t *fa, const posix_spawnattr_t *attr,
    char *const argv[], char *const envp[]) {
    if (gEnabled && gHideJB && should_block_spawn(file)) {
        IC_LOG(@"posix_spawnp blocked: %s", file);
        if (pid) *pid = -1; errno = EPERM; return EPERM;
    }
    return orig_posix_spawnp ? orig_posix_spawnp(pid, file, fa, attr, argv, envp) : EPERM;
}

// fstatat: some SDKs use fstatat(AT_FDCWD, path, ...) instead of stat()
static int hook_fstatat(int fd, const char *path, struct stat *buf, int flag) {
    if (gEnabled && gHideJB && jb_path(path)) { errno = ENOENT; return -1; }
    return orig_fstatat ? orig_fstatat(fd, path, buf, flag) : -1;
}

// IOKit: return serial/UUID from seed
static CFTypeRef hook_IOProp(io_registry_entry_t e, CFStringRef key, CFAllocatorRef alloc, IOOptionBits opts) {
    if (gEnabled && gSeedStr[0]) {
        if (CFStringCompare(key, CFSTR("IOPlatformSerialNumber"), 0) == kCFCompareEqualTo ||
            CFStringCompare(key, CFSTR("serial-number"),          0) == kCFCompareEqualTo ||
            CFStringCompare(key, CFSTR("hw-serialno"),            0) == kCFCompareEqualTo) {
            if (gSerial[0]) return CFStringCreateWithCString(alloc?:kCFAllocatorDefault, gSerial, kCFStringEncodingUTF8);
        }
        if (CFStringCompare(key, CFSTR("IOPlatformUUID"), 0) == kCFCompareEqualTo) {
            pthread_mutex_lock(&gLock); NSUUID *u = gSeedUUID; pthread_mutex_unlock(&gLock);
            if (u) return CFStringCreateCopy(alloc?:kCFAllocatorDefault, (__bridge CFStringRef)u.UUIDString);
        }
    }
    return orig_IOProp ? orig_IOProp(e, key, alloc, opts) : NULL;
}

// Keychain block: prevent Shopee reading/writing device identity tokens
static BOOL shopee_kc_key(CFDictionaryRef d) {
    if (!d) return NO;
    NSString *s = (__bridge NSString *)CFDictionaryGetValue(d, kSecAttrService);
    NSString *a = (__bridge NSString *)CFDictionaryGetValue(d, kSecAttrAccount);
    return (s && ([s containsString:@"shopee"] || [s containsString:@"Shopee"] ||
                  [s containsString:@"device_id"] || [s containsString:@"fingerprint"] ||
                  [s containsString:@"client_id"]  || [s containsString:@"install_id"] ||
                  [s containsString:@"clientid"]   || [s containsString:@"installid"])) ||
           (a && ([a containsString:@"device"] || [a containsString:@"fingerprint"] ||
                  [a containsString:@"shopee"]  || [a containsString:@"Shopee"]));
}
static OSStatus hook_SecCopy  (CFDictionaryRef q, CFTypeRef *r)      { if (gEnabled&&is_shopee()&&shopee_kc_key(q)){if(r)*r=NULL;return errSecItemNotFound;} return orig_SecCopy  ?orig_SecCopy(q,r)  :errSecParam; }
static OSStatus hook_SecAdd   (CFDictionaryRef q, CFTypeRef *r)      { if (gEnabled&&is_shopee()&&shopee_kc_key(q)){if(r)*r=NULL;return errSecSuccess;}      return orig_SecAdd   ?orig_SecAdd(q,r)   :errSecParam; }
static OSStatus hook_SecUpdate(CFDictionaryRef q, CFDictionaryRef a) { if (gEnabled&&is_shopee()&&shopee_kc_key(q)){              return errSecSuccess;}      return orig_SecUpdate?orig_SecUpdate(q,a):errSecParam; }
// Block delete+recreate test: Shopee deletes old entry then tries SecItemAdd.
// Without this hook the delete succeeds, our SecItemAdd block fires, leaving no entry.
// But a stale entry might exist from before our tweak was installed — delete blocks it.
static OSStatus hook_SecDelete(CFDictionaryRef q) { if (gEnabled&&is_shopee()&&shopee_kc_key(q)){ IC_LOG(@"Keychain delete blocked"); return errSecSuccess; } return orig_SecDelete?orig_SecDelete(q):errSecParam; }

// MAC address: derived from seed — consistent per identity
static int hook_getifaddrs(struct ifaddrs **ifap) {
    int r = orig_getifaddrs ? orig_getifaddrs(ifap) : -1;
    if (r!=0||!ifap||!*ifap||!gEnabled||!gSeedStr[0]) return r;
    uint8_t mac[6]; derive_mac(mac);
    for (struct ifaddrs *ifa = *ifap; ifa; ifa = ifa->ifa_next) {
        if (!ifa->ifa_name||!ifa->ifa_addr) continue;
        if (strcmp(ifa->ifa_name,"en0")!=0&&strcmp(ifa->ifa_name,"en1")!=0) continue;
        if (ifa->ifa_addr->sa_family != AF_LINK) continue;
        struct sockaddr_dl *sdl = (struct sockaddr_dl *)ifa->ifa_addr;
        if (sdl->sdl_alen >= 6) memcpy(LLADDR(sdl), mac, 6);
    }
    return r;
}

// dyld image filter: hide substrate/ellekit from enumeration
static uint32_t real_to_filtered_idx(uint32_t fidx) {
    if (!orig_dyld_count||!orig_dyld_name) return fidx;
    uint32_t total = orig_dyld_count(), cur = 0;
    for (uint32_t i = 0; i < total; i++)
        if (!is_blocked_dylib(orig_dyld_name(i))) { if (cur==fidx) return i; cur++; }
    return fidx;
}
static uint32_t hook_dyld_count(void) {
    if (!orig_dyld_count) return 0;
    uint32_t real = orig_dyld_count();
    if (!gEnabled||!gHideJB||!orig_dyld_name) return real;
    uint32_t n = 0;
    for (uint32_t i = 0; i < real; i++) if (!is_blocked_dylib(orig_dyld_name(i))) n++;
    return n;
}
static const char           *hook_dyld_name(uint32_t i) { return orig_dyld_name?orig_dyld_name(!gEnabled||!gHideJB?i:real_to_filtered_idx(i)):NULL; }
static const struct mach_header *hook_dyld_hdr(uint32_t i) { return orig_dyld_hdr?orig_dyld_hdr(!gEnabled||!gHideJB?i:real_to_filtered_idx(i)):NULL; }

// ==================== ENVIRON PURGE ====================
// Some SDKs read environ[] directly, bypassing getenv().
// We zero the values in-place at startup before any app code runs.
static void purge_dyld_environ(void) {
    char **env = *_NSGetEnviron();
    if (!env) return;
    static const char *kBadPrefixes[] = {
        "DYLD_INSERT_LIBRARIES=", "DYLD_LIBRARY_PATH=",
        "DYLD_FORCE_FLAT_NAMESPACE=", "_MSSafeMode=",
        "SUBSTRATE_USE_DLOPEN=", NULL
    };
    for (int i = 0; env[i]; i++) {
        for (int j = 0; kBadPrefixes[j]; j++) {
            size_t plen = strlen(kBadPrefixes[j]);
            if (strncmp(env[i], kBadPrefixes[j], plen) == 0) {
                size_t total = strlen(env[i]);
                // zero the value portion in-place, keep "KEY=" harmless
                if (total > plen) memset(env[i] + plen, 0, total - plen);
            }
        }
    }
}

// ==================== NEW C HOOKS ====================

// dlopen: block loading JB dylibs by path
static void *hook_dlopen(const char *path, int mode) {
    if (gEnabled && gHideJB && path) {
        if (jb_path(path) ||
            strstr(path, "MobileSubstrate") || strstr(path, "ellekit") ||
            strstr(path, "librootsupport")  || strstr(path, "libhooker") ||
            strstr(path, "libblackjack")    || strstr(path, "Substitute") ||
            strstr(path, "TweakInject")) {
            IC_LOG(@"dlopen blocked: %s", path);
            return NULL;
        }
    }
    return orig_dlopen ? orig_dlopen(path, mode) : NULL;
}

// system/popen: on stock iOS the sandbox blocks these; simulate same behavior
static int   hook_system(const char *cmd)               { if (gEnabled&&gHideJB){errno=EPERM;return -1;} return orig_system?orig_system(cmd):-1; }
static FILE *hook_popen (const char *cmd, const char *t){ if (gEnabled&&gHideJB){errno=EPERM;return NULL;} return orig_popen?orig_popen(cmd,t):NULL; }

// opendir: C-level directory enumeration (bypasses NSFileManager hooks)
static DIR  *hook_opendir(const char *path) { if (gEnabled&&gHideJB&&jb_path(path)){errno=ENOENT;return NULL;} return orig_opendir?orig_opendir(path):NULL; }

// getppid: on stock iOS, app parent is launchd (pid 1). Some JBs change this.
static pid_t hook_getppid(void) { if (gEnabled&&gHideJB) return 1; return orig_getppid?orig_getppid():getppid(); }

// MGCopyAnswer: MobileGestalt private API — returns UDID, SerialNumber, etc.
// Many fraud SDKs use this directly instead of IOKit because it's simpler.
// Hook via MSHookFunction in %ctor (apps access via dlopen/dlsym, not GOT).
static CFTypeRef hook_MGCopyAnswer(CFStringRef q) {
    if (gEnabled && gSeedStr[0]) {
        if (CFStringCompare(q, CFSTR("UniqueDeviceID"),     0) == kCFCompareEqualTo ||
            CFStringCompare(q, CFSTR("UniqueDeviceIDData"), 0) == kCFCompareEqualTo) {
            IC_LOG(@"MobileGestalt UniqueDeviceID spoofed");
            return CFStringCreateWithCString(kCFAllocatorDefault, gSeedStr, kCFStringEncodingUTF8);
        }
        if (CFStringCompare(q, CFSTR("SerialNumber"), 0) == kCFCompareEqualTo && gSerial[0]) {
            IC_LOG(@"MobileGestalt SerialNumber spoofed");
            return CFStringCreateWithCString(kCFAllocatorDefault, gSerial, kCFStringEncodingUTF8);
        }
        // HardwarePlatform / ProductType leak the machine model — keep real (consistent with hardware)
        // UniqueChipID (ECID) — cannot fake without kernel access, let it pass
    }
    return orig_MGCopyAnswer ? orig_MGCopyAnswer(q) : NULL;
}

// ==================== OBJC HOOKS ====================

%group JBHider

%hook NSFileManager
- (BOOL)fileExistsAtPath:(NSString *)p                                   { if(gEnabled&&gHideJB&&jb_path(p.UTF8String))return NO; return %orig; }
- (BOOL)fileExistsAtPath:(NSString *)p isDirectory:(BOOL *)d             { if(gEnabled&&gHideJB&&jb_path(p.UTF8String))return NO; return %orig; }
- (NSDictionary *)attributesOfItemAtPath:(NSString *)p error:(NSError **)e { if(gEnabled&&gHideJB&&jb_path(p.UTF8String)){if(e)*e=nil;return nil;} return %orig; }
- (BOOL)isReadableFileAtPath:(NSString *)p                               { if(gEnabled&&gHideJB&&jb_path(p.UTF8String))return NO; return %orig; }
- (BOOL)isWritableFileAtPath:(NSString *)p                               { if(gEnabled&&gHideJB&&jb_path(p.UTF8String))return NO; return %orig; }
- (BOOL)isExecutableFileAtPath:(NSString *)p                             { if(gEnabled&&gHideJB&&jb_path(p.UTF8String))return NO; return %orig; }
// Sandbox escape write test: JB'd iOS can write to /private/, stock cannot
- (BOOL)createFileAtPath:(NSString *)p contents:(NSData *)d attributes:(NSDictionary *)a {
    if (gEnabled && gHideJB && p.length) {
        NSString *home = NSHomeDirectory();
        if (![p hasPrefix:home] && ![p hasPrefix:@"/tmp/"] && ![p hasPrefix:@"/private/tmp/"])
            return NO;
    }
    return %orig;
}
- (NSArray *)contentsOfDirectoryAtPath:(NSString *)p error:(NSError **)e {
    NSArray *items = %orig;
    if (!gEnabled||!gHideJB||!items) return items;
    return [items filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSString *n, id _) {
        return !jb_path([[p stringByAppendingPathComponent:n] UTF8String]);
    }]];
}
%end

%hook NSBundle
+ (NSBundle *)bundleWithPath:(NSString *)p  { if(gEnabled&&gHideJB&&jb_path(p.UTF8String))return nil; return %orig; }
+ (NSBundle *)bundleWithURL:(NSURL *)u      { if(gEnabled&&gHideJB&&u&&jb_path(u.fileSystemRepresentation))return nil; return %orig; }
+ (NSArray *)allBundles {
    NSArray *a = %orig;
    if(!gEnabled||!gHideJB||!a) return a;
    return [a filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSBundle *b, id _){ return !jb_path(b.bundlePath.UTF8String); }]];
}
+ (NSArray *)allFrameworks {
    NSArray *a = %orig;
    if(!gEnabled||!gHideJB||!a) return a;
    return [a filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSBundle *b, id _){ return !jb_path(b.bundlePath.UTF8String); }]];
}
%end

%hook UIApplication
- (BOOL)canOpenURL:(NSURL *)url {
    if (gEnabled && gHideJB) {
        NSString *s = url.scheme.lowercaseString;
        if ([s isEqualToString:@"cydia"]||[s isEqualToString:@"sileo"]||
            [s isEqualToString:@"zbra"] ||[s isEqualToString:@"installer"]||
            [s isEqualToString:@"filza"]||[s isEqualToString:@"dopamine"]||
            [s isEqualToString:@"trollstore"]) return NO;
    }
    return %orig;
}
%end

%end // JBHider

// Fresh device identity
%group FreshDevice

%hook UIDevice
- (NSUUID *)identifierForVendor {
    if (!gEnabled) return %orig;
    pthread_mutex_lock(&gLock); NSUUID *u = gSeedUUID; pthread_mutex_unlock(&gLock);
    return u ?: %orig;
}
%end

%hook ASIdentifierManager
// Seed-derived stable IDFA — consistent per identity, different from IDFV.
// Critical for M04: IDFA must be the same value throughout the entire checkout session.
- (NSUUID *)advertisingIdentifier {
    if (!gEnabled || !gSeedStr[0]) return %orig;
    static NSUUID *fIDFA = nil;
    static dispatch_once_t t;
    dispatch_once(&t, ^{ fIDFA = idfa_from_seed(); });
    return fIDFA ?: %orig;
}
// Return YES so Shopee treats this as a consenting new device (clean signal)
- (BOOL)isAdvertisingTrackingEnabled { return gEnabled ? YES : %orig; }
%end

%hook ATTrackingManager
+ (NSUInteger)trackingAuthorizationStatus { return gEnabled ? 3 : %orig; } // 3 = Authorized
%end

// CTTelephonyNetworkInfo — network-level carrier consistency.
// CTCarrier hooks handle per-carrier objects; this handles the top-level network info.
%hook CTTelephonyNetworkInfo
- (NSString *)currentRadioAccessTechnology {
    // LTE is the most common, least suspicious radio type
    return gEnabled ? @"CTRadioAccessTypeLTE" : %orig;
}
%end

// HTTP cookie filter — blocks Shopee writing device-identity cookies that
// survive reinstall and re-link the new session to the old device fingerprint.
%hook NSHTTPCookieStorage
- (void)setCookie:(NSHTTPCookie *)cookie {
    if (gEnabled && is_shopee() && cookie) {
        NSString *name = cookie.name.lowercaseString;
        if ([name containsString:@"device_id"]   || [name containsString:@"install_id"] ||
            [name containsString:@"fingerprint"] || [name containsString:@"client_id"]  ||
            [name containsString:@"deviceid"]    || [name containsString:@"clientid"]) {
            IC_LOG(@"Cookie blocked: %@", cookie.name);
            return;
        }
    }
    %orig;
}
- (void)deleteCookie:(NSHTTPCookie *)cookie { %orig; }
%end

// Block Shopee reading/writing device identity from UserDefaults
%hook NSUserDefaults
static BOOL shopee_ud_key(NSString *k) {
    if (!k) return NO;
    return ([k isEqualToString:@"device_id"]    || [k isEqualToString:@"deviceId"]    ||
            [k isEqualToString:@"finger_print"] || [k isEqualToString:@"fingerprint"] ||
            [k isEqualToString:@"install_id"]   || [k isEqualToString:@"installId"]   ||
            [k isEqualToString:@"client_id"]    || [k isEqualToString:@"clientId"]    ||
            [k isEqualToString:@"did"]          || [k isEqualToString:@"DID"]         ||
            [k hasPrefix:@"sp_device_"]         || [k hasPrefix:@"sdk_device_"]);
}
- (id)objectForKey:(NSString *)k     { if(gEnabled&&is_shopee()&&shopee_ud_key(k)){IC_LOG(@"UD read blocked:%@",k); return nil;} return %orig; }
- (NSString *)stringForKey:(NSString *)k { return (NSString *)[self objectForKey:k]; }
- (void)setObject:(id)v forKey:(NSString *)k { if(gEnabled&&is_shopee()&&shopee_ud_key(k)){IC_LOG(@"UD write blocked:%@",k); return;} %orig; }
- (void)setValue:(id)v forKey:(NSString *)k  { [self setObject:v forKey:k]; }
%end

// Block pasteboard fingerprinting
%hook UIPasteboard
- (NSString *)string {
    if (!gEnabled) return %orig;
    NSString *s = %orig;
    if (!s||s.length<32||s.length>128) return s;
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if (!((c>='0'&&c<='9')||(c>='a'&&c<='f')||(c>='A'&&c<='F')||c=='-'||c=='_')) return s;
    }
    return nil;
}
- (NSData *)data { if(!gEnabled)return %orig; NSData *d=%orig; return(d&&d.length<=256)?nil:d; }
%end

// NSMutableURLRequest — intercept device fingerprint headers.
// Our IDFV/IOKit hooks ensure the SDK reads spoofed values when building headers,
// so values should already be seed-derived. This is a safety net + debug layer.
static BOOL is_shopee_host(NSString *host) {
    return host && ([host containsString:@"shopee"] ||
                    [host containsString:@"shopeemobile"] ||
                    [host containsString:@"sea.com"]);
}
%hook NSMutableURLRequest
- (void)setValue:(NSString *)value forHTTPHeaderField:(NSString *)field {
    if (gEnabled && value && field && is_shopee_host(self.URL.host)) {
        NSString *fl = field.lowercaseString;
        if ([fl containsString:@"device-id"]   || [fl containsString:@"device_id"]   ||
            [fl containsString:@"fingerprint"] || [fl containsString:@"install-id"]  ||
            [fl containsString:@"install_id"]  || [fl containsString:@"client-id"]   ||
            [fl containsString:@"client_id"]   || [fl containsString:@"x-shopee-fp"]) {
            IC_LOG(@"[URLReq] %@: %@", field,
                value.length > 16 ? [value substringToIndex:16] : value);
            // Value is already seed-derived from our IDFV hook — pass through
        }
    }
    %orig(value, field);
}
// Block adding device-id as additional headers at session config level
- (void)setAllHTTPHeaderFields:(NSDictionary<NSString *, NSString *> *)headers {
    if (gEnabled && headers && is_shopee_host(self.URL.host)) {
        NSMutableDictionary *filtered = [headers mutableCopy];
        for (NSString *k in headers) {
            NSString *kl = k.lowercaseString;
            if ([kl containsString:@"device-id"] || [kl containsString:@"install-id"])
                IC_LOG(@"[URLReq setAll] %@: %@", k, headers[k]);
        }
        %orig(filtered);
        return;
    }
    %orig(headers);
}
%end

// NSURLSessionConfiguration — log device headers injected at session level
%hook NSURLSessionConfiguration
- (NSDictionary<NSString *, NSString *> *)HTTPAdditionalHeaders {
    NSDictionary *h = %orig;
    if (gEnabled && gDebugLog && h) {
        for (NSString *k in h) {
            NSString *kl = k.lowercaseString;
            if ([kl containsString:@"device"] || [kl containsString:@"fingerprint"])
                IC_LOG(@"[SessionCfg] %@: %@", k, h[k]);
        }
    }
    return h;
}
%end

// Filter DYLD vars from environment dict
%hook NSProcessInfo
- (NSDictionary *)environment {
    NSDictionary *e = %orig;
    if (!gEnabled||!gHideJB) return e;
    NSMutableDictionary *f = [e mutableCopy];
    [f removeObjectForKey:@"DYLD_INSERT_LIBRARIES"];
    [f removeObjectForKey:@"DYLD_LIBRARY_PATH"];
    [f removeObjectForKey:@"_MSSafeMode"];
    return [f copy];
}
%end

%end // FreshDevice

// ==================== CONSTRUCTOR ====================
%ctor {
    NSString *bid = NSBundle.mainBundle.bundleIdentifier;
    if (!bid.length ||
        [bid isEqualToString:@"com.noob.iclean"] ||
        [bid isEqualToString:@"com.apple.springboard"]) return;

    @autoreleasepool { load_config(); }

    CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(), NULL, reload_cb,
        CFSTR(NOTIF_RELOAD), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);

    if (!gEnabled && !gHideJB) return;

    // Step 1: purge DYLD vars from environ[] before ANY app code reads them
    // This covers SDKs that read environ[] directly instead of calling getenv()
    if (gHideJB) purge_dyld_environ();

    // Always fishhook — GOT rebind, no code patches, no checksum anomaly
    struct rebinding rb[] = {
        {"sysctlbyname",                    (void*)hook_sctl,      (void**)&orig_sctl},
        {"sysctl",                          (void*)hook_sysctl,    (void**)&orig_sysctl},
        {"getenv",                          (void*)hook_getenv,     (void**)&orig_getenv},
        {"open",                            (void*)hook_open,       (void**)&orig_open},
        {"access",                          (void*)hook_access,     (void**)&orig_access},
        {"stat",                            (void*)hook_stat,       (void**)&orig_stat},
        {"lstat",                           (void*)hook_lstat,      (void**)&orig_lstat},
        {"fopen",                           (void*)hook_fopen,      (void**)&orig_fopen},
        {"realpath",                        (void*)hook_realpath,   (void**)&orig_realpath},
        {"fork",                            (void*)hook_fork,       (void**)&orig_fork},
        {"vfork",                           (void*)hook_vfork,      (void**)&orig_vfork},
        {"IORegistryEntryCreateCFProperty", (void*)hook_IOProp,     (void**)&orig_IOProp},
        {"SecItemCopyMatching",             (void*)hook_SecCopy,    (void**)&orig_SecCopy},
        {"SecItemAdd",                      (void*)hook_SecAdd,     (void**)&orig_SecAdd},
        {"SecItemUpdate",                   (void*)hook_SecUpdate,  (void**)&orig_SecUpdate},
        {"getifaddrs",                      (void*)hook_getifaddrs, (void**)&orig_getifaddrs},
        {"_dyld_image_count",               (void*)hook_dyld_count, (void**)&orig_dyld_count},
        {"_dyld_get_image_name",            (void*)hook_dyld_name,  (void**)&orig_dyld_name},
        {"_dyld_get_image_header",          (void*)hook_dyld_hdr,    (void**)&orig_dyld_hdr},
        {"SecItemDelete",                   (void*)hook_SecDelete,   (void**)&orig_SecDelete},
        {"dlopen",                          (void*)hook_dlopen,      (void**)&orig_dlopen},
        {"system",                          (void*)hook_system,      (void**)&orig_system},
        {"popen",                           (void*)hook_popen,       (void**)&orig_popen},
        {"opendir",                         (void*)hook_opendir,     (void**)&orig_opendir},
        {"getppid",                         (void*)hook_getppid,       (void**)&orig_getppid},
        {"posix_spawn",                     (void*)hook_posix_spawn,   (void**)&orig_posix_spawn},
        {"posix_spawnp",                    (void*)hook_posix_spawnp,  (void**)&orig_posix_spawnp},
        {"fstatat",                         (void*)hook_fstatat,       (void**)&orig_fstatat},
    };
    rebind_symbols(rb, sizeof(rb)/sizeof(rb[0]));
    IC_LOG(@"fishhook: 28 symbols for %@", bid);

    // Step 3: MobileGestalt — private lib, apps access via dlopen/dlsym not GOT.
    // fishhook can't reach it; MSHookFunction patches it in libMobileGestalt itself.
    // Both rootful (/usr/lib) and rootless (/var/jb/usr/lib) paths tried.
    if (gEnabled && gSeedStr[0]) {
        const char *mg_paths[] = {
            "/usr/lib/libMobileGestalt.dylib",
            "/var/jb/usr/lib/libMobileGestalt.dylib",
            NULL
        };
        for (int i = 0; mg_paths[i]; i++) {
            void *mg = dlopen(mg_paths[i], RTLD_LAZY | RTLD_NOLOAD);
            if (!mg) mg = dlopen(mg_paths[i], RTLD_LAZY);
            if (mg) {
                void *fn = dlsym(mg, "MGCopyAnswer");
                if (fn) {
                    MSHookFunction(fn, (void*)hook_MGCopyAnswer, (void**)&orig_MGCopyAnswer);
                    IC_LOG(@"MobileGestalt hooked at %s", mg_paths[i]);
                }
                break;
            }
        }
    }

    %init(FreshDevice);
    if (gHideJB) %init(JBHider);
}
