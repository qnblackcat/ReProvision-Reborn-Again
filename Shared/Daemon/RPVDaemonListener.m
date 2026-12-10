//
//  RPVDaemonListener.m
//  iOS Daemon
//
//  Created by Matt Clarke on 05/07/2018.
//  Copyright © 2018 Matt Clarke. All rights reserved.
//

#import "RPVDaemonListener.h"
#import <mach/mach_error.h>
#import <mach/mach_time.h>
#import <notify.h>
#import "Headers/IOKit/pwr_mgt/IOPMLibPrivate.h"
#import "RPVApplicationProtocol.h"
#import "../include/RPVNetworkPath.h"
#import "../include/RPVDaemonDebugLog.h"

#if TARGET_OS_TV
#define APPLICATION_IDENTIFIER "jp.soh.reprovision.tvos"
#else
#define APPLICATION_IDENTIFIER "jp.soh.reprovision.ios"
#endif

///////////////////////////////////////////////////////////////////////////
// Private API
///////////////////////////////////////////////////////////////////////////

#if __cplusplus
extern "C" {
#endif
// SpringBoardServices
BOOL SBSProcessIDForDisplayIdentifier(CFStringRef identifier, pid_t *pid);

// Needs the com.apple.backboardd.launchapplications entitlement
int SBSLaunchApplicationWithIdentifier(CFStringRef identifier, BOOL suspended);
int SBSLaunchApplicationWithIdentifierAndLaunchOptions(CFStringRef identifier, CFDictionaryRef launchOptions, BOOL suspended);
CFStringRef SBSApplicationLaunchingErrorString(int error);

// BackBoardServices

#define BKSProcessAssertionFlagNone 0
#define BKSProcessAssertionFlagPreventSuspend (1 << 0)
#define BKSProcessAssertionFlagPreventThrottleDownCPU (1 << 1)
#define BKSProcessAssertionFlagAllowIdleSleep (1 << 2)
#define BKSProcessAssertionFlagWantsForegroundResourcePriority (1 << 3)

typedef enum {
    BKSProcessAssertionReasonNone,
    BKSProcessAssertionReasonAudio,
    BKSProcessAssertionReasonLocation,
    BKSProcessAssertionReasonExternalAccessory,
    BKSProcessAssertionReasonFinishTask,
    BKSProcessAssertionReasonBluetooth,
    BKSProcessAssertionReasonNetworkAuthentication,
    BKSProcessAssertionReasonBackgroundUI,
    BKSProcessAssertionReasonInterAppAudioStreaming,
    BKSProcessAssertionReasonViewServices
} BKSProcessAssertionReason;

#if __cplusplus
}
#endif

extern NSString *BKSActivateForEventOptionTypeBackgroundContentFetching;
extern NSString *BKSOpenApplicationOptionKeyActivateForEvent;

@interface BKSProcessAssertion : NSObject
- (id)initWithPID:(pid_t)arg1 flags:(unsigned int)arg2 reason:(BKSProcessAssertionReason)arg3 name:(NSString *)arg4 withHandler:(void (^)(BOOL success))arg5;
- (void)invalidate;
@end

typedef enum : NSUInteger {
    kNewSigningRoutine,
    kCheckForCredentials,
    kShowQueuedUpdate,
} RPVApplicationNotification;

///////////////////////////////////////////////////////////////////////////
// Main daemon class
///////////////////////////////////////////////////////////////////////////

@interface RPVDaemonListener ()

@property (nonatomic, strong) NSDictionary *settings;

@property (nonatomic, strong) NSTimer *assertionFallbackTimer;

@property (nonatomic, readwrite) BOOL updateQueuedForUnlock;
@property (nonatomic, readwrite) BOOL showQueuedAlertWhenDisplayOn;
@property (nonatomic, readwrite) BOOL displayState;
@property (nonatomic, readwrite) BOOL springboardDidLaunchSeen;

// Wall-clock dispatch timer: unlike NSTimer it keeps counting while the device sleeps.
@property (nonatomic, strong) dispatch_source_t signingTimer;
// Baseline for the pending fire date, to report how long the device slept before it ran.
@property (nonatomic, strong) NSDate *armedFireDate;
@property (nonatomic, readwrite) uint64_t armedContinuousTime;
@property (nonatomic, readwrite) uint64_t armedAbsoluteTime;
@property (nonatomic, readwrite) NSUInteger screenOnCount;
// What was last written to the debug log, so re-arming the same date isn't logged again.
@property (nonatomic, copy) NSString *loggedSchedule;
@property (nonatomic, copy) NSString *loggedWake;
@property (nonatomic, strong) NSTimer *applicationLaunchRetryTimer;
@property (nonatomic, readwrite) NSUInteger applicationLaunchRetryAttempt;

@property (nonatomic, strong) BKSProcessAssertion *applicationBackgroundAssertion;
@property (nonatomic, readwrite) pid_t applicationAssertionPID;
@property (nonatomic, readwrite) NSUInteger applicationAssertionGeneration;
@property (nonatomic, readwrite) IOPMAssertionID signingPowerAssertion;
@property (nonatomic, copy) NSString *activeSigningIdentifier;
@property (nonatomic, strong) NSXPCConnection *xpcConnection;
@property (nonatomic, readwrite) NSUInteger xpcConnectionGeneration;
@property (nonatomic, strong) NSMutableArray *pendingXpcConnectionQueue;

// Network awareness: when a signing pass is due without a network, wait for it instead of retrying blindly.
@property (nonatomic, strong) id networkMonitor;
@property (nonatomic, readwrite) BOOL networkReachable;
@property (nonatomic, readwrite) BOOL signingPendingForNetwork;
@property (nonatomic, strong) NSTimer *networkSettleTimer;
@property (nonatomic, readwrite) NSUInteger networkRetryAttempt;

@end

@implementation RPVDaemonListener

#if !TARGET_OS_SIMULATOR
static const NSUInteger RPVMaximumBackgroundLaunchRetries = 5;
static const NSTimeInterval RPVSigningAssertionFallbackInterval = 300.0;
#endif

// The first check of a renewal cycle happens this long before an app reaches its re-sign threshold.
static const NSTimeInterval RPVSigningLeadTime = 12 * 60 * 60;
// Never sleep longer than this between checks, so stale expiry data corrects itself.
static const NSTimeInterval RPVMaximumSigningSleep = 48 * 60 * 60;

// How long the network must stay up before a deferred signing pass starts (ignores flapping Wi-Fi).
static const NSTimeInterval RPVNetworkSettleInterval = 10.0;

- (void)_performOnMainThread:(dispatch_block_t)block {
    if ([NSThread isMainThread]) {
        block();
    } else {
        dispatch_async(dispatch_get_main_queue(), block);
    }
}

