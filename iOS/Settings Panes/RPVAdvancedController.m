//
//  EEAdvancedController.m
//  Extender Installer
//
//  Created by Matt Clarke on 05/05/2017.
//
//

#import "RPVAdvancedController.h"
#import "RPVAnisetteServerController.h"
#import "AppDelegate.h"
#import "RPVErrors.h"
#import "RPVResources.h"
#import "RPVRemoteAnisetteProvider.h"
#import "RPVLoginImpl.h"

#include <notify.h>

@interface RPVAdvancedController () <UIGestureRecognizerDelegate>
@property (nonatomic, readwrite) int daemonNotificationToken;
@property (nonatomic, strong) PSSpecifier *backgroundSigningTestSpecifier;
@property (nonatomic, strong) PSSpecifier *anisetteServerSpecifier;
@property (nonatomic, readwrite) BOOL backgroundSigningTestInProgress;
@end

@implementation RPVAdvancedController

- (void)viewDidLoad {
    [super viewDidLoad];

    if (@available(iOS 11.0, *)) {
        self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
    }

    [[self navigationItem] setTitle:@"Advanced"];

    // Dismiss the keyboard (Custom anisette server) when tapping outside the field or dragging the list.
    self.table.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    UITapGestureRecognizer *dismissTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(_dismissKeyboard)];
    dismissTap.cancelsTouchesInView = NO;
    dismissTap.delegate = self;
    [self.table addGestureRecognizer:dismissTap];

    // Register token for daemon notifications.
    int status = notify_register_check("jp.soh.reprovision.ios/debugStartBackgroundSign", &_daemonNotificationToken);
    if (status != NOTIFY_STATUS_OK) {
        fprintf(stderr, "registration failed (%u)\n", status);
        return;
    }
}

- (void)_dismissKeyboard {
    [self.view endEditing:YES];
}

// Leave taps on the text field itself alone, so it can still gain focus.
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    return ![touch.view isKindOfClass:[UITextField class]];
}

- (id)specifiers {
    if (_specifiers == nil) {
        NSMutableArray *testingSpecs = [NSMutableArray array];

        // Create specifiers!
        [testingSpecs addObjectsFromArray:[self _signingSpecifiers]];
        [testingSpecs addObjectsFromArray:[self _anisetteSpecifiers]];
        [testingSpecs addObjectsFromArray:[self _signInLogSpecifiers]];
        [testingSpecs addObjectsFromArray:[self _errorHandlingSpecifiers]];

        _specifiers = testingSpecs;
    }

    return _specifiers;
}

- (NSArray *)_signingSpecifiers {
    NSMutableArray *array = [NSMutableArray array];

    PSSpecifier *group = [PSSpecifier groupSpecifierWithName:@"Re-signing"];
    [group setProperty:@"Set how often checks are made for if any applications are in need of re-signing." forKey:@"footerText"];
    [array addObject:group];

    NSDate *nextFireDate = [RPVResources preferenceValueForKey:@"nextFireDate"];
    NSMutableString *nextFireDateStr = [NSMutableString stringWithString:@"Next Fire Date: "];
    if (nextFireDate) {
        NSDateFormatter *dateFormatter = [[NSDateFormatter alloc] init];
        dateFormatter.dateStyle = NSDateFormatterMediumStyle;
        dateFormatter.timeStyle = NSDateFormatterMediumStyle;
        [nextFireDateStr appendString:[dateFormatter stringFromDate:nextFireDate]];
    } else {
        [nextFireDateStr appendString:@"-"];
    }
    PSSpecifier *nextFire = [PSSpecifier preferenceSpecifierNamed:nextFireDateStr target:self set:nil get:nil detail:nil cell:PSStaticTextCell edit:nil];
    [array addObject:nextFire];

    PSSpecifier *resign = [PSSpecifier preferenceSpecifierNamed:@"Re-sign in Low Power Mode" target:self set:@selector(setPreferenceValue:specifier:) get:@selector(readPreferenceValue:) detail:nil cell:PSSwitchCell edit:nil];
    [resign setProperty:@"resignInLowPowerMode" forKey:@"key"];
    [resign setProperty:@0 forKey:@"default"];

    [array addObject:resign];

    PSSpecifier *forceResign = [PSSpecifier preferenceSpecifierNamed:@"Force Re-sign" target:self set:@selector(setPreferenceValue:specifier:) get:@selector(readPreferenceValue:) detail:nil cell:PSSwitchCell edit:nil];
    [forceResign setProperty:@"forceResign" forKey:@"key"];
    [forceResign setProperty:@1 forKey:@"default"];

    [array addObject:forceResign];

    PSSpecifier *trueBgResign = [PSSpecifier preferenceSpecifierNamed:@"Wake for Background Re-sign" target:self set:@selector(setPreferenceValue:specifier:) get:@selector(readPreferenceValue:) detail:nil cell:PSSwitchCell edit:nil];
    [trueBgResign setProperty:@"trueBgResign" forKey:@"key"];
    [trueBgResign setProperty:@1 forKey:@"default"];

    [array addObject:trueBgResign];

    PSSpecifier *threshold = [PSSpecifier preferenceSpecifierNamed:@"Check Expiry Times:" target:self set:@selector(setPreferenceValue:specifier:) get:@selector(readPreferenceValue:) detail:NSClassFromString(@"PSListItemsController") cell:PSLinkListCell edit:nil];
    [threshold setProperty:@YES forKey:@"enabled"];
    [threshold setProperty:@2 forKey:@"default"];
    threshold.values = [NSArray arrayWithObjects:@1, @2, @6, @12, @24, @48, nil];
    threshold.titleDictionary = [NSDictionary dictionaryWithObjects:[NSArray arrayWithObjects:@"Every 1 Hour", @"Every 2 Hours", @"Every 6 Hours", @"Every 12 Hours", @"Every 24 Hours", @"Every Other Day", nil] forKeys:threshold.values];
    threshold.shortTitleDictionary = threshold.titleDictionary;
    [threshold setProperty:@"heartbeatTimerInterval" forKey:@"key"];
    [threshold setProperty:@"A longer time between checks uses less battery, but has more risk that applications won't be re-signed before a reboot." forKey:@"staticTextMessage"];

    [array addObject:threshold];

    return array;
}

