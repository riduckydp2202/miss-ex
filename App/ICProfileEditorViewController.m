// lang: ObjC, file: ICProfileEditorViewController.m
// Edits a single profile. All fields are text; model has a quick-pick popover.
#import "ICProfileEditorViewController.h"
#import "ICPrefsManager.h"

static NSArray<NSDictionary *> *gFields;

// DeviceSpec: machine / displayName / pt_w x pt_h @scale
static NSArray<NSDictionary *> *kModels(void) {
    return @[
        @{@"m":@"iPhone9,1",  @"n":@"iPhone 7",          @"w":@"375", @"h":@"667", @"s":@"2"},
        @{@"m":@"iPhone10,1", @"n":@"iPhone 8",          @"w":@"375", @"h":@"667", @"s":@"2"},
        @{@"m":@"iPhone10,3", @"n":@"iPhone X",          @"w":@"375", @"h":@"812", @"s":@"3"},
        @{@"m":@"iPhone11,2", @"n":@"iPhone XS",         @"w":@"375", @"h":@"812", @"s":@"3"},
        @{@"m":@"iPhone11,8", @"n":@"iPhone XR",         @"w":@"414", @"h":@"896", @"s":@"2"},
        @{@"m":@"iPhone12,1", @"n":@"iPhone 11",         @"w":@"414", @"h":@"896", @"s":@"2"},
        @{@"m":@"iPhone12,3", @"n":@"iPhone 11 Pro",     @"w":@"375", @"h":@"812", @"s":@"3"},
        @{@"m":@"iPhone12,8", @"n":@"iPhone SE (2nd)",   @"w":@"375", @"h":@"667", @"s":@"2"},
        @{@"m":@"iPhone13,2", @"n":@"iPhone 12",         @"w":@"390", @"h":@"844", @"s":@"3"},
        @{@"m":@"iPhone13,3", @"n":@"iPhone 12 Pro",     @"w":@"390", @"h":@"844", @"s":@"3"},
        @{@"m":@"iPhone14,2", @"n":@"iPhone 13 Pro",     @"w":@"390", @"h":@"844", @"s":@"3"},
        @{@"m":@"iPhone14,5", @"n":@"iPhone 13",         @"w":@"390", @"h":@"844", @"s":@"3"},
        @{@"m":@"iPhone14,6", @"n":@"iPhone SE (3rd)",   @"w":@"375", @"h":@"667", @"s":@"2"},
        @{@"m":@"iPhone14,7", @"n":@"iPhone 14",         @"w":@"390", @"h":@"844", @"s":@"3"},
        @{@"m":@"iPhone15,2", @"n":@"iPhone 14 Pro",     @"w":@"393", @"h":@"852", @"s":@"3"},
        @{@"m":@"iPhone15,3", @"n":@"iPhone 14 Pro Max", @"w":@"430", @"h":@"932", @"s":@"3"},
        @{@"m":@"iPhone15,4", @"n":@"iPhone 15",         @"w":@"393", @"h":@"852", @"s":@"3"},
        @{@"m":@"iPhone15,5", @"n":@"iPhone 15 Plus",    @"w":@"430", @"h":@"932", @"s":@"3"},
        @{@"m":@"iPhone16,1", @"n":@"iPhone 15 Pro",     @"w":@"393", @"h":@"852", @"s":@"3"},
        @{@"m":@"iPhone16,2", @"n":@"iPhone 15 Pro Max", @"w":@"430", @"h":@"932", @"s":@"3"},
    ];
}

@interface ICProfileEditorViewController ()
@property (nonatomic, copy)   NSString             *profileId;
@property (nonatomic, strong) NSMutableDictionary  *profile;
@property (nonatomic, strong) NSMutableArray<UITextField *> *textFields;
@end

@implementation ICProfileEditorViewController

