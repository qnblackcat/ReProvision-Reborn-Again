//
//  RPVAccountViewController.m
//  iOS
//
//  Created by Matt Clarke on 07/03/2018.
//  Copyright © 2018 Matt Clarke. All rights reserved.
//

#import "RPVAccountViewController.h"
#import "../Settings Panes/RPVAnisetteServerController.h"
#import "RPVAccount2FAViewController.h"
#import "RPVAccountTeamIDViewController.h"
#import "RPVAccountFinalController.h"
#import "RPVAccountChecker.h"
#import "EEAppleServices.h"
#import "RPVRemoteAnisetteProvider.h"
#import "RPVLoginImpl.h"

@interface RPVAccountViewController ()

@property (nonatomic, strong) NSArray *_interimTeamIDArray;
@property (nonatomic, strong) NSURLCredential *credentials;
@property (nonatomic, strong) UIButton *anisetteServerButton;
@property (nonatomic, strong) UISwitch *debugSwitch;
@property (nonatomic, strong) UIButton *shareLogButton;
@property (nonatomic, strong) UIButton *clearLogButton;
@property (nonatomic, strong) UIStackView *logActionsRow;
@property (nonatomic) BOOL checkingServers;
@property (nonatomic) BOOL noServerAlertPending;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *serverResults;
@end

@implementation RPVAccountViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    // Do any additional setup after loading the view.
    
    self.confirmButtonItem.enabled = NO;
    [self.passwordTextField addTarget:self action:@selector(textFieldDidChange:) forControlEvents:UIControlEventEditingChanged];
    [self.emailTextField addTarget:self action:@selector(textFieldDidChange:) forControlEvents:UIControlEventEditingChanged];
    
    // Handle colour
    
    if (@available(iOS 13.0, *)) {
        self.view.backgroundColor = [UIColor systemBackgroundColor];
        self.titleLabel.textColor = [UIColor labelColor];
        self.subtitleLabel.textColor = [UIColor labelColor];
        self.emailTextField.textColor = [UIColor labelColor];
        self.passwordTextField.textColor = [UIColor labelColor];
        self.emailTextField.attributedPlaceholder = [[NSAttributedString alloc] initWithString:self.emailTextField.placeholder ?: @""
                                                                                       attributes:@{ NSForegroundColorAttributeName: [UIColor tertiaryLabelColor] }];
        self.passwordTextField.attributedPlaceholder = [[NSAttributedString alloc] initWithString:self.passwordTextField.placeholder ?: @""
                                                                                          attributes:@{ NSForegroundColorAttributeName: [UIColor tertiaryLabelColor] }];

        for (UIView *subview in self.view.subviews) {
            if ([subview isKindOfClass:[UILabel class]] &&
                [((UILabel *)subview).text isEqualToString:@"Your details are only sent to Apple"]) {
                ((UILabel *)subview).textColor = [UIColor secondaryLabelColor];
            }
        }
    } else {
        self.view.backgroundColor = [UIColor whiteColor];
        self.titleLabel.textColor = [UIColor blackColor];
        self.subtitleLabel.textColor = [UIColor blackColor];
    }

    [self _addBottomControls];

    // Tapping outside the text fields dismisses the keyboard, so the controls
    // underneath it (e.g. the anisette server button) stay reachable.
    UITapGestureRecognizer *dismissTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(_dismissKeyboard)];
    dismissTap.cancelsTouchesInView = NO;
    [self.view addGestureRecognizer:dismissTap];

    [self _autoSelectAnisetteServerIfNeeded];
}

- (void)_dismissKeyboard {
    [self.view endEditing:YES];
}

#pragma mark - Bottom controls

// Server selection is offered on iOS 15 and newer.
- (BOOL)_usesRemoteAnisette {
    return [RPVRemoteAnisetteProvider supportsServerSelection];
}