- (NSArray *)_signInLogSpecifiers {
    NSMutableArray *array = [NSMutableArray array];

    PSSpecifier *group = [PSSpecifier groupSpecifierWithName:@"Debug Log"];
    [group setProperty:[NSString stringWithFormat:@"Records sign-in and re-sign steps (including the bundle IDs of the apps you sign) and the structure of Apple's responses, to help find errors. It never contains passwords or tokens. Turning it off deletes the log.\n\nSaved to %@", [RPVLoginImpl diagnosticsLogPath]] forKey:@"footerText"];
    [array addObject:group];

    PSSpecifier *toggle = [PSSpecifier preferenceSpecifierNamed:@"Debug Log" target:self set:@selector(setDebugLog:specifier:) get:@selector(readDebugLog:) detail:nil cell:PSSwitchCell edit:nil];
    [array addObject:toggle];

    PSSpecifier *share = [PSSpecifier preferenceSpecifierNamed:@"Share Log" target:self set:nil get:nil detail:nil cell:PSButtonCell edit:nil];
    share->action = @selector(shareSignInLog:);
    [array addObject:share];

    PSSpecifier *clear = [PSSpecifier preferenceSpecifierNamed:@"Clear Log" target:self set:nil get:nil detail:nil cell:PSButtonCell edit:nil];
    clear->action = @selector(clearSignInLog:);
    [array addObject:clear];

    return array;
}

- (id)readDebugLog:(PSSpecifier *)specifier {
    return @([RPVLoginImpl diagnosticsEnabled]);
}

- (void)setDebugLog:(id)value specifier:(PSSpecifier *)specifier {
    [RPVLoginImpl setDiagnosticsEnabled:[value boolValue]];
}

- (void)clearSignInLog:(id)sender {
    [RPVLoginImpl clearDiagnosticsLog];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Log Cleared"
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)shareSignInLog:(id)sender {
    NSString *path = [RPVLoginImpl diagnosticsLogPath];
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"No Log Yet"
                                                                       message:@"Turn on Debug Log, try to sign in or re-sign, then share the log."
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }

    UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[[NSURL fileURLWithPath:path]]
                                                                        applicationActivities:nil];
    // iPad presents the share sheet as a popover.
    share.popoverPresentationController.sourceView = self.view;
    share.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:share animated:YES completion:nil];
}