- (void)reloadSettings {
    // Reload settings.
    NSLog(@"*** [reprovisiond] :: Reloading settings");

    CFPreferencesSynchronize(CFSTR(APPLICATION_IDENTIFIER), CFSTR("mobile"), kCFPreferencesCurrentHost);

    // Read the same mobile/current-host preference domain written by the app.
    CFArrayRef keyList = CFPreferencesCopyKeyList(CFSTR(APPLICATION_IDENTIFIER), CFSTR("mobile"), kCFPreferencesCurrentHost);

    if (!keyList) {
        self.settings = [NSMutableDictionary dictionary];
    } else {
        CFDictionaryRef dictionary = CFPreferencesCopyMultiple(keyList, CFSTR(APPLICATION_IDENTIFIER), CFSTR("mobile"), kCFPreferencesCurrentHost);

        self.settings = [(__bridge NSDictionary *)dictionary copy];

        CFRelease(dictionary);
        CFRelease(keyList);
    }
}

- (void)setPreferenceKey:(NSString *)key withValue:(id)value {
    if (!key || !value) {
        NSLog(@"*** [reprovisiond] :: Not setting value, as one of the arguments is null");
        return;
    }

    NSMutableDictionary *mutableSettings = [self.settings mutableCopy];

    [mutableSettings setObject:value forKey:key];

    // Write to CFPreferences
    CFPreferencesSetValue((__bridge CFStringRef)key, (__bridge CFPropertyListRef)value, CFSTR(APPLICATION_IDENTIFIER), CFSTR("mobile"), kCFPreferencesCurrentHost);

    self.settings = mutableSettings;

    // Sync
    CFPreferencesSynchronize(CFSTR(APPLICATION_IDENTIFIER), CFSTR("mobile"), kCFPreferencesCurrentHost);
}

- (id)getPreferenceKey:(NSString *)key {
    return [self.settings objectForKey:key];
}

- (void)initialiseListener {
    if (![NSThread isMainThread]) {
        __weak RPVDaemonListener *weakSelf = self;
        [self _performOnMainThread:^{
            [weakSelf initialiseListener];
        }];
        return;
    }

    // Setup notifications
    [self setupNotifyPosts];

    // Start timer for signing etc
    [self reloadSettings];

    // Setup states - assuming that we're starting with Cydia etc open
    // If from reboot, SpringBoard states will override this
    self.updateQueuedForUnlock = NO;
    self.displayState = YES;

    // Assume the network is up until the monitor reports otherwise.
    self.networkReachable = YES;
    [self _startNetworkMonitor];

    RPVDaemonDebugLog(@"daemon.start", @{
        @"heartbeat_hours": @([self heartbeatTimerInterval] / 3600.0),
        @"threshold_days": @([self _resignThresholdDays]),
        @"earliest_expiry": RPVDaemonDebugDate([self getPreferenceKey:@"earliestExpiryDate"]),
        @"stored_fire_date": RPVDaemonDebugDate([self getPreferenceKey:@"nextFireDate"])
    });

    // Load from disk the next fire date, and adjust signing timer for that
    [self _startSigningTimer];
}

- (int)_resignThresholdDays {
    id value = [self.settings objectForKey:@"thresholdForResigning"];
    return value ? [value intValue] : 2;
}

/// When no app is anywhere near its re-sign window, how long the daemon may sleep before the
/// first check of the next cycle. Returns 0 when there is nothing to skip (unknown expiry, or
/// already inside the window), in which case the normal heartbeat applies.
///
/// First check = expiry - threshold - 12h; after that the daemon checks every heartbeat until
/// the app has been renewed.
- (NSTimeInterval)_farSleepInterval {
    NSDate *expiry = [self getPreferenceKey:@"earliestExpiryDate"];
    if (![expiry isKindOfClass:[NSDate class]])
        return 0;

    NSTimeInterval lead = [self _resignThresholdDays] * 24.0 * 60.0 * 60.0 + RPVSigningLeadTime;
    NSTimeInterval untilFirstCheck = [[expiry dateByAddingTimeInterval:-lead] timeIntervalSinceNow];

    if (untilFirstCheck <= [self heartbeatTimerInterval])
        return 0;

    return MIN(untilFirstCheck, RPVMaximumSigningSleep);
}

/// The interval to wait after a signing pass has been started.
- (NSTimeInterval)_regularSigningInterval {
    NSTimeInterval sleep = [self _farSleepInterval];
    return sleep > 0 ? sleep : [self heartbeatTimerInterval];
}

- (void)_startNetworkMonitor {
    __weak RPVDaemonListener *weakSelf = self;
    dispatch_queue_t queue = dispatch_queue_create("jp.soh.reprovisiond.network", DISPATCH_QUEUE_SERIAL);
    self.networkMonitor = RPVNetworkPathMonitorStart(queue, ^(BOOL reachable) {
        [weakSelf _performOnMainThread:^{
            [weakSelf _networkReachabilityDidChange:reachable];
        }];
    });

    if (!self.networkMonitor)
        NSLog(@"*** [reprovisiond] :: Network monitor unavailable; assuming the network is always up.");
}

- (void)_networkReachabilityDidChange:(BOOL)reachable {
    NSAssert([NSThread isMainThread], @"Network state must be handled on the daemon main thread");

    if (reachable == self.networkReachable)
        return;

    self.networkReachable = reachable;
    NSLog(@"*** [reprovisiond] :: Network is now %@", reachable ? @"reachable" : @"unreachable");
    RPVDaemonDebugLog(@"daemon.network", @{@"reachable": reachable ? @YES : @NO,
                                           @"signing_pending": self.signingPendingForNetwork ? @YES : @NO});

    [self.networkSettleTimer invalidate];
    self.networkSettleTimer = nil;

    if (!reachable || !self.signingPendingForNetwork)
        return;

    // Wait for the connection to stay up before signing, so a flapping link doesn't waste a pass.
    self.networkSettleTimer = [NSTimer timerWithTimeInterval:RPVNetworkSettleInterval target:self selector:@selector(_networkSettleTimerDidFire:) userInfo:nil repeats:NO];
    [[NSRunLoop mainRunLoop] addTimer:self.networkSettleTimer forMode:NSRunLoopCommonModes];
}

- (void)_networkSettleTimerDidFire:(NSTimer *)timer {
    self.networkSettleTimer = nil;

    if (!self.networkReachable || !self.signingPendingForNetwork)
        return;

    self.signingPendingForNetwork = NO;

    if (![self shouldAutomaticallyResign])
        return;

    NSLog(@"*** [reprovisiond] :: Network is back: running the deferred signing pass.");
    RPVDaemonDebugLog(@"daemon.network.deferred_run", nil);
    [self _initiateNewSigningRoutine];
    [self _restartSigningTimerWithInterval:[self _regularSigningInterval]];
}

