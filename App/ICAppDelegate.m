// lang: ObjC, file: ICAppDelegate.m
#import "ICAppDelegate.h"
#import "ICSimpleViewController.h"

@implementation ICAppDelegate

- (BOOL)application:(UIApplication *)app
    didFinishLaunchingWithOptions:(NSDictionary *)opts {

    self.window = [[UIWindow alloc]
        initWithFrame:UIScreen.mainScreen.bounds];
    self.window.backgroundColor = UIColor.systemBackgroundColor;

    ICSimpleViewController *root = [[ICSimpleViewController alloc]
        initWithStyle:UITableViewStyleInsetGrouped];
    UINavigationController *nav = [[UINavigationController alloc]
        initWithRootViewController:root];
    nav.navigationBar.prefersLargeTitles = YES;

    self.window.rootViewController = nav;
    [self.window makeKeyAndVisible];
    return YES;
}

@end