- (NSArray *)_anisetteSpecifiers {
    if (![RPVRemoteAnisetteProvider supportsServerSelection])
        return @[];

    NSMutableArray *array = [NSMutableArray array];

    PSSpecifier *group = [PSSpecifier groupSpecifierWithName:@"Anisette Server"];
    [group setProperty:@"Changing the server or resetting anisette discards the current device identity. Sign out and sign in again afterwards.\n\nThe custom server is used only when Custom is selected." forKey:@"footerText"];
    [array addObject:group];

    PSSpecifier *server = [PSSpecifier preferenceSpecifierNamed:@"Server" target:self set:@selector(setPreferenceValue:specifier:) get:@selector(readPreferenceValue:) detail:NSClassFromString(@"PSListItemsController") cell:PSLinkListCell edit:nil];
    self.anisetteServerSpecifier = server;
    [server setProperty:@YES forKey:@"enabled"];
    [server setProperty:[RPVRemoteAnisetteProvider defaultServerValue] forKey:@"default"];
    NSMutableArray *serverValues = [NSMutableArray array];
    NSMutableArray *serverTitles = [NSMutableArray array];
    for (NSDictionary *option in [RPVRemoteAnisetteProvider serverOptions]) {
        [serverValues addObject:option[@"value"]];
        [serverTitles addObject:option[@"name"]];
    }
    server.values = serverValues;
    server.titleDictionary = [NSDictionary dictionaryWithObjects:serverTitles forKeys:serverValues];
    server.shortTitleDictionary = server.titleDictionary;
    [server setProperty:RPVAnisetteServerPreferenceKey forKey:@"key"];
    [array addObject:server];

    PSSpecifier *custom = [PSSpecifier preferenceSpecifierNamed:@"Custom" target:self set:@selector(setPreferenceValue:specifier:) get:@selector(readPreferenceValue:) detail:nil cell:PSEditTextCell edit:nil];
    [custom setProperty:RPVAnisetteCustomServerPreferenceKey forKey:@"key"];
    [custom setProperty:@"ani.yourserver.com" forKey:@"placeholder"];
    [custom setProperty:@YES forKey:@"isURL"];
    [custom setProperty:@YES forKey:@"noAutoCorrect"];
    [array addObject:custom];

    PSSpecifier *reset = [PSSpecifier preferenceSpecifierNamed:@"Reset Anisette" target:self set:nil get:nil detail:nil cell:PSButtonCell edit:nil];
    reset->action = @selector(resetAnisette:);
    [array addObject:reset];

    return array;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (self.anisetteServerSpecifier && [self specifierAtIndexPath:indexPath] == self.anisetteServerSpecifier) {
        [tableView deselectRowAtIndexPath:indexPath animated:YES];
        RPVAnisetteServerController *controller = [[RPVAnisetteServerController alloc] initWithStyle:UITableViewStyleGrouped];
        PSSpecifier *specifier = self.anisetteServerSpecifier;
        controller.selectionHandler = ^(RPVAnisetteServerController *picker, NSString *value) {
            [self setPreferenceValue:value specifier:specifier];
            [self reloadSpecifier:specifier];
        };
        [self.navigationController pushViewController:controller animated:YES];
        return;
    }
    [super tableView:tableView didSelectRowAtIndexPath:indexPath];
}

- (NSArray *)_errorHandlingSpecifiers {
    NSMutableArray *array = [NSMutableArray array];

    /*PSSpecifier *group = [PSSpecifier groupSpecifierWithName:@"Error Handling"];
    [group setProperty:@"Some errors may be resolved automatically by revoking any existing certificates. This is only a temporary workaround.\n\nIt is strongly NOT recommended to use this feature if you use Extender: Reloaded on multiple devices." forKey:@"footerText"];
    [array addObject:group];
    
    PSSpecifier *resign = [PSSpecifier preferenceSpecifierNamed:@"Auto-Revoke Certificates" target:self set:@selector(setPreferenceValue:specifier:) get:@selector(readPreferenceValue:) detail:nil cell:PSSwitchCell edit:nil];
    [resign setProperty:@"shouldAutoRevokeIfNeeded" forKey:@"key"];
    //[resign setProperty:@YES forKey:@"enabled"];
    [resign setProperty:@NO forKey:@"enabled"];
    [resign setProperty:@0 forKey:@"default"];
    
    [array addObject:resign];*/

    PSSpecifier *group = [PSSpecifier groupSpecifierWithName:@"Debugging Tools"];
    [group setProperty:@"Danger! Here be dragons..." forKey:@"footerText"];
    [array addObject:group];

    PSSpecifier *startBackgroundSign = [PSSpecifier preferenceSpecifierNamed:@"Initiate Background Signing" target:self set:nil get:nil detail:nil cell:PSButtonCell edit:nil];
    startBackgroundSign->action = @selector(startBackgroundSign:);
    self.backgroundSigningTestSpecifier = startBackgroundSign;

    [array addObject:startBackgroundSign];

    return array;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [super tableView:tableView cellForRowAtIndexPath:indexPath];

    // Find the type of cell this is.
    int section = (int)indexPath.section;
    int row = (int)indexPath.row;

    PSSpecifier *represented;
    NSArray *specifiers = [self specifiers];
    int currentSection = -1;
    int currentRow = 0;
    for (int i = 0; i < specifiers.count; i++) {
        PSSpecifier *spec = [specifiers objectAtIndex:i];

        // Update current sections
        if (spec.cellType == PSGroupCell) {
            currentSection++;
            currentRow = 0;
            continue;
        }

        // Check if this is the right specifier.
        if (currentRow == row && currentSection == section) {
            represented = spec;
            break;
        } else {
            currentRow++;
        }
    }

    // Tint the cell if needed!
    if (represented.cellType == PSButtonCell)
        cell.textLabel.textColor = [UIApplication sharedApplication].delegate.window.tintColor;

    return cell;
}