/// Delay before retrying when the network looks up but signing still failed (captive portal, Apple outage).
- (NSTimeInterval)_networkRetryDelayForAttempt:(NSUInteger)attempt {
    static const NSTimeInterval delays[] = {5 * 60, 15 * 60, 30 * 60, 60 * 60};
    NSTimeInterval delay = delays[MIN(attempt, (NSUInteger)3)];
    return MIN(delay, [self heartbeatTimerInterval]);
}

- (void)_startSigningTimer {
    if (![NSThread isMainThread]) {
        __weak RPVDaemonListener *weakSelf = self;
        [self _performOnMainThread:^{
            [weakSelf _startSigningTimer];
        }];
        return;
    }

    NSDate *nextFireDate = [self getPreferenceKey:@"nextFireDate"];
    NSTimeInterval nextFireInterval = [self _regularSigningInterval];

    NSLog(@"*** [reprovisiond] :: DEBUG :: Got stored fire date: %@", nextFireDate);

    if (nextFireDate != nil) {
        nextFireInterval = [nextFireDate timeIntervalSinceDate:[NSDate date]];

        if (nextFireInterval < 0) {
            NSLog(@"*** [reprovisiond] :: DEBUG :: Fire date has been and gone whilst reprovisiond was not running!");
            nextFireInterval = 5;  // seconds
        }
    }

    NSLog(@"*** [reprovisiond] :: Starting signing timer, next fire in: %f minutes", (float)nextFireInterval / 60.0);

    [self _replaceSigningTimerWithInterval:nextFireInterval];
}

- (void)_restartSigningTimerWithInterval:(NSTimeInterval)interval {
    if (![NSThread isMainThread]) {
        __weak RPVDaemonListener *weakSelf = self;
        [self _performOnMainThread:^{
            [weakSelf _restartSigningTimerWithInterval:interval];
        }];
        return;
    }

    NSLog(@"*** [reprovisiond] :: Restarting signing timer, next fire in: %f minutes", (float)interval / 60.0);

    [self _replaceSigningTimerWithInterval:interval];
}

- (void)_cancelSigningTimer {
    if (self.signingTimer)
        dispatch_source_cancel(self.signingTimer);
    self.signingTimer = nil;
}

- (void)_replaceSigningTimerWithInterval:(NSTimeInterval)interval {
    NSAssert([NSThread isMainThread], @"Signing timers must be managed on the daemon main thread");

    interval = MAX(interval, 1.0);

    [self _cancelSigningTimer];

    NSDate *nextFireDate = [NSDate dateWithTimeIntervalSinceNow:interval];

    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer, dispatch_walltime(NULL, (int64_t)(interval * NSEC_PER_SEC)), DISPATCH_TIME_FOREVER, NSEC_PER_SEC);
    __weak RPVDaemonListener *weakSelf = self;
    dispatch_source_set_event_handler(timer, ^{
        [weakSelf signingTimerDidFire:@"timer"];
    });
    self.signingTimer = timer;
    dispatch_resume(timer);

    // Re-arming the same date (e.g. when the screen turns on) keeps the original baseline.
    if (!self.armedFireDate || fabs([nextFireDate timeIntervalSinceDate:self.armedFireDate]) > 2.0) {
        self.armedFireDate = nextFireDate;
        self.armedContinuousTime = mach_continuous_time();
        self.armedAbsoluteTime = mach_absolute_time();
        self.screenOnCount = 0;
    }

    // Keep the timer and hardware wake on the same persisted date.
    [self setPreferenceKey:@"nextFireDate" withValue:nextFireDate];

    NSString *schedule = [NSString stringWithFormat:@"%@|%@|%d|%.0f", RPVDaemonDebugDate(nextFireDate),
                          RPVDaemonDebugDate([self getPreferenceKey:@"earliestExpiryDate"]),
                          [self _resignThresholdDays], [self heartbeatTimerInterval]];
    if (![schedule isEqualToString:self.loggedSchedule]) {
        self.loggedSchedule = schedule;
        RPVDaemonDebugLog(@"daemon.timer.scheduled", @{
            @"interval_minutes": @(round(interval / 60.0)),
            @"fire_at": RPVDaemonDebugDate(nextFireDate),
            @"earliest_expiry": RPVDaemonDebugDate([self getPreferenceKey:@"earliestExpiryDate"]),
            @"threshold_days": @([self _resignThresholdDays]),
            @"heartbeat_hours": @([self heartbeatTimerInterval] / 3600.0)
        });
    }
    [self _scheduleWakeForSigningDate:nextFireDate];
}

- (void)_scheduleWakeForSigningDate:(NSDate *)signingDate {
    NSAssert([NSThread isMainThread], @"Wake events must be managed on the daemon main thread");

#if TARGET_OS_SIMULATOR
    return;
#else
    [self _cancelAllWakeTimer];

    if (![self shouldAutomaticallyResign] || ![self trueBgResign] || !signingDate) {
        RPVDaemonDebugLog(@"daemon.wake.skipped", @{@"auto_resign": [self shouldAutomaticallyResign] ? @YES : @NO,
                                                    @"true_background_resign": [self trueBgResign] ? @YES : @NO});
        return;
    }

    // Wake just after the timer is due, so it fires as soon as the device is up. Waking
    // earlier risks the device going back to sleep before the timer expires.
    NSDate *wakeTime = [signingDate dateByAddingTimeInterval:1.0];
    NSDate *minimumWakeTime = [NSDate dateWithTimeIntervalSinceNow:1.0];
    if ([wakeTime compare:minimumWakeTime] == NSOrderedAscending)
        wakeTime = minimumWakeTime;

    IOReturn ret = IOPMSchedulePowerEvent((__bridge CFDateRef)wakeTime, CFSTR("jp.soh.reprovisiond"), CFSTR(kIOPMAutoWakeOrPowerOn));
    if (ret == kIOReturnSuccess)
        NSLog(@"*** [reprovisiond] :: Successfully scheduled background wake for %@", wakeTime);
    else
        NSLog(@"*** [reprovisiond] :: Failed to schedule background wake: %s", mach_error_string(ret));
    IOReturn powerEventResult = ret;

    CFMutableDictionaryRef scheduleDict = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFDictionaryAddValue(scheduleDict, CFSTR(kIOPMPowerEventTimeKey), (__bridge CFDateRef)[wakeTime dateByAddingTimeInterval:5]);
    CFDictionaryAddValue(scheduleDict, CFSTR(kIOPMPowerEventAppNameKey), CFSTR("jp.soh.reprovisiond"));
    // Behave like the system's own background wakes: not an alarm, and free to coalesce.
    CFDictionaryAddValue(scheduleDict, CFSTR(kIOPMPowerEventUserVisible), kCFBooleanFalse);
    int leewaySeconds = 300;
    CFNumberRef leeway = CFNumberCreate(NULL, kCFNumberIntType, &leewaySeconds);
    CFDictionaryAddValue(scheduleDict, CFSTR(kIOPMPowerEventLeewayKey), leeway);
    CFRelease(leeway);

    ret = IOPMRequestSysWake(scheduleDict);
    if (ret == kIOReturnSuccess)
        NSLog(@"*** [reprovisiond] :: Successfully requested system wake for %@", wakeTime);
    else
        NSLog(@"*** [reprovisiond] :: Failed to request system wake: %s", mach_error_string(ret));
    NSString *wakeSummary = [NSString stringWithFormat:@"%@|%d|%d", RPVDaemonDebugDate(wakeTime), powerEventResult, ret];
    if (![wakeSummary isEqualToString:self.loggedWake]) {
        self.loggedWake = wakeSummary;
        RPVDaemonDebugLog(@"daemon.wake.scheduled", @{@"wake_at": RPVDaemonDebugDate(wakeTime),
                                                      @"power_event_result": @(powerEventResult),
                                                      @"sys_wake_result": @(ret)});
    }
    CFRelease(scheduleDict);
#endif
}

