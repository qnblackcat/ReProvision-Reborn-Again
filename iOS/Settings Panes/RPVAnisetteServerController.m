#import "RPVAnisetteServerController.h"
#import "RPVRemoteAnisetteProvider.h"
#import "RPVResources.h"

@interface RPVAnisetteServerController ()
@property (nonatomic, copy) NSArray<NSDictionary<NSString *, NSString *> *> *options;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *availability;
@property (nonatomic, strong) NSURLSession *checkSession;
@property (nonatomic) NSUInteger checkGeneration;
@property (nonatomic) NSUInteger pendingChecks;
@end

@implementation RPVAnisetteServerController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.navigationItem.title = @"Anisette Server";
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
    self.options = [RPVRemoteAnisetteProvider serverOptions];

    UIRefreshControl *refresh = [[UIRefreshControl alloc] init];
    [refresh addTarget:self action:@selector(_checkServers) forControlEvents:UIControlEventValueChanged];
    self.tableView.refreshControl = refresh;

    // Size the header to its label; before iOS 11 this is not the default.
    self.tableView.estimatedSectionHeaderHeight = 36;
    self.tableView.sectionHeaderHeight = UITableViewAutomaticDimension;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self _checkServers];
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    self.checkGeneration++;
    [self.checkSession invalidateAndCancel];
    self.checkSession = nil;
    self.navigationItem.rightBarButtonItem = nil;
    [self.tableView.refreshControl endRefreshing];
}

- (void)_checkServers {
    [self.checkSession invalidateAndCancel];
    NSUInteger generation = ++self.checkGeneration;
    self.availability = [NSMutableDictionary dictionary];
    self.pendingChecks = 0;
    [self.tableView reloadData];

    NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    configuration.timeoutIntervalForRequest = 5.0;
    configuration.timeoutIntervalForResource = 5.0;
    configuration.waitsForConnectivity = NO;
    configuration.HTTPMaximumConnectionsPerHost = self.options.count;
    configuration.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    configuration.URLCache = nil;
    configuration.HTTPCookieStorage = nil;
    configuration.URLCredentialStorage = nil;
    self.checkSession = [NSURLSession sessionWithConfiguration:configuration];

    UIActivityIndicatorView *spinner;
    if (@available(iOS 13.0, *)) {
        spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    } else {
        spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleGray];
    }
    spinner.isAccessibilityElement = YES;
    spinner.accessibilityLabel = @"Checking server availability";
    [spinner startAnimating];
    // A pull to refresh already shows its own spinner.
    self.navigationItem.rightBarButtonItem = self.tableView.refreshControl.isRefreshing
        ? nil : [[UIBarButtonItem alloc] initWithCustomView:spinner];

    id storedHost = [RPVResources preferenceValueForKey:RPVAnisetteCustomServerPreferenceKey];
    NSString *customHost = [storedHost isKindOfClass:NSString.class] ? storedHost : nil;
    NSMutableDictionary *probeCache = [NSMutableDictionary dictionary];
    __weak typeof(self) weakSelf = self;
    [self.options enumerateObjectsUsingBlock:^(NSDictionary<NSString *, NSString *> *option, NSUInteger row, BOOL *stop) {
        NSString *value = option[@"value"];
        NSString *server = [value isEqualToString:RPVAnisetteCustomServerValue] ? customHost : value;
        if (server.length == 0) return;

        self.pendingChecks++;
        [RPVRemoteAnisetteProvider checkServer:server usingSession:self.checkSession probeCache:probeCache completion:^(BOOL available) {
            dispatch_async(dispatch_get_main_queue(), ^{
                RPVAnisetteServerController *controller = weakSelf;
                if (!controller || controller.checkGeneration != generation) return;

                controller.availability[value] = @(available);
                NSIndexPath *indexPath = [NSIndexPath indexPathForRow:row inSection:0];
                [controller _updateStatusForCell:[controller.tableView cellForRowAtIndexPath:indexPath] option:option];

                if (--controller.pendingChecks == 0) {
                    controller.navigationItem.rightBarButtonItem = nil;
                    [controller.tableView.refreshControl endRefreshing];
                    [controller.checkSession finishTasksAndInvalidate];
                    controller.checkSession = nil;
                }
            });
        }];
    }];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return self.showsResetAction ? 2 : 1;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return section == 0 ? self.options.count : 1;
}