- (id)readPreferenceValue:(PSSpecifier *)value {
    NSString *key = [value propertyForKey:@"key"];
    id val = [RPVResources preferenceValueForKey:key];

    if (!val) {
        // Defaults.

        NSString *key = [value propertyForKey:@"key"];

        if ([key isEqualToString:@"resignInLowPowerMode"]) {
            return [NSNumber numberWithBool:NO];
        } else if ([key isEqualToString:@"forceResign"]) {
            return [NSNumber numberWithBool:YES];
        } else if ([key isEqualToString:@"trueBgResign"]) {
            return [NSNumber numberWithBool:YES];
        } else if ([key isEqualToString:@"heartbeatTimerInterval"]) {
            return [NSNumber numberWithInt:2];
        } else if ([key isEqualToString:@"shouldAutoRevokeIfNeeded"]) {
            return [NSNumber numberWithBool:NO];
        } else if ([key isEqualToString:RPVAnisetteServerPreferenceKey]) {
            return RPVAnisetteDefaultServer;
        }

        return nil;
    } else {
        return val;
    }
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    NSString *notification = specifier.properties[@"PostNotification"];

    [RPVResources setPreferenceValue:value forKey:key withNotification:notification];
}

/////////////////////////////////////////////////////////////////////////////////////
// Button actions
/////////////////////////////////////////////////////////////////////////////////////

- (void)resetAnisette:(id)sender {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Reset Anisette?"
                                                                   message:@"ReProvision will create a new device identity with the selected server. You will need to sign out and sign in again."
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Reset" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        [RPVRemoteAnisetteProvider resetStoredStateForCurrentServer];

        UIAlertController *done = [UIAlertController alertControllerWithTitle:@"Anisette Reset"
                                                                      message:@"Sign out and sign in again to use the new identity."
                                                               preferredStyle:UIAlertControllerStyleAlert];
        [done addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:done animated:YES completion:nil];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)startBackgroundSign:(id)sender {
    if (self.backgroundSigningTestInProgress)
        return;

    self.backgroundSigningTestInProgress = YES;
    [self.backgroundSigningTestSpecifier setName:@"Background Signing Running\u2026"];
    [self reloadSpecifier:self.backgroundSigningTestSpecifier animated:YES];

    __weak RPVAdvancedController *weakSelf = self;
    [(AppDelegate *)[UIApplication sharedApplication].delegate
        requestDebuggingBackgroundSigningWithCompletion:^(NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                RPVAdvancedController *strongSelf = weakSelf;
                if (!strongSelf)
                    return;

                strongSelf.backgroundSigningTestInProgress = NO;
                [strongSelf.backgroundSigningTestSpecifier setName:@"Initiate Background Signing"];
                [strongSelf reloadSpecifier:strongSelf.backgroundSigningTestSpecifier animated:YES];

                // AppDelegate posts the result when Settings is backgrounded.
                BOOL noSigningRequired = RPVIsApplicationSigningError(error, RPVErrorNoSigningRequired);
                NSString *title = (!error || noSigningRequired) ? @"Background Signing Works" : @"Background Signing Failed";
                NSString *message = noSigningRequired
                    ? @"The daemon completed the background check. No applications need signing right now."
                    : (error ? error.localizedDescription : @"The daemon completed the background signing test successfully.");

                if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive)
                    return;

                UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                               message:message
                                                                        preferredStyle:UIAlertControllerStyleAlert];
                [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
                [strongSelf presentViewController:alert animated:YES completion:nil];
            });
        }];
}

@end