- (void)_cancelAllWakeTimer {
#if TARGET_OS_SIMULATOR
    return;
#else
    CFArrayRef events = IOPMCopyScheduledPowerEvents();
    if (events) {
        int i;
        CFIndex count = CFArrayGetCount(events);
        for (i = 0; i < count; i++) {
            CFDictionaryRef dict = (CFDictionaryRef)CFArrayGetValueAtIndex(events, i);
            CFStringRef id = (CFStringRef)CFDictionaryGetValue(dict, CFSTR(kIOPMPowerEventAppNameKey));
            if (id && CFEqual(id, CFSTR("jp.soh.reprovisiond"))) {
                CFDateRef EventTime = (CFDateRef)CFDictionaryGetValue(dict, CFSTR(kIOPMPowerEventTimeKey));
                CFStringRef EventType = (CFStringRef)CFDictionaryGetValue(dict, CFSTR(kIOPMPowerEventTypeKey));
                IOReturn ret = IOPMCancelScheduledPowerEvent(EventTime, id, EventType);
                if (ret == kIOReturnSuccess)
                    NSLog(@"Success cancel scheduled power event(s)");
                else
                    NSLog(@"Error: %s", mach_error_string(ret));
            }
        }
        CFRelease(events);
    }
#endif
}

- (NSTimeInterval)heartbeatTimerInterval {
    id value = [self.settings objectForKey:@"heartbeatTimerInterval"];
    int time = value ? [value intValue] : 2;

    NSTimeInterval interval = 3600;
    interval *= time;

    return interval;
}

- (BOOL)canSignInLowPowerMode {
    id value = [self.settings objectForKey:@"resignInLowPowerMode"];
    return value ? [value boolValue] : NO;
}

- (BOOL)trueBgResign {
    id value = [self.settings objectForKey:@"trueBgResign"];
    // Enable scheduled wakes by default unless the user disables them.
    return value ? [value boolValue] : YES;
}

- (BOOL)shouldAutomaticallyResign {
    id value = [self.settings objectForKey:@"resign"];
    return value ? [value boolValue] : YES;
}

- (void)signingTimerDidFire:(id)sender {
    if (![NSThread isMainThread]) {
        __weak RPVDaemonListener *weakSelf = self;
        [self _performOnMainThread:^{
            [weakSelf signingTimerDidFire:sender];
        }];
        return;
    }

    // Do checks for Low Power Mode stuff.
    BOOL isInLPM = [[NSProcessInfo processInfo] isLowPowerModeEnabled];

    // late_seconds shows whether the device actually woke for the timer.
    NSDate *dueDate = [self getPreferenceKey:@"nextFireDate"];
    NSString *action = @"sign";
    if (isInLPM && ![self canSignInLowPowerMode])
        action = @"skip_low_power";
    else if (![self shouldAutomaticallyResign])
        action = @"skip_disabled";
    else if (!self.networkReachable)
        action = @"wait_for_network";
    // mach_continuous_time counts while asleep and mach_absolute_time doesn't, so the difference is sleep.
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    double secondsPerTick = (double)timebase.numer / timebase.denom / NSEC_PER_SEC;
    double waited = (mach_continuous_time() - self.armedContinuousTime) * secondsPerTick;
    double awake = (mach_absolute_time() - self.armedAbsoluteTime) * secondsPerTick;
    RPVDaemonDebugLog(@"daemon.timer.fired", @{@"action": action,
                                               @"waited_seconds": @(round(waited)),
                                               @"slept_seconds": @(round(MAX(waited - awake, 0))),
                                               @"screen_on_count": @(self.screenOnCount),
                                               @"trigger": [sender isKindOfClass:[NSString class]] ? sender : @"unknown",
                                               @"late_seconds": @(dueDate ? round(-[dueDate timeIntervalSinceNow]) : 0),
                                               @"display_on": self.displayState ? @YES : @NO,
                                               @"low_power": isInLPM ? @YES : @NO});
    if (isInLPM && ![self canSignInLowPowerMode]) {
        NSLog(@"*** [reprovisiond] :: Signing skipped: in Low Power Mode, and user set to not sign.");
        [self _restartSigningTimerWithInterval:[self _regularSigningInterval]];
        return;
    }

    if (![self shouldAutomaticallyResign]) {
        NSLog(@"*** [reprovisiond] :: Signing skipped: user disabled automatic re-signing.");
        [self _cancelSigningTimer];
        [self _cancelAllWakeTimer];
        return;
    }

    if (!self.networkReachable) {
        // Don't launch the app just to fail: wait for the monitor to report the network back.
        NSLog(@"*** [reprovisiond] :: Signing due but there is no network; waiting for connectivity.");
        self.signingPendingForNetwork = YES;
        [self _restartSigningTimerWithInterval:[self _regularSigningInterval]];
        return;
    }

    NSLog(@"*** [reprovisiond] :: Signing timer fired: update now");
    self.signingPendingForNetwork = NO;
    [self _initiateNewSigningRoutine];

    // Restart the timer with the full duration.
    [self _restartSigningTimerWithInterval:[self _regularSigningInterval]];
}

- (void)_initiateNewSigningRoutine {
    if (![NSThread isMainThread]) {
        __weak RPVDaemonListener *weakSelf = self;
        [self _performOnMainThread:^{
            [weakSelf _initiateNewSigningRoutine];
        }];
        return;
    }

    // Launch our companion app backgrounded, and update the notification flag for it to
    // then initiate signing.
    NSLog(@"*** [reprovisiond] :: Starting new background signing routine.");
    [self _launchApplicationBackgroundedWithNotification:kNewSigningRoutine];
}