// A custom header, since the grouped style's own one is tall and puts its text
// at the bottom.
- (UIView *)tableView:(UITableView *)tableView viewForHeaderInSection:(NSInteger)section {
    if (section != 0) return nil;

    UILabel *label = [[UILabel alloc] init];
    label.text = @"PULL DOWN TO REFRESH";
    label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    label.adjustsFontForContentSizeCategory = YES;
    if (@available(iOS 13.0, *)) {
        label.textColor = UIColor.secondaryLabelColor;
    } else {
        label.textColor = UIColor.grayColor;
    }
    label.translatesAutoresizingMaskIntoConstraints = NO;

    // A header view's content view takes the same side margins as the rows, on
    // every iOS version. A plain UIView did not on iOS 16.
    UITableViewHeaderFooterView *header = [[UITableViewHeaderFooterView alloc] initWithReuseIdentifier:nil];
    UIView *content = header.contentView;
    [content addSubview:label];
    [NSLayoutConstraint activateConstraints:@[
        [label.topAnchor constraintEqualToAnchor:content.topAnchor constant:10],
        [label.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-10],
        [label.leadingAnchor constraintEqualToAnchor:content.layoutMarginsGuide.leadingAnchor],
        [label.trailingAnchor constraintLessThanOrEqualToAnchor:content.layoutMarginsGuide.trailingAnchor],
    ]];
    return header;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return section == 0 ? @"• Green: the server is working.\n"
                          @"• The check can be wrong, since many things can affect it. Pick a server anyway if you know it still works.\n"
                          @"• Custom: enter your own anisette server." : nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == 1) {
        UITableViewCell *reset = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        reset.textLabel.text = @"Reset Anisette";
        reset.textLabel.textColor = UIColor.systemRedColor;
        return reset;
    }
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"AnisetteServer"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"AnisetteServer"];
        cell.textLabel.adjustsFontForContentSizeCategory = YES;
        cell.detailTextLabel.adjustsFontForContentSizeCategory = YES;
    }
    NSDictionary *option = self.options[indexPath.row];
    NSString *value = option[@"value"];
    NSString *address = [value isEqualToString:RPVAnisetteCustomServerValue] ? [RPVResources preferenceValueForKey:RPVAnisetteCustomServerPreferenceKey] : value;
    // Line the address up with the name, which sits after the status dot.
    NSMutableParagraphStyle *paragraph = [[NSMutableParagraphStyle alloc] init];
    paragraph.firstLineHeadIndent = [@"●  " sizeWithAttributes:@{NSFontAttributeName: [UIFont systemFontOfSize:10]}].width;
    paragraph.lineBreakMode = NSLineBreakByTruncatingTail;
    cell.detailTextLabel.attributedText = address ? [[NSAttributedString alloc] initWithString:address
        attributes:@{NSParagraphStyleAttributeName: paragraph}] : nil;
    [self _updateStatusForCell:cell option:option];
    return cell;
}

- (void)_updateStatusForCell:(UITableViewCell *)cell option:(NSDictionary<NSString *, NSString *> *)option {
    if (!cell) return;

    NSString *value = option[@"value"];
    NSString *name = option[@"name"];
    NSNumber *available = self.availability[value];
    // Reserve the dot's space while checking so the name stays in place.
    UIColor *color = UIColor.clearColor;
    if (available) {
        color = available.boolValue ? UIColor.systemGreenColor : UIColor.systemRedColor;
    }
    NSMutableAttributedString *title = [[NSMutableAttributedString alloc] initWithString:@"●  "
        attributes:@{NSForegroundColorAttributeName: color, NSFontAttributeName: [UIFont systemFontOfSize:10]}];
    [title appendAttributedString:[[NSAttributedString alloc] initWithString:name]];
    cell.textLabel.attributedText = title;
    cell.textLabel.accessibilityLabel = name;

    NSString *selection = [RPVResources preferenceValueForKey:RPVAnisetteServerPreferenceKey] ?: [RPVRemoteAnisetteProvider defaultServerValue];
    BOOL selected = [selection isEqual:value];
    cell.accessoryType = selected ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    cell.accessibilityTraits = selected ? cell.accessibilityTraits | UIAccessibilityTraitSelected
                                        : cell.accessibilityTraits & ~UIAccessibilityTraitSelected;
    cell.accessibilityValue = available ? (available.boolValue ? @"Available" : @"Unavailable") : nil;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 1) {
        [RPVRemoteAnisetteProvider resetStoredStateForCurrentServer];
        [self.navigationController popViewControllerAnimated:YES];
        return;
    }
    NSString *value = self.options[indexPath.row][@"value"];
    if ([value isEqualToString:RPVAnisetteCustomServerValue]) {
        [self _promptForCustomServer];
        return;
    }
    self.selectionHandler(self, value);
    [tableView reloadData];
}

- (void)_promptForCustomServer {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Custom Anisette Server"
                                                                   message:@"Enter the server address"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        textField.placeholder = @"ani.yourserver.com";
        textField.keyboardType = UIKeyboardTypeURL;
        textField.autocapitalizationType = UITextAutocapitalizationTypeNone;
        textField.autocorrectionType = UITextAutocorrectionTypeNo;
        textField.text = [[NSUserDefaults standardUserDefaults] stringForKey:RPVAnisetteCustomServerPreferenceKey];
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Use Server" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *host = alert.textFields.firstObject.text;
        if (![RPVRemoteAnisetteProvider selectServerValue:RPVAnisetteCustomServerValue customHost:host]) {
            UIAlertController *invalid = [UIAlertController alertControllerWithTitle:@"Invalid Address"
                                                                             message:@"Enter a server address such as ani.yourserver.com"
                                                                      preferredStyle:UIAlertControllerStyleAlert];
            [invalid addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:invalid animated:YES completion:nil];
            return;
        }
        self.selectionHandler(self, RPVAnisetteCustomServerValue);
        // Check the new address, unless the handler left this screen.
        if (self.navigationController.topViewController == self) [self _checkServers];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
