// lang: ObjC, file: ICPrefsManager.m
#import "ICPrefsManager.h"
#import <CoreFoundation/CoreFoundation.h>
#include <unistd.h>

@implementation ICPrefsManager {
    NSMutableDictionary *_prefs;
}

+ (instancetype)shared {
    static ICPrefsManager *s;
    static dispatch_once_t t;
    dispatch_once(&t, ^{ s = [[self alloc] init]; });
    return s;
}

+ (NSString *)prefsPath {
    if (access("/var/jb/var/mobile/Library/Preferences", F_OK) == 0)
        return @"/var/jb/var/mobile/Library/Preferences/com.noob.iclean.plist";
    return @"/var/mobile/Library/Preferences/com.noob.iclean.plist";
}

- (instancetype)init {
    self = [super init];
    NSDictionary *raw = [NSDictionary dictionaryWithContentsOfFile:[ICPrefsManager prefsPath]];
    _prefs = raw ? [raw mutableCopy] : [NSMutableDictionary dictionary];
    if (!_prefs[@"profiles"]) _prefs[@"profiles"] = [NSMutableDictionary dictionary];
    if (!_prefs[@"apps"])     _prefs[@"apps"]     = [NSMutableDictionary dictionary];
    return self;
}

- (NSMutableDictionary *)prefs { return _prefs; }

- (BOOL)boolForKey:(NSString *)key { return [_prefs[key] boolValue]; }

- (void)setBool:(BOOL)val forKey:(NSString *)key {
    _prefs[key] = @(val);
    [self saveAndReload];
}

- (NSMutableDictionary *)profiles {
    if (![_prefs[@"profiles"] isKindOfClass:[NSMutableDictionary class]])
        _prefs[@"profiles"] = [(_prefs[@"profiles"] ?: @{}) mutableCopy];
    return _prefs[@"profiles"];
}

- (NSMutableDictionary *)apps {
    if (![_prefs[@"apps"] isKindOfClass:[NSMutableDictionary class]])
        _prefs[@"apps"] = [(_prefs[@"apps"] ?: @{}) mutableCopy];
    return _prefs[@"apps"];
}

- (void)setProfile:(NSDictionary *)profile forId:(NSString *)pid {
    self.profiles[pid] = profile;
    [self saveAndReload];
}

- (void)deleteProfileId:(NSString *)pid {
    [self.profiles removeObjectForKey:pid];
    // remove any app → this profile mapping
    NSMutableDictionary *a = self.apps;
    NSArray *keys = [a allKeysForObject:pid];
    [a removeObjectsForKeys:keys];
    [self saveAndReload];
}

- (void)setProfileId:(NSString *)pid forApp:(NSString *)bundle {
    if (pid) self.apps[bundle] = pid;
    else     [self.apps removeObjectForKey:bundle];
    [self saveAndReload];
}

- (void)removeApp:(NSString *)bundle {
    [self.apps removeObjectForKey:bundle];
    [self saveAndReload];
}

- (void)saveAndReload {
    NSString *path = [ICPrefsManager prefsPath];
    // ensure directory exists
    [[NSFileManager defaultManager] createDirectoryAtPath:path.stringByDeletingLastPathComponent
                              withIntermediateDirectories:YES attributes:nil error:nil];
    [_prefs writeToFile:path atomically:YES];
    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        CFSTR("com.noob.iclean.reload"),
        NULL, NULL, TRUE);
}

@end