- (void)_initiateApplicationCheckForCredentials {
    // Launch our companion app backgrounded, and update the notification flag for it to
    // then initiate credential checks..
    NSLog(@"*** [reprovisiond] :: Requesting application to check login credentials.");
    [self _launchApplicationBackgroundedWithNotification:kCheckForCredentials];
}

- (void)_showApplicationNotificationForQueuedUpdate {
    NSLog(@"*** [reprovisiond] :: Requesting application to notify users of a queued update.");
    [self _launchApplicationBackgroundedWithNotification:kShowQueuedUpdate];
}

- (void)_launchApplicationBackgroundedWithNotification:(RPVApplicationNotification)notification {
    if (![NSThread isMainThread]) {
        __weak RPVDaemonListener *weakSelf = self;
        [self _performOnMainThread:^{
            [weakSelf _launchApplicationBackgroundedWithNotification:notification];
        }];
        return;
    }

    // Launch the application
    int result = [self _launchApplicationBackgroundedAndAquireAssertion];
    if (result) {
        // Error occured in launch.
#if TARGET_OS_SIMULATOR
#else
        NSLog(@"*** [reprovisiond] :: Error launching application: %@", SBSApplicationLaunchingErrorString(result));
        RPVDaemonDebugLog(@"daemon.app_launch.failed", @{@"result": @(result)});
#endif
    }

    // Queue notifications when not connected
    if (!self.xpcConnection) {
        [self remoteObjectProxyErrorHandler:notification];
        [self _scheduleApplicationLaunchRetry];
        return;
    }

    // And call the remote XPC
    switch (notification) {
        case kNewSigningRoutine: {
            [[self.xpcConnection remoteObjectProxyWithErrorHandler:^(NSError *_Nonnull error) {
                [self remoteObjectProxyErrorHandler:notification];
            }] daemonDidRequestNewBackgroundSigning];
            break;
        }
        case kCheckForCredentials: {
            [[self.xpcConnection remoteObjectProxyWithErrorHandler:^(NSError *_Nonnull error) {
                [self remoteObjectProxyErrorHandler:notification];
            }] daemonDidRequestCredentialsCheck];
            break;
        }
        case kShowQueuedUpdate: {
            [[self.xpcConnection remoteObjectProxyWithErrorHandler:^(NSError *_Nonnull error) {
                [self remoteObjectProxyErrorHandler:notification];
            }] daemonDidRequestQueuedNotification];
            break;
        }
    }
}

- (void)remoteObjectProxyErrorHandler:(RPVApplicationNotification)notification {
    if (![NSThread isMainThread]) {
        __weak RPVDaemonListener *weakSelf = self;
        [self _performOnMainThread:^{
            [weakSelf remoteObjectProxyErrorHandler:notification];
        }];
        return;
    }

    NSLog(@"*** reprovisiond :: Queuing notification %lu until connection is established", (unsigned long)notification);
    // Drop the message onto a queue, and go from there
    if (!self.pendingXpcConnectionQueue)
        self.pendingXpcConnectionQueue = [NSMutableArray array];

    NSNumber *queuedNotification = [NSNumber numberWithUnsignedInteger:notification];
    if (![self.pendingXpcConnectionQueue containsObject:queuedNotification])
        [self.pendingXpcConnectionQueue addObject:queuedNotification];

    [self _scheduleApplicationLaunchRetry];
}

- (void)_scheduleApplicationLaunchRetry {
    NSAssert([NSThread isMainThread], @"Application launch retries must run on the daemon main thread");

#if TARGET_OS_SIMULATOR
    return;
#else
    if (self.xpcConnection || self.applicationLaunchRetryTimer)
        return;

    if (self.applicationLaunchRetryAttempt >= RPVMaximumBackgroundLaunchRetries) {
        NSLog(@"*** [reprovisiond] :: Background launch did not connect after %lu attempts; deferring the queued task until the next unlock", (unsigned long)self.applicationLaunchRetryAttempt);
        self.updateQueuedForUnlock = YES;
        return;
    }

    NSUInteger retryExponent = MIN(self.applicationLaunchRetryAttempt, (NSUInteger)3);
    NSTimeInterval retryDelay = (NSTimeInterval)(1u << retryExponent);
    self.applicationLaunchRetryAttempt++;
    self.applicationLaunchRetryTimer = [NSTimer timerWithTimeInterval:retryDelay target:self selector:@selector(_applicationLaunchRetryDidFire:) userInfo:nil repeats:NO];
    [[NSRunLoop mainRunLoop] addTimer:self.applicationLaunchRetryTimer forMode:NSRunLoopCommonModes];
    NSLog(@"*** [reprovisiond] :: Retrying background application launch in %.0f second(s)", retryDelay);
#endif
}

- (void)_applicationLaunchRetryDidFire:(NSTimer *)timer {
    self.applicationLaunchRetryTimer = nil;

    if (self.xpcConnection) {
        self.applicationLaunchRetryAttempt = 0;
        [self applicationDidLaunch];
        return;
    }

    int result = [self _launchApplicationBackgroundedAndAquireAssertion];
    if (result)
        NSLog(@"*** [reprovisiond] :: Background application retry failed: %@", SBSApplicationLaunchingErrorString(result));

    if (!self.xpcConnection)
        [self _scheduleApplicationLaunchRetry];
}

- (int)_launchApplicationBackgroundedAndAquireAssertion {
#if TARGET_OS_SIMULATOR
    return 0;
#else

    pid_t servicePid = 0;
    SBSProcessIDForDisplayIdentifier(CFSTR(APPLICATION_IDENTIFIER), &servicePid);

    // If running, do assertion now.
    if (servicePid != 0) {
        [self _aquireApplicationBackgroundAssertion];
    }

    NSMutableDictionary *launchOptions = [@{} mutableCopy];
    NSDictionary *eventOptions = @{ BKSActivateForEventOptionTypeBackgroundContentFetching: @"" };

    [launchOptions setObject:eventOptions forKey:BKSOpenApplicationOptionKeyActivateForEvent];

    int result = SBSLaunchApplicationWithIdentifierAndLaunchOptions(CFSTR(APPLICATION_IDENTIFIER), (__bridge CFDictionaryRef)(launchOptions), 1);

    // Fall back to a suspended launch when the activation options are rejected.
    if (result != 0)
        result = SBSLaunchApplicationWithIdentifier(CFSTR(APPLICATION_IDENTIFIER), 1);

    NSLog(@"*** [reprovisiond] :: Launched application with result: %d", result);
    if (result == 0 && servicePid == 0) {
        // Aquire assertion now that we're launched.
        // The retry loop acquires the assertion once SpringBoard registers the PID.
        [self _aquireApplicationBackgroundAssertion];
    }

    return result;
#endif
}