// Bottom controls: the anisette server button (a failing server can block
// sign-in before the user reaches Settings) and the debug log switch.
- (void)_addBottomControls {
    NSMutableArray *rows = [NSMutableArray array];

    if ([self _usesRemoteAnisette]) {
        // A tinted pill, so the server choice stands out from the plain links below it.
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        button.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
        button.titleLabel.adjustsFontSizeToFitWidth = YES;
        button.titleLabel.minimumScaleFactor = 0.7;
        button.backgroundColor = [self.view.tintColor colorWithAlphaComponent:0.14];
        button.layer.cornerRadius = 12;
        button.clipsToBounds = YES;
        button.contentEdgeInsets = UIEdgeInsetsMake(10, 20, 10, 20);
        [button addTarget:self action:@selector(_didTapAnisetteServerButton:) forControlEvents:UIControlEventTouchUpInside];
        self.anisetteServerButton = button;
        [rows addObject:button];
    }

    UILabel *label = [UILabel new];
    label.text = @"Debug log";
    label.font = [UIFont systemFontOfSize:15];
    if (@available(iOS 13.0, *)) {
        label.textColor = [UIColor secondaryLabelColor];
    } else {
        label.textColor = [UIColor grayColor];
    }

    UISwitch *debugSwitch = [UISwitch new];
    debugSwitch.on = [RPVLoginImpl diagnosticsEnabled];
    [debugSwitch addTarget:self action:@selector(_didToggleDebugSwitch:) forControlEvents:UIControlEventValueChanged];
    self.debugSwitch = debugSwitch;

    UIButton *share = [UIButton buttonWithType:UIButtonTypeSystem];
    [share setTitle:@"Share log" forState:UIControlStateNormal];
    share.titleLabel.font = [UIFont systemFontOfSize:15];
    [share addTarget:self action:@selector(_didTapShareLogButton:) forControlEvents:UIControlEventTouchUpInside];
    self.shareLogButton = share;

    UIButton *clear = [UIButton buttonWithType:UIButtonTypeSystem];
    [clear setTitle:@"Clear log" forState:UIControlStateNormal];
    clear.titleLabel.font = [UIFont systemFontOfSize:15];
    [clear addTarget:self action:@selector(_didTapClearLogButton:) forControlEvents:UIControlEventTouchUpInside];
    self.clearLogButton = clear;

    // The switch has its own row; Share and Clear sit below it, one per line, and
    // only show while it is on.
    UIStackView *debugRow = [[UIStackView alloc] initWithArrangedSubviews:@[label, debugSwitch]];
    debugRow.axis = UILayoutConstraintAxisHorizontal;
    debugRow.alignment = UIStackViewAlignmentCenter;
    debugRow.spacing = 10;
    [rows addObject:debugRow];

    UIStackView *logActionsRow = [[UIStackView alloc] initWithArrangedSubviews:@[share, clear]];
    logActionsRow.axis = UILayoutConstraintAxisVertical;
    logActionsRow.alignment = UIStackViewAlignmentCenter;
    logActionsRow.spacing = 0;
    self.logActionsRow = logActionsRow;
    [rows addObject:logActionsRow];

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:rows];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 8;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:stack];

    // Sit directly above the storyboard's Privacy Policy button.
    UIView *anchor = nil;
    for (UIView *subview in self.view.subviews) {
        if ([subview isKindOfClass:[UIButton class]]) {
            NSString *title = [(UIButton *)subview titleForState:UIControlStateNormal];
            if ([title isEqualToString:@"Privacy Policy"]) {
                anchor = subview;
                break;
            }
        }
    }

    NSMutableArray *constraints = [NSMutableArray arrayWithArray:@[
        [stack.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [stack.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.view.leadingAnchor constant:16],
        [stack.trailingAnchor constraintLessThanOrEqualToAnchor:self.view.trailingAnchor constant:-16],
    ]];
    if (anchor) {
        [constraints addObject:[stack.bottomAnchor constraintEqualToAnchor:anchor.topAnchor constant:-4]];
    } else if (@available(iOS 11.0, *)) {
        [constraints addObject:[stack.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-48]];
    } else {
        [constraints addObject:[stack.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor constant:-48]];
    }
    [NSLayoutConstraint activateConstraints:constraints];

    [self _updateAnisetteServerButtonTitle];
    [self _updateShareLogButton];
}