- (instancetype)initWithProfileId:(NSString *)pid profile:(NSMutableDictionary *)profile {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    _profileId  = pid;
    _profile    = profile;
    _textFields = [NSMutableArray array];
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = _profile[@"name"] ?: @"Profile";
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"Save"
                                         style:UIBarButtonItemStyleDone
                                        target:self action:@selector(save)];

    // {key, label, placeholder, keyboard type}
    gFields = @[
        @{@"k":@"name",          @"l":@"Profile Name",   @"p":@"My iPhone 13"},
        @{@"k":@"model",         @"l":@"Model (machine)",@"p":@"iPhone14,5",  @"picker":@YES},
        @{@"k":@"systemVersion", @"l":@"iOS Version",    @"p":@"16.7.5"},
        @{@"k":@"idfv",          @"l":@"IDFV (UUID)",    @"p":@"",            @"uuid":@YES},
        @{@"k":@"idfa",          @"l":@"IDFA (UUID)",    @"p":@"",            @"uuid":@YES},
        @{@"k":@"deviceName",    @"l":@"Device Name",    @"p":@"iPhone"},
        @{@"k":@"modelDisplay",  @"l":@"Model Display",  @"p":@"iPhone"},
        @{@"k":@"carrierName",   @"l":@"Carrier Name",   @"p":@"Viettel"},
        @{@"k":@"mcc",           @"l":@"MCC",            @"p":@"452"},
        @{@"k":@"mnc",           @"l":@"MNC",            @"p":@"01"},
        @{@"k":@"timezone",      @"l":@"Timezone",       @"p":@"Asia/Ho_Chi_Minh"},
        @{@"k":@"locale",        @"l":@"Locale",         @"p":@"vi_VN"},
        @{@"k":@"lat",           @"l":@"Latitude",       @"p":@"10.823099"},
        @{@"k":@"lon",           @"l":@"Longitude",      @"p":@"106.629664"},
    ];
    [_textFields removeAllObjects];
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    return gFields.count;
}

- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)s {
    return @"Profile Settings";
}

- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)s {
    return @"⚠ Pick a model whose screen dimensions match your physical device "
           @"to avoid resolution mismatch fingerprinting.";
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    NSDictionary *field  = gFields[ip.row];
    NSString     *key    = field[@"k"];
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1
                                                   reuseIdentifier:nil];
    cell.textLabel.text = field[@"l"];

    if ([field[@"picker"] boolValue]) {
        // model picker — tap the row
        cell.detailTextLabel.text = _profile[key] ?: field[@"p"];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }

    // text field on right
    UITextField *tf = [[UITextField alloc] initWithFrame:CGRectMake(0, 0, 200, 36)];
    tf.text               = _profile[key] ?: @"";
    tf.placeholder        = field[@"p"];
    tf.textAlignment      = NSTextAlignmentRight;
    tf.autocorrectionType = UITextAutocorrectionTypeNo;
    tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    tf.tag                = ip.row;
    [tf addTarget:self action:@selector(textChanged:) forControlEvents:UIControlEventEditingChanged];
    cell.accessoryView    = tf;

    if ([field[@"uuid"] boolValue]) {
        // UUID regen button
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
        [btn setTitle:@"⟳" forState:UIControlStateNormal];
        btn.tag = ip.row;
        [btn sizeToFit];
        [btn addTarget:self action:@selector(regenUUID:) forControlEvents:UIControlEventTouchUpInside];
        // stack: [btn] [tf]
        UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[btn, tf]];
        stack.spacing = 4;
        [stack sizeToFit];
        stack.frame = CGRectMake(0, 0, 220, 36);
        cell.accessoryView = stack;
    }

    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    while (_textFields.count <= (NSUInteger)ip.row) [_textFields addObject:(UITextField *)[NSNull null]];
    _textFields[ip.row] = tf;
    return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    NSDictionary *field = gFields[ip.row];
    if (![field[@"picker"] boolValue]) return;
    [self showModelPicker];
}

#pragma mark - Text / UUID

- (void)textChanged:(UITextField *)tf {
    NSDictionary *field = gFields[tf.tag];
    _profile[field[@"k"]] = tf.text ?: @"";
    if (tf.tag == 0) self.title = tf.text;
}

- (void)regenUUID:(UIButton *)btn {
    NSString *uuid = [[NSUUID UUID] UUIDString];
    NSDictionary *field = gFields[btn.tag];
    _profile[field[@"k"]] = uuid;
    if ((NSUInteger)btn.tag < _textFields.count) {
        id obj = _textFields[btn.tag];
        if ([obj isKindOfClass:[UITextField class]])
            ((UITextField *)obj).text = uuid;
    }
}

#pragma mark - Model picker

- (void)showModelPicker {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"Select Model"
        message:@"Pick the machine identifier. ⚠ Screen dims must match your physical device."
        preferredStyle:UIAlertControllerStyleActionSheet];

    for (NSDictionary *m in kModels()) {
        NSString *title = [NSString stringWithFormat:@"%@  (%@ — %@×%@ @%@x)",
            m[@"n"], m[@"m"], m[@"w"], m[@"h"], m[@"s"]];
        [alert addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a) {
                _profile[@"model"] = m[@"m"];
                [self.tableView reloadData];
            }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - Save

- (void)save {
    // flush any active text field
    [self.view endEditing:YES];
    for (NSDictionary *field in gFields) {
        if (!_profile[field[@"k"]]) _profile[field[@"k"]] = @"";
    }
    [[ICPrefsManager shared] setProfile:_profile forId:_profileId];
    [self.navigationController popViewControllerAnimated:YES];
}

@end