- (void)_aquireApplicationBackgroundAssertion {
#if TARGET_OS_SIMULATOR
    return;
#else
    pid_t servicePid = 0;
    SBSProcessIDForDisplayIdentifier(CFSTR(APPLICATION_IDENTIFIER), &servicePid);
    if (self.applicationBackgroundAssertion && self.applicationAssertionPID != servicePid)
        [self _releaseApplicationBackgroundAssertion];

    if (self.applicationBackgroundAssertion) {
        // Refresh the watchdog when an active signing pass moves to the background.
        [self.assertionFallbackTimer invalidate];
        self.assertionFallbackTimer = [NSTimer timerWithTimeInterval:RPVSigningAssertionFallbackInterval
                                                               target:self
                                                             selector:@selector(_assertionFallbackDidFire:)
                                                             userInfo:nil
                                                              repeats:NO];
        [[NSRunLoop mainRunLoop] addTimer:self.assertionFallbackTimer forMode:NSRunLoopCommonModes];
        return;
    }

    if (servicePid != 0) {
        NSLog(@"*** [reprovisiond] :: Aquiring background assertion");

        __weak RPVDaemonListener *weakSelf = self;
        NSUInteger generation = ++self.applicationAssertionGeneration;
        self.applicationAssertionPID = servicePid;

        self.applicationBackgroundAssertion = [[BKSProcessAssertion alloc] initWithPID:servicePid flags:(BKSProcessAssertionFlagPreventSuspend | BKSProcessAssertionFlagAllowIdleSleep) reason:BKSProcessAssertionReasonFinishTask name:@APPLICATION_IDENTIFIER withHandler:^(BOOL success) {
            // Defer the callback because it may run before the property assignment.
            dispatch_async(dispatch_get_main_queue(), ^{
                RPVDaemonListener *strongSelf = weakSelf;
                if (!strongSelf || strongSelf.applicationAssertionGeneration != generation)
                    return;

                if (success) {
                    NSLog(@"*** [reprovisiond] :: Did aquire background assertion");

                    // Run the watchdog on the daemon's main run loop.
                    [strongSelf.assertionFallbackTimer invalidate];
                    strongSelf.assertionFallbackTimer = [NSTimer timerWithTimeInterval:RPVSigningAssertionFallbackInterval target:strongSelf selector:@selector(_assertionFallbackDidFire:) userInfo:nil repeats:NO];
                    [[NSRunLoop mainRunLoop] addTimer:strongSelf.assertionFallbackTimer forMode:NSRunLoopCommonModes];
                } else {
                    NSLog(@"*** [reprovisiond] :: Failed to aquire background assertion");
                    [strongSelf _releaseApplicationBackgroundAssertion];
                }
            });
        }];
    } else {
        // No PID!
        NSLog(@"*** [reprovisiond] :: Could not find application's PID, might be first launch.");
    }
#endif
}

- (void)_assertionFallbackDidFire:(id)sender {
    NSLog(@"*** [reprovisiond] :: Background assertion fallback did fire.");
    self.activeSigningIdentifier = nil;
    [self _releaseApplicationBackgroundAssertion];
}

- (void)_acquireSigningPowerAssertion {
#if !TARGET_OS_SIMULATOR
    if (self.signingPowerAssertion != kIOPMNullAssertionID)
        return;
    // Keep signing eligible during sleep without waking or unlocking the display.
    NSDictionary *properties = @{
        (__bridge NSString *)kIOPMAssertionTypeKey: (__bridge NSString *)kIOPMAssertionTypePreventUserIdleSystemSleep,
        (__bridge NSString *)kIOPMAssertionNameKey: @"ReProvision active signing",
        (__bridge NSString *)kIOPMAssertionLevelKey: @(kIOPMAssertionLevelOn),
        (__bridge NSString *)kIOPMAssertionTimeoutKey: @(RPVSigningAssertionFallbackInterval),
        (__bridge NSString *)kIOPMAssertionTimeoutActionKey: (__bridge NSString *)kIOPMAssertionTimeoutActionTurnOff
    };
    IOPMAssertionID assertion = kIOPMNullAssertionID;
    IOReturn result = IOPMAssertionCreateWithProperties((__bridge CFDictionaryRef)properties, &assertion);
    if (result == kIOReturnSuccess) self.signingPowerAssertion = assertion;
    NSLog(@"*** [reprovisiond] :: Signing power assertion result: %d", result);
#endif
}

- (void)_releaseApplicationBackgroundAssertion {
#if TARGET_OS_SIMULATOR
    return;
#else
    NSLog(@"*** [reprovisiond] :: Releasing background assertion");
    self.applicationAssertionGeneration++;
    self.applicationAssertionPID = 0;
    if (self.signingPowerAssertion != kIOPMNullAssertionID) {
        IOPMAssertionRelease(self.signingPowerAssertion);
        self.signingPowerAssertion = kIOPMNullAssertionID;
    }

    if (self.assertionFallbackTimer) {
        [self.assertionFallbackTimer invalidate];
        self.assertionFallbackTimer = nil;
    }

    [self.applicationBackgroundAssertion invalidate];
    self.applicationBackgroundAssertion = nil;
#endif
}

- (void)sb_didFinishLaunchingNotification {
    if (![NSThread isMainThread]) {
        __weak RPVDaemonListener *weakSelf = self;
        [self _performOnMainThread:^{
            [weakSelf sb_didFinishLaunchingNotification];
        }];
        return;
    }

    // Give the user a notification if they need to sign in to ReProvision after a respring/restart
    NSLog(@"*** [reprovisiond] :: SpringBoard did start launching.");

    // Setup state for new SpringBoard launch
    self.springboardDidLaunchSeen = YES;
    self.displayState = NO;
}

- (void)sb_didUIUnlockNotification {
    if (![NSThread isMainThread]) {
        __weak RPVDaemonListener *weakSelf = self;
        [self _performOnMainThread:^{
            [weakSelf sb_didUIUnlockNotification];
        }];
        return;
    }

    // Start a signing routine since we had one trigger whilst locked.
    NSLog(@"*** [reprovisiond] :: Device was unlocked.");

    //    self.uiLockState = NO;

    // Handle queued signing
    if (self.updateQueuedForUnlock) {
        self.updateQueuedForUnlock = NO;
        self.applicationLaunchRetryAttempt = 0;

        if (self.pendingXpcConnectionQueue.count > 0) {
            int result = [self _launchApplicationBackgroundedAndAquireAssertion];
            if (result)
                NSLog(@"*** [reprovisiond] :: Unlock retry failed to launch application: %@", SBSApplicationLaunchingErrorString(result));
            if (!self.xpcConnection)
                [self _scheduleApplicationLaunchRetry];
        } else {
            [self _initiateNewSigningRoutine];
        }

        // Restart timer now with full duration!
        [self _restartSigningTimerWithInterval:[self _regularSigningInterval]];
    }

    // Handle launching the app for credentials checks after SpringBoard launches
    // e.g., this should be the first unlock
    if (self.springboardDidLaunchSeen) {
        self.springboardDidLaunchSeen = NO;

        NSLog(@"*** [reprovisiond] :: Checking credentials after reaching a sane point since SpringBoard launched.");
        [self _initiateApplicationCheckForCredentials];
    }
}