#pragma mark - Debug log

- (void)_updateShareLogButton {
    self.logActionsRow.hidden = !self.debugSwitch.on;
}

- (void)_didToggleDebugSwitch:(UISwitch *)sender {
    [self.view endEditing:YES];
    [RPVLoginImpl setDiagnosticsEnabled:sender.on];
    [self _updateShareLogButton];
}

- (void)_didTapClearLogButton:(UIButton *)sender {
    [self.view endEditing:YES];
    [RPVLoginImpl clearDiagnosticsLog];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Log Cleared"
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)_didTapShareLogButton:(UIButton *)sender {
    [self.view endEditing:YES];
    NSString *path = [RPVLoginImpl diagnosticsLogPath];
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"No Log Yet"
                                                                       message:@"Turn on Debug log, try to sign in or re-sign, then share the log"
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }

    UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[[NSURL fileURLWithPath:path]]
                                                                        applicationActivities:nil];
    // iPad presents the share sheet as a popover.
    share.popoverPresentationController.sourceView = sender;
    share.popoverPresentationController.sourceRect = sender.bounds;
    [self presentViewController:share animated:YES completion:nil];
}

#pragma mark - Anisette server

- (void)_updateAnisetteServerButtonTitle {
    if (!self.anisetteServerButton) return;
    NSString *name = self.checkingServers ? @"Checking\u2026" : [RPVRemoteAnisetteProvider currentServerTitle];
    NSString *title = [NSString stringWithFormat:@"Anisette Server: %@  \u203A", name];
    [self.anisetteServerButton setTitle:title forState:UIControlStateNormal];
}

- (BOOL)_hasChosenAnisetteServer {
    return [[NSUserDefaults standardUserDefaults] objectForKey:RPVAnisetteServerPreferenceKey] != nil;
}

// Before any server has been chosen, take the first one in the list that passes
// the check. Sign-in waits for it, for 10 seconds at most.
- (void)_autoSelectAnisetteServerIfNeeded {
    if (![self _usesRemoteAnisette] || [self _hasChosenAnisetteServer]) return;

    self.checkingServers = YES;
    self.serverResults = [NSMutableDictionary dictionary];
    [self _updateAnisetteServerButtonTitle];

    NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    configuration.timeoutIntervalForRequest = 5.0;
    configuration.timeoutIntervalForResource = 5.0;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration];
    NSMutableDictionary *probeCache = [NSMutableDictionary dictionary];
    __weak typeof(self) weakSelf = self;
    for (NSDictionary<NSString *, NSString *> *option in [RPVRemoteAnisetteProvider serverOptions]) {
        NSString *value = option[@"value"];
        if ([value isEqualToString:RPVAnisetteCustomServerValue]) continue;
        [RPVRemoteAnisetteProvider checkServer:value usingSession:session probeCache:probeCache completion:^(BOOL available) {
            dispatch_async(dispatch_get_main_queue(), ^{
                weakSelf.serverResults[value] = @(available);
                [weakSelf _finishServerCheckTimedOut:NO];
            });
        }];
    }
    [session finishTasksAndInvalidate];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf _finishServerCheckTimedOut:YES];
    });
}

