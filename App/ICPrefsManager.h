#import <Foundation/Foundation.h>

@interface ICPrefsManager : NSObject
+ (instancetype)shared;
+ (NSString *)prefsPath;
- (NSMutableDictionary *)prefs;
- (BOOL)boolForKey:(NSString *)key;
- (void)setBool:(BOOL)val forKey:(NSString *)key;
- (NSMutableDictionary *)profiles;
- (NSMutableDictionary *)apps;
- (void)setProfile:(NSDictionary *)profile forId:(NSString *)pid;
- (void)deleteProfileId:(NSString *)pid;
- (void)setProfileId:(NSString *)pid forApp:(NSString *)bundle;
- (void)removeApp:(NSString *)bundle;
- (void)saveAndReload;
@end