- (void)bb_backlightChanged:(int)state {
    if (![NSThread isMainThread]) {
        __weak RPVDaemonListener *weakSelf = self;
        [self _performOnMainThread:^{
            [weakSelf bb_backlightChanged:state];
        }];
        return;
    }

    if (state > 0 && !self.displayState)
        self.screenOnCount++;
    self.displayState = state > 0;

    if (state > 0) {
        NSLog(@"*** [reprovisiond] :: Display turned on");

        // Restarting timer as needed.
        {
            NSDate *nextFireDate = [self getPreferenceKey:@"nextFireDate"];
            NSTimeInterval nextFireInterval = [nextFireDate timeIntervalSinceDate:[NSDate date]];

            if (nextFireInterval <= 5) {  // seconds
                NSLog(@"*** [reprovisiond] :: DEBUG :: Timer would have (or is about to) expire, so requesting signing checks");
                NSLog(@"state: %i / nextFireDate: %@ / nextFireInterval: %f", state, nextFireDate, nextFireInterval);
                [self signingTimerDidFire:@"screen_on"];
            } else {
                // Restart the timer for this remaining interval
                NSLog(@"*** [reprovisiond] :: DEBUG :: Restarting signing timer due to wake, with interval: %f minutes", (float)nextFireInterval / 60.0);
                [self _restartSigningTimerWithInterval:nextFireInterval];
            }
        }
    } else {
        NSLog(@"*** [reprovisiond] :: Display turned off");

        // The daemon stays alive while the display sleeps, so keep its timer armed.
        NSLog(@"*** [reprovisiond] :: DEBUG :: Keeping signing timer armed while display is off");
    }
}

//////////////////////////////////////////////////////////////////////////
// XPC Handling
//////////////////////////////////////////////////////////////////////////

- (BOOL)listener:(NSXPCListener *)listener shouldAcceptNewConnection:(NSXPCConnection *)newConnection {
    // Configure bi-directional communication
    NSLog(@"*** [reprovisiond] :: shouldAcceptNewConnection recieved.");

    [newConnection setExportedInterface:[NSXPCInterface interfaceWithProtocol:@protocol(RPVDaemonProtocol)]];
    [newConnection setExportedObject:self];

    NSXPCConnection *previousConnection = self.xpcConnection;
    self.xpcConnection = nil;
    self.xpcConnectionGeneration++;
    [previousConnection invalidate];

    self.xpcConnection = newConnection;
    NSUInteger connectionGeneration = ++self.xpcConnectionGeneration;

    // State management for the main application
    // When it is e.g. killed, then the invalidation handler is called
    __weak RPVDaemonListener *weakSelf = self;
    newConnection.interruptionHandler = ^{
        [weakSelf _performOnMainThread:^{
            RPVDaemonListener *strongSelf = weakSelf;
            if (!strongSelf || strongSelf.xpcConnectionGeneration != connectionGeneration)
                return;

            NSLog(@"*** reprovisiond :: XPC interruption handler called");
            NSXPCConnection *interruptedConnection = strongSelf.xpcConnection;
            strongSelf.xpcConnection = nil;
            [interruptedConnection invalidate];
        }];
    };
    newConnection.invalidationHandler = ^{
        [weakSelf _performOnMainThread:^{
            RPVDaemonListener *strongSelf = weakSelf;
            if (!strongSelf || strongSelf.xpcConnectionGeneration != connectionGeneration)
                return;

            NSLog(@"*** reprovisiond :: XPC invalidation handler called");
            strongSelf.xpcConnection = nil;
        }];
    };

    newConnection.remoteObjectInterface = [NSXPCInterface interfaceWithProtocol:@protocol(RPVApplicationProtocol)];
    [newConnection resume];

    return YES;
}

- (void)applicationDidLaunch {
    if (![NSThread isMainThread]) {
        __weak RPVDaemonListener *weakSelf = self;
        [self _performOnMainThread:^{
            [weakSelf applicationDidLaunch];
        }];
        return;
    }

    [self.applicationLaunchRetryTimer invalidate];
    self.applicationLaunchRetryTimer = nil;
    self.applicationLaunchRetryAttempt = 0;

    if (!self.pendingXpcConnectionQueue || self.pendingXpcConnectionQueue.count == 0) {
        NSLog(@"*** reprovisiond :: No pending notifications");
        if (!self.activeSigningIdentifier)
            [self _releaseApplicationBackgroundAssertion];

        return;
    }

    NSLog(@"*** reprovisiond :: Forwarding pending notifications");

    // XPC setup confirms the PID is registered; acquire the assertion again here.
    [self _aquireApplicationBackgroundAssertion];

    for (NSNumber *number in self.pendingXpcConnectionQueue) {
        RPVApplicationNotification notification = [number unsignedIntegerValue];

        switch (notification) {
            case kNewSigningRoutine:
                [[self.xpcConnection remoteObjectProxy] daemonDidRequestNewBackgroundSigning];
                break;
            case kCheckForCredentials:
                [[self.xpcConnection remoteObjectProxy] daemonDidRequestCredentialsCheck];
                break;
            case kShowQueuedUpdate:
                [[self.xpcConnection remoteObjectProxy] daemonDidRequestQueuedNotification];
                break;
        }
    }

    [self.pendingXpcConnectionQueue removeAllObjects];
}

//////////////////////////////////////////////////////////////////////////
// Daemon protocol
//////////////////////////////////////////////////////////////////////////

- (void)applicationDidFinishTask {
    if (![NSThread isMainThread]) {
        [self _performOnMainThread:^{ [self applicationDidFinishTask]; }];
        return;
    }
    NSLog(@"*** [reprovisiond] :: applicationDidFinishTask recieved.");

    if (self.activeSigningIdentifier) {
        NSLog(@"*** [reprovisiond] :: Keeping execution lease: signing is still active");
        return;
    }
    [self _releaseApplicationBackgroundAssertion];
}

- (void)applicationRequestsSigningAssertionWithIdentifier:(NSString *)identifier {
    if (![NSThread isMainThread]) {
        [self _performOnMainThread:^{ [self applicationRequestsSigningAssertionWithIdentifier:identifier]; }];
        return;
    }
    if (![identifier isKindOfClass:NSString.class] || identifier.length == 0 || identifier.length > 128)
        return;
    self.activeSigningIdentifier = [identifier copy];
    [self _aquireApplicationBackgroundAssertion];
    if (self.applicationBackgroundAssertion)
        [self _acquireSigningPowerAssertion];
}