- (void)_finishServerCheckTimedOut:(BOOL)timedOut {
    if (!self.checkingServers) return;

    NSString *working = nil;
    for (NSDictionary<NSString *, NSString *> *option in [RPVRemoteAnisetteProvider serverOptions]) {
        NSString *value = option[@"value"];
        if ([value isEqualToString:RPVAnisetteCustomServerValue]) continue;
        NSNumber *result = self.serverResults[value];
        // List order wins, so wait for the servers above before moving down.
        if (!result && !timedOut) return;
        if (result.boolValue) {
            working = value;
            break;
        }
    }

    BOOL chosen = [self _hasChosenAnisetteServer];
    if (working && !chosen) {
        [RPVRemoteAnisetteProvider selectServerValue:working customHost:nil];
    }
    [self _endServerCheck];
    if (!working && !chosen) {
        self.noServerAlertPending = YES;
        [self _presentNoServerAlertIfNeeded];
    }
}

- (void)_endServerCheck {
    self.checkingServers = NO;
    [self _updateAnisetteServerButtonTitle];
    [self textFieldDidChange:nil];
}

- (void)_presentNoServerAlertIfNeeded {
    // Off screen (e.g. the server list is open): try again on the next appearance.
    if (!self.noServerAlertPending || !self.view.window || self.presentedViewController) return;
    self.noServerAlertPending = NO;
    if ([self _hasChosenAnisetteServer]) return;

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"No Anisette Server Available"
                                                                   message:@"No server in the list passed the check. Make sure you are connected to the internet, or choose a server yourself. The check can be wrong, so you can still try to sign in."
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Choose Server" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self _didTapAnisetteServerButton:self.anisetteServerButton];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self _presentNoServerAlertIfNeeded];
}

- (void)_didTapAnisetteServerButton:(UIButton *)sender {
    [self.view endEditing:YES];
    RPVAnisetteServerController *controller = [[RPVAnisetteServerController alloc] initWithStyle:UITableViewStyleGrouped];
    controller.showsResetAction = YES;
    controller.selectionHandler = ^(RPVAnisetteServerController *picker, NSString *value) {
        [RPVRemoteAnisetteProvider selectServerValue:value
                                          customHost:[[NSUserDefaults standardUserDefaults] stringForKey:RPVAnisetteCustomServerPreferenceKey]];
        [picker.navigationController popViewControllerAnimated:YES];
    };
    [self.navigationController pushViewController:controller animated:YES];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    
    [self.navigationController.navigationBar setBackgroundImage:[UIImage new] forBarMetrics:UIBarMetricsDefault];
    [self.navigationController.navigationBar setShadowImage:[UIImage new]];

    // A server picked by hand ends the automatic check.
    if (self.checkingServers && [self _hasChosenAnisetteServer]) {
        [self _endServerCheck];
    } else {
        [self _updateAnisetteServerButtonTitle];
    }
}

- (void)didReceiveMemoryWarning {
    [super didReceiveMemoryWarning];
    // Dispose of any resources that can be recreated.
}

- (void)present2FAViewController {
    [self performSegueWithIdentifier:@"present2FA" sender:nil];
    
    // Reset in case of a previous failure
    self.titleLabel.text = @"Apple ID";
    
    if (@available(iOS 13.0, *)) {
        self.titleLabel.textColor = [UIColor labelColor];
    } else {
        self.titleLabel.textColor = [UIColor blackColor];
    }
    
    self.subtitleLabel.text = @"Sign in with your Apple ID";
}

- (void)presentTeamIDViewControllerIfNecessaryWithTeamIDs:(NSArray*)teamids credentials:(NSURLCredential*)credential {
    self._interimTeamIDArray = teamids;
    self.credentials = credential;
    if ([teamids count] == 1) {
        [self presentFinalController];
    } else {
        [self performSegueWithIdentifier:@"presentTeamIDController" sender:nil];
    }
}

- (void)presentFinalController {
    [self performSegueWithIdentifier:@"presentFinalController" sender:nil];
}

