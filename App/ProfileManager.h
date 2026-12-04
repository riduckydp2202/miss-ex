// ProfileManager.h
#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN

// spec: @[ modelDisplay, hw.machine, hw.model, defaultiOSVer ]
extern NSDictionary<NSString *, NSArray *> *kDeviceModels;

@interface Profile : NSObject <NSCopying>
@property (copy) NSString *profileId;
@property (copy) NSString *name;
@property (copy) NSString *idfv;
@property (copy) NSString *idfa;
@property (copy) NSString *model;          // hw.machine
@property (copy) NSString *modelDisplay;   // UIDevice.model
@property (copy) NSString *boardId;        // hw.model
@property (copy) NSString *deviceName;
@property (copy) NSString *systemVersion;
@property (copy) NSString *carrierName;
@property (copy) NSString *mcc;
@property (copy) NSString *mnc;

+ (instancetype)newRandom;
+ (instancetype)fromDictionary:(NSDictionary *)d;
- (NSDictionary *)toDictionary;
- (void)randomizeUUIDs;
@end

@interface ProfileManager : NSObject
+ (instancetype)shared;
@property (strong) NSMutableArray<Profile *>                     *profiles;
@property (strong) NSMutableDictionary<NSString *, NSString *>  *appMappings;
@property BOOL enabled;
@property BOOL hideJailbreak;
- (void)save;
- (void)reload;
- (nullable Profile *)profileWithId:(NSString *)pid;
- (void)assignProfileId:(nullable NSString *)pid toBundleId:(NSString *)bid;
- (void)deleteProfile:(Profile *)p;
- (void)addProfile:(Profile *)p;
@end

NS_ASSUME_NONNULL_END
