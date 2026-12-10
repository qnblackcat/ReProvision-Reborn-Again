//
//  RPVDaemonDebugLog.h
//
//  Appends the daemon's scheduling decisions to the same debug log the app writes
//  (one JSON object per line), so they can be checked without a working syslog.
//  Only active while the "Debug Log" switch is on.
//

#ifndef RPVDaemonDebugLog_h
#define RPVDaemonDebugLog_h

#import <Foundation/Foundation.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

// Keep the path and size cap in step with RPVLoginImpl.
static const char *const RPVDaemonDebugLogPath = "/var/mobile/Documents/ReProvision-2FA-Debug.log";
static const char *const RPVDaemonDebugLogOldPath = "/var/mobile/Documents/ReProvision-2FA-Debug.log.old";
static const off_t RPVDaemonDebugLogMaximumBytes = 512 * 1024;

static inline BOOL RPVDaemonDebugLogEnabled(void) {
    CFStringRef domain = CFSTR("jp.soh.reprovision.ios");
    CFPreferencesSynchronize(domain, CFSTR("mobile"), kCFPreferencesCurrentHost);
    id value = CFBridgingRelease(CFPreferencesCopyValue(CFSTR("RPV2FADiagnosticsUserEnabled"), domain, CFSTR("mobile"), kCFPreferencesCurrentHost));
    return [value respondsToSelector:@selector(boolValue)] && [value boolValue];
}

/// Local time with offset, readable without converting epoch values by hand.
static inline NSString *RPVDaemonDebugDate(NSDate *date) {
    if (![date isKindOfClass:[NSDate class]])
        return @"none";

    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.locale = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.dateFormat = @"yyyy-MM-dd HH:mm:ss Z";
    return [formatter stringFromDate:date];
}

static inline void RPVDaemonDebugLog(NSString *event, NSDictionary *fields) {
    if (!RPVDaemonDebugLogEnabled())
        return;

    NSDate *now = [NSDate date];
    NSMutableDictionary *record = [NSMutableDictionary dictionaryWithDictionary:fields ?: @{}];
    record[@"event"] = event;
    record[@"time"] = RPVDaemonDebugDate(now);
    record[@"time_unix_ms"] = @((long long)(now.timeIntervalSince1970 * 1000.0));

    if (![NSJSONSerialization isValidJSONObject:record])
        return;
    NSData *json = [NSJSONSerialization dataWithJSONObject:record options:0 error:nil];
    if (!json)
        return;
    NSMutableData *line = [json mutableCopy];
    [line appendBytes:"\n" length:1];

    struct stat info;
    if (lstat(RPVDaemonDebugLogPath, &info) == 0 && info.st_size > RPVDaemonDebugLogMaximumBytes)
        rename(RPVDaemonDebugLogPath, RPVDaemonDebugLogOldPath);

    // The daemon is root and the directory belongs to mobile: never follow a symlink,
    // and hand a newly created file to mobile so the app can keep appending to it.
    int fd = open(RPVDaemonDebugLogPath, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW, 0644);
    if (fd < 0)
        return;
    if (fstat(fd, &info) == 0 && S_ISREG(info.st_mode)) {
        if (info.st_uid == 0 && geteuid() == 0)
            fchown(fd, 501, 501);
        write(fd, line.bytes, line.length);
    }
    close(fd);
}

#endif /* RPVDaemonDebugLog_h */