- (IBAction)didTapConfirmButton:(id)sender {
    // Check with Apple whether this email/password combo is correct.
    //  -- from output status, handle. i.e., segue to 2FA, show incorrect, or success handler.
    
    if (self.checkingServers) return;

    // Set right bar item to a spinning wheel
    UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleGray];
    spinner.hidesWhenStopped = YES;
    if (@available(iOS 13.0, *)) {
        spinner.color = [UIColor labelColor];
    }
    [spinner startAnimating];
    
    [self.navigationItem setRightBarButtonItem:[[UIBarButtonItem alloc] initWithCustomView:spinner]];
    
    [[RPVAccountChecker sharedInstance] checkUsername:self.emailTextField.text withPassword:self.passwordTextField.text andCompletionHandler:^(NSString *failureReason, NSString *resultCode, NSArray *teamIDArray, NSURLCredential* credentials) {
       
        if (teamIDArray) {
            // Handle the Team ID array. If one element, no worries. Otherwise we need to ask the user
            // which team to use.
            
            dispatch_async(dispatch_get_main_queue(), ^{
                [self presentTeamIDViewControllerIfNecessaryWithTeamIDs:teamIDArray credentials:credentials];
            });
            
        } else if ([resultCode isEqualToString:@"appSpecificRequired"]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self present2FAViewController];
            });
        } else {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self changeUIToIncorrectStatus:failureReason];
            });
        }
        
        // Stop using a spinner.
        dispatch_async(dispatch_get_main_queue(), ^{
            [self.navigationItem setRightBarButtonItem:self.confirmButtonItem];
        });
    }];
}

- (void)changeUIToIncorrectStatus:(NSString*)statusString {
    self.titleLabel.text = @"Failure";
    self.titleLabel.textColor = [UIColor redColor];
    
    self.subtitleLabel.text = statusString != nil ? statusString : @"Unknown error";
    
    // Reset password field
    self.passwordTextField.text = @"";
    [self.passwordTextField becomeFirstResponder];
    
    // And disable button
    self.confirmButtonItem.enabled = NO;
}

////////////////////////////////////////////////////////
// UITextFieldDelegate
////////////////////////////////////////////////////////

- (void)textFieldDidChange:(id)sender {
    if (self.passwordTextField.text.length > 0 && !self.checkingServers) {
        self.confirmButtonItem.enabled = YES;
    } else {
        self.confirmButtonItem.enabled = NO;
    }
}

////////////////////////////////////////////////////////
// Segue Navigation
////////////////////////////////////////////////////////

// In a storyboard-based application, you will often want to do a little preparation before navigation
- (void)prepareForSegue:(UIStoryboardSegue *)segue sender:(id)sender {
    if ([[[segue destinationViewController] class] isEqual:[RPVAccount2FAViewController class]]) {
        
        // Setup 2FA controller with the current email address
        // TODO: 2FA support as required
        
        //RPVAccount2FAViewController *twofaController = (RPVAccount2FAViewController*)[segue destinationViewController];
        //[twofaController setupWithEmailAddress:self.emailTextField.text];
        
    } else if ([[[segue destinationViewController] class] isEqual:[RPVAccountTeamIDViewController class]]) {
        // If Team ID controller, pass through the interim team ID array.
        RPVAccountTeamIDViewController *teamidController = (RPVAccountTeamIDViewController*)[segue destinationViewController];
        
        [teamidController setupWithDataSource:self._interimTeamIDArray username:self.credentials.user andPassword:self.credentials.password];
        
    } else if ([[[segue destinationViewController] class] isEqual:[RPVAccountFinalController class]]) {
        // or if the final controller, send everything through!
        
        NSString *teamID = [[self._interimTeamIDArray firstObject] objectForKey:@"teamId"];
        NSString *username = self.credentials.user;
        NSString *password = self.credentials.password;
        
        RPVAccountFinalController *finalController = (RPVAccountFinalController*)[segue destinationViewController];
        
        [finalController setupWithUsername:username password:password andTeamID:teamID];
    }
}

@end
