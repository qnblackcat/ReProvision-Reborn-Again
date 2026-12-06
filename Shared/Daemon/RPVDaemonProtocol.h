//
//  RPVDaemonProtocol.h
//  ReProvision
//
//  Created by Matt Clarke on 24/08/2019.
//  Copyright © 2019 Matt Clarke. All rights reserved.
//

@protocol RPVDaemonProtocol <NSObject>

- (void)applicationDidLaunch;
- (void)applicationDidFinishTask;
- (void)applicationRequestsSigningAssertion;
- (void)applicationRequestsSigningAssertionWithIdentifier:(NSString *)identifier;
- (void)applicationDidFinishSigningWithIdentifier:(NSString *)identifier;

/// Reported once per daemon-requested signing pass. When `networkFailure` is YES the pass
/// failed because the network was unavailable, and the daemon should retry sooner than usual.
- (void)applicationDidCompleteBackgroundSigningWithNetworkFailure:(BOOL)networkFailure;

- (void)applicationRequestsDebuggingBackgroundSigning;
- (void)applicationRequestsPreferencesUpdate;

@end