- (void)applicationDidFinishSigningWithIdentifier:(NSString *)identifier {
    if (![NSThread isMainThread]) {
        [self _performOnMainThread:^{ [self applicationDidFinishSigningWithIdentifier:identifier]; }];
        return;
    }
    if (!identifier || ![self.activeSigningIdentifier isEqual:identifier])
        return;
    self.activeSigningIdentifier = nil;
    [self _releaseApplicationBackgroundAssertion];
}

- (void)applicationRequestsSigningAssertion {
    if (![NSThread isMainThread]) {
        __weak RPVDaemonListener *weakSelf = self;
        [self _performOnMainThread:^{
            [weakSelf applicationRequestsSigningAssertion];
        }];
        return;
    }

    NSLog(@"*** [reprovisiond] :: applicationRequestsSigningAssertion received.");
    [self _aquireApplicationBackgroundAssertion];
}

- (void)applicationDidCompleteBackgroundSigningWithNetworkFailure:(BOOL)networkFailure {
    if (![NSThread isMainThread]) {
        __weak RPVDaemonListener *weakSelf = self;
        [self _performOnMainThread:^{
            [weakSelf applicationDidCompleteBackgroundSigningWithNetworkFailure:networkFailure];
        }];
        return;
    }

    RPVDaemonDebugLog(@"daemon.signing.completed", @{@"network_failure": networkFailure ? @YES : @NO,
                                                     @"network_reachable": self.networkReachable ? @YES : @NO});

    if (!networkFailure) {
        self.networkRetryAttempt = 0;
        return;
    }

    if (![self shouldAutomaticallyResign])
        return;

    if (!self.networkReachable) {
        // The network dropped: wait for the monitor instead of polling.
        NSLog(@"*** [reprovisiond] :: Signing failed without a network; waiting for connectivity.");
        self.signingPendingForNetwork = YES;
        return;
    }

    // The network looks up but requests still fail, so no event will arrive. Back off and retry.
    NSTimeInterval delay = [self _networkRetryDelayForAttempt:self.networkRetryAttempt];
    self.networkRetryAttempt++;
    RPVDaemonDebugLog(@"daemon.network.retry", @{@"delay_minutes": @(delay / 60.0), @"attempt": @(self.networkRetryAttempt)});
    NSLog(@"*** [reprovisiond] :: Signing failed despite a network; retrying in %.0f minutes (attempt %lu).", delay / 60.0, (unsigned long)self.networkRetryAttempt);
    [self _restartSigningTimerWithInterval:delay];
}

- (void)applicationRequestsDebuggingBackgroundSigning {
    NSLog(@"*** [reprovisiond] :: applicationRequestsDebuggingBackgroundSigning recieved.");

    // Start a new background routine now.
    [self _initiateNewSigningRoutine];
}

- (void)applicationRequestsPreferencesUpdate {
    if (![NSThread isMainThread]) {
        __weak RPVDaemonListener *weakSelf = self;
        [self _performOnMainThread:^{
            [weakSelf applicationRequestsPreferencesUpdate];
        }];
        return;
    }

    NSLog(@"*** [reprovisiond] :: applicationRequestsPreferencesUpdate recieved.");

    // Update our internal preferences from NSUserDefaults' shared suite.
    NSTimeInterval oldInterval = [self heartbeatTimerInterval];
    BOOL oldAutomaticResign = [self shouldAutomaticallyResign];
    BOOL oldTrueBackgroundResign = [self trueBgResign];
    [self reloadSettings];
    NSTimeInterval newInterval = [self heartbeatTimerInterval];
    BOOL newAutomaticResign = [self shouldAutomaticallyResign];
    BOOL newTrueBackgroundResign = [self trueBgResign];

    if (!newAutomaticResign) {
        [self _cancelSigningTimer];
        self.signingPendingForNetwork = NO;
        [self _cancelAllWakeTimer];
        return;
    }

    // Nothing is near its re-sign window: sleep until the first check of the next cycle.
    NSTimeInterval farSleep = [self _farSleepInterval];
    if (farSleep > 0) {
        NSLog(@"*** [reprovisiond] :: No app needs checking for %.1f hours.", farSleep / 3600.0);
        [self _restartSigningTimerWithInterval:farSleep];
        return;
    }

    // An app moved into its window (or the threshold changed) while a long sleep was scheduled.
    NSDate *scheduledFireDate = [self getPreferenceKey:@"nextFireDate"];
    if (scheduledFireDate && [scheduledFireDate timeIntervalSinceNow] > newInterval + 1.0) {
        [self _restartSigningTimerWithInterval:newInterval];
        return;
    }

    // Rebuild the timer when any background-signing setting changes.
    if (oldInterval != newInterval ||
        oldAutomaticResign != newAutomaticResign ||
        oldTrueBackgroundResign != newTrueBackgroundResign) {
        NSDate *storedFireDate = [self getPreferenceKey:@"nextFireDate"];
        NSTimeInterval remainingInterval = [storedFireDate timeIntervalSinceDate:[NSDate date]];
        if (oldInterval != newInterval || remainingInterval < 1.0)
            remainingInterval = newInterval;

        [self _restartSigningTimerWithInterval:remainingInterval];
    } else if (!self.signingTimer) {
        [self _restartSigningTimerWithInterval:newInterval];
    }
}

//////////////////////////////////////////////////////////////////////////
// notify.h stuff
//////////////////////////////////////////////////////////////////////////

- (void)setupNotifyPosts {
    int status;

    // Setup notifications for un/locking of the device.
    __weak RPVDaemonListener *weakSelf = self;
    status = notify_register_dispatch("com.apple.springboard.lockstate", &_lockstateToken, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0l), ^(int info) {
        uint64_t state = UINT64_MAX;
        notify_get_state(_lockstateToken, &state);

        if (state == 0) {
            [weakSelf sb_didUIUnlockNotification];
        }
        // else {
        //     [weakSelf sb_didUILockNotification];
        // }
    });

    // SpringBoard boot-up
    status = notify_register_dispatch("SBSpringBoardDidLaunchNotification", &_springboardBootToken, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0l), ^(int token) {
        // No state associated with this message.
        [weakSelf sb_didFinishLaunchingNotification];
    });

    // backboardd backlight changes
    status = notify_register_dispatch("com.apple.backboardd.backlight.changed", &_backboardBacklightChangedToken, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0l), ^(int token) {
        uint64_t state = UINT64_MAX;
        notify_get_state(_backboardBacklightChangedToken, &state);

        [weakSelf bb_backlightChanged:(int)state];
    });
}
@end
