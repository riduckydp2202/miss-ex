// ProfileManager.m
#import "ProfileManager.h"

NSDictionary<NSString *, NSArray *> *kDeviceModels;

@implementation Profile

+ (void)initialize {
    if (self != [Profile class]) return;
    kDeviceModels = @{
        @"iPhone 7"       : @[@"iPhone", @"iPhone9,3",  @"D101AP", @"15.8"],
        @"iPhone 11"      : @[@"iPhone", @"iPhone12,1", @"N104AP", @"16.7"],
        @"iPhone 12"      : @[@"iPhone", @"iPhone13,2", @"D53gAP", @"17.0"],
        @"iPhone 13"      : @[@"iPhone", @"iPhone14,5", @"D16AP",  @"17.2"],
        @"iPhone 13 Pro"  : @[@"iPhone", @"iPhone14,2", @"D63AP",  @"17.2"],
        @"iPhone 14"      : @[@"iPhone", @"iPhone15,2", @"D73AP",  @"17.2"],
        @"iPhone 14 Pro"  : @[@"iPhone", @"iPhone15,2", @"D73AP",  @"17.2"],
        @"iPhone 15"      : @[@"iPhone", @"iPhone16,1", @"D37AP",  @"17.2"],
        @"iPhone 15 Plus" : @[@"iPhone", @"iPhone16,2", @"D38AP",  @"17.2"],
    };
}

+ (instancetype)newRandom {
    Profile *p  = [Profile new];
    p.profileId = NSUUID.UUID.UUIDString;
    p.name      = @"New Profile";
    NSArray *spec     = kDeviceModels[@"iPhone 13"];
    p.modelDisplay    = spec[0];
    p.model           = spec[1];
    p.boardId         = spec[2];
    p.systemVersion   = spec[3];
    p.deviceName      = @"iPhone";
    p.carrierName     = @"";
    p.mcc = p.mnc     = @"";
    [p randomizeUUIDs];
    return p;
}

- (void)randomizeUUIDs {
    self.idfv = NSUUID.UUID.UUIDString;
    self.idfa = NSUUID.UUID.UUIDString;
}

+ (instancetype)fromDictionary:(NSDictionary *)d {
    Profile *p       = [Profile new];
    p.profileId      = d[@"profileId"]     ?: NSUUID.UUID.UUIDString;
    p.name           = d[@"name"]          ?: @"Profile";
    p.idfv           = d[@"idfv"]          ?: @"";
    p.idfa           = d[@"idfa"]          ?: @"";
    p.model          = d[@"model"]         ?: @"iPhone14,5";
    p.modelDisplay   = d[@"modelDisplay"]  ?: @"iPhone";
    p.boardId        = d[@"boardId"]       ?: @"D16AP";
    p.deviceName     = d[@"deviceName"]    ?: @"iPhone";
    p.systemVersion  = d[@"systemVersion"] ?: @"17.2";
    p.carrierName    = d[@"carrierName"]   ?: @"";
    p.mcc            = d[@"mcc"]           ?: @"";
    p.mnc            = d[@"mnc"]           ?: @"";
    return p;
}

- (NSDictionary *)toDictionary {
    return @{
        @"profileId":     self.profileId     ?: @"",
        @"name":          self.name          ?: @"",
        @"idfv":          self.idfv          ?: @"",
        @"idfa":          self.idfa          ?: @"",
        @"model":         self.model         ?: @"",
        @"modelDisplay":  self.modelDisplay  ?: @"",
        @"boardId":       self.boardId       ?: @"",
        @"deviceName":    self.deviceName    ?: @"",
        @"systemVersion": self.systemVersion ?: @"",
        @"carrierName":   self.carrierName   ?: @"",
        @"mcc":           self.mcc           ?: @"",
        @"mnc":           self.mnc           ?: @"",
    };
}

- (id)copyWithZone:(NSZone *)z {
    return [Profile fromDictionary:[self toDictionary]];
}

@end


@implementation ProfileManager {
    NSString *_path;
}

+ (instancetype)shared {
    static ProfileManager *s;
    static dispatch_once_t t;
    dispatch_once(&t, ^{ s = [ProfileManager new]; });
    return s;
}

- (instancetype)init {
    if (!(self = [super init])) return nil;
    _profiles    = [NSMutableArray array];
    _appMappings = [NSMutableDictionary dictionary];
    _path        = [self resolvePath];
    [self reload];
    return self;
}

- (NSString *)resolvePath {
    NSString *rl = @"/var/jb/var/mobile/Library/Preferences/com.noob.iclean.plist";
    NSString *rf = @"/var/mobile/Library/Preferences/com.noob.iclean.plist";
    return [NSFileManager.defaultManager fileExistsAtPath:
        @"/var/jb/var/mobile/Library/Preferences"] ? rl : rf;
}

- (void)reload {
    NSDictionary *raw = [NSDictionary dictionaryWithContentsOfFile:_path];
    _enabled      = [raw[@"enabled"]       boolValue];
    _hideJailbreak= [raw[@"hideJailbreak"] boolValue];

    [_profiles removeAllObjects];
    NSDictionary *praw = raw[@"profiles"] ?: @{};
    for (NSString *pid in praw) {
        Profile *p = [Profile fromDictionary:praw[pid]];
        p.profileId = pid;
        [_profiles addObject:p];
    }

    [_appMappings removeAllObjects];
    [_appMappings addEntriesFromDictionary:(raw[@"apps"] ?: @{})];
}

- (void)save {
    NSMutableDictionary *praw = [NSMutableDictionary dictionary];
    for (Profile *p in _profiles) praw[p.profileId] = [p toDictionary];

    NSDictionary *root = @{
        @"enabled":       @(_enabled),
        @"hideJailbreak": @(_hideJailbreak),
        @"profiles":      praw,
        @"apps":          [_appMappings copy],
    };

    NSString *dir = _path.stringByDeletingLastPathComponent;
    [NSFileManager.defaultManager createDirectoryAtPath:dir
                             withIntermediateDirectories:YES
                                              attributes:nil error:nil];
    [root writeToFile:_path atomically:YES];

    // Signal tweak to reload in every running process
    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        CFSTR("com.noob.iclean.reload"),
        NULL, NULL, YES);
}

- (nullable Profile *)profileWithId:(NSString *)pid {
    for (Profile *p in _profiles)
        if ([p.profileId isEqualToString:pid]) return p;
    return nil;
}

- (void)assignProfileId:(nullable NSString *)pid toBundleId:(NSString *)bid {
    if (pid.length) _appMappings[bid] = pid;
    else            [_appMappings removeObjectForKey:bid];
    [self save];
}

- (void)deleteProfile:(Profile *)profile {
    [_profiles removeObject:profile];
    NSArray *orphans = [_appMappings allKeysForObject:profile.profileId];
    [_appMappings removeObjectsForKeys:orphans];
    [self save];
}

- (void)addProfile:(Profile *)profile {
    [_profiles addObject:profile];
    [self save];
}

@end
