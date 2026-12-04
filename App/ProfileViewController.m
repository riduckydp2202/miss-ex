// ProfileViewController.m
#import "ProfileViewController.h"

typedef NS_ENUM(NSInteger, PVSec) {
    PVSecMeta=0, PVSecIds, PVSecDevice, PVSecCarrier, PVSecActions, PVSecCnt
};

@implementation ProfileViewController {
    Profile  *_p;
    // tag = section*10+row -> field value
    NSMutableDictionary<NSNumber *, UITextField *> *_fields;
}

- (instancetype)initWithProfile:(Profile *)p {
    if (!(self=[super initWithStyle:UITableViewStyleInsetGrouped])) return nil;
    _p = p;
    _fields = [NSMutableDictionary dictionary];
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Profile";
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemSave
                                                      target:self action:@selector(save)];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return PVSecCnt; }

- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)s {
    return (@[@"Profile", @"Identifiers", @"Device", @"Carrier", @"Actions"])[s];
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    return (NSInteger[]){1,2,3,3,2}[s];
}

// (label, value, placeholder) for each cell
static NSDictionary *cell_spec(NSInteger s, NSInteger r, Profile *p) {
    if (s==0) return @{@"l":@"Name",    @"v":p.name?:@"",          @"ph":@"Profile name"};
    if (s==1) return r==0 ? @{@"l":@"IDFV",    @"v":p.idfv?:@"",    @"ph":@"UUID"}
                           : @{@"l":@"IDFA",    @"v":p.idfa?:@"",    @"ph":@"UUID"};
    if (s==2) return (NSDictionary *[]){
        @{@"l":@"Model",    @"v":p.model?:@"",         @"ph":@"iPhone14,5"},
        @{@"l":@"iOS",      @"v":p.systemVersion?:@"", @"ph":@"17.2"},
        @{@"l":@"DevName",  @"v":p.deviceName?:@"",    @"ph":@"iPhone"},
    }[r];
    if (s==3) return (NSDictionary *[]){
        @{@"l":@"Carrier",  @"v":p.carrierName?:@"",   @"ph":@"Verizon"},
        @{@"l":@"MCC",      @"v":p.mcc?:@"",           @"ph":@"311"},
        @{@"l":@"MNC",      @"v":p.mnc?:@"",           @"ph":@"480"},
    }[r];
    return @{};
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    if (ip.section == PVSecActions) {
        UITableViewCell *c = [[UITableViewCell alloc]
            initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        c.textLabel.textAlignment = NSTextAlignmentCenter;
        c.textLabel.textColor     = tv.tintColor;
        c.textLabel.text = ip.row==0 ? @"Randomize IDFV & IDFA" : @"Apply Device Preset…";
        return c;
    }

    NSDictionary *spec = cell_spec(ip.section, ip.row, _p);
    UITableViewCell *c = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    c.textLabel.text     = spec[@"l"];
    c.selectionStyle     = UITableViewCellSelectionStyleNone;

    CGFloat W = tv.bounds.size.width;
    UITextField *tf = [[UITextField alloc]
        initWithFrame:CGRectMake(100, 11, W-120, 24)];
    tf.autoresizingMask       = UIViewAutoresizingFlexibleWidth;
    tf.font                   = [UIFont systemFontOfSize:15];
    tf.autocorrectionType     = UITextAutocorrectionTypeNo;
    tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    tf.returnKeyType          = UIReturnKeyDone;
    tf.placeholder            = spec[@"ph"];
    tf.text                   = spec[@"v"];

    NSInteger tag = ip.section*10 + ip.row;
    tf.tag = tag;
    _fields[@(tag)] = tf;
    [c.contentView addSubview:tf];
    return c;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    if (ip.section != PVSecActions) return;
    if (ip.row == 0) { [self collectFields]; [_p randomizeUUIDs]; [tv reloadSections:[NSIndexSet indexSetWithIndex:PVSecIds] withRowAnimation:UITableViewRowAnimationAutomatic]; }
    else             { [self showPresets]; }
}

- (void)collectFields {
    void(^set)(NSInteger,NSInteger,NSString*) = ^(NSInteger s, NSInteger r, NSString *v){
        UITextField *tf = self->_fields[@(s*10+r)];
        if (!tf) return;
        switch(s){
            case 0: self->_p.name = v; break;
            case 1: r==0 ? (self->_p.idfv=v) : (self->_p.idfa=v); break;
            case 2: (r==0)?(self->_p.model=v):(r==1)?(self->_p.systemVersion=v):(self->_p.deviceName=v); break;
            case 3: (r==0)?(self->_p.carrierName=v):(r==1)?(self->_p.mcc=v):(self->_p.mnc=v); break;
        }
    };
    [_fields enumerateKeysAndObjectsUsingBlock:^(NSNumber *k, UITextField *tf, BOOL *stop){
        set(k.integerValue/10, k.integerValue%10, tf.text?:@"");
    }];
}

- (void)save {
    [self collectFields];
    [ProfileManager.shared save];
    [self.navigationController popViewControllerAnimated:YES];
}

- (void)showPresets {
    UIAlertController *s = [UIAlertController alertControllerWithTitle:@"Preset"
        message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSString *name in kDeviceModels) {
        NSArray *spec = kDeviceModels[name];
        [s addAction:[UIAlertAction actionWithTitle:name style:UIAlertActionStyleDefault handler:^(id a){
            self->_p.name           = name;
            self->_p.modelDisplay   = spec[0];
            self->_p.model          = spec[1];
            self->_p.boardId        = spec[2];
            self->_p.systemVersion  = spec[3];
            [self collectFields];
            [self.tableView reloadData];
        }]];
    }
    [s addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:s animated:YES completion:nil];
}

@end
