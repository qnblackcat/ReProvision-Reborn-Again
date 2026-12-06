//
//  RPVNetworkPath.h
//
//  Header-only helpers for network reachability, shared by the app and the daemon.
//
//  Network.framework is resolved with dlopen/dlsym so neither target needs an extra
//  link flag, and the project's old deployment target does not matter: when the
//  framework is unavailable every helper fails open (assumes the network is up).
//

#ifndef RPVNetworkPath_h
#define RPVNetworkPath_h

#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <Network/Network.h>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunguarded-availability"
#pragma clang diagnostic ignored "-Wunguarded-availability-new"
#pragma clang diagnostic ignored "-Wunused-function"

typedef struct {
    __typeof__(&nw_path_monitor_create) create;
    __typeof__(&nw_path_monitor_set_queue) setQueue;
    __typeof__(&nw_path_monitor_set_update_handler) setHandler;
    __typeof__(&nw_path_monitor_start) start;
    __typeof__(&nw_path_monitor_cancel) cancel;
    __typeof__(&nw_path_get_status) status;
} RPVNetworkPathAPI;

/// The resolved Network.framework entry points, or NULL when unavailable.
static inline const RPVNetworkPathAPI *RPVNetworkPathGetAPI(void) {
    static RPVNetworkPathAPI api;
    static BOOL available = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *handle = dlopen("/System/Library/Frameworks/Network.framework/Network", RTLD_LAZY);
        if (!handle)
            return;

        api.create = (__typeof__(api.create))dlsym(handle, "nw_path_monitor_create");
        api.setQueue = (__typeof__(api.setQueue))dlsym(handle, "nw_path_monitor_set_queue");
        api.setHandler = (__typeof__(api.setHandler))dlsym(handle, "nw_path_monitor_set_update_handler");
        api.start = (__typeof__(api.start))dlsym(handle, "nw_path_monitor_start");
        api.cancel = (__typeof__(api.cancel))dlsym(handle, "nw_path_monitor_cancel");
        api.status = (__typeof__(api.status))dlsym(handle, "nw_path_get_status");

        available = api.create && api.setQueue && api.setHandler && api.start && api.cancel && api.status;
    });
    return available ? &api : NULL;
}

/// Starts a long-lived monitor. `handler` runs on `queue` with the current state each
/// time the path changes (and once right after start). Returns nil when unavailable.
/// Call RPVNetworkPathMonitorStop to cancel it.
static inline nw_path_monitor_t RPVNetworkPathMonitorStart(dispatch_queue_t queue, void (^handler)(BOOL reachable)) {
    const RPVNetworkPathAPI *api = RPVNetworkPathGetAPI();
    if (!api)
        return nil;

    void (^callback)(BOOL) = [handler copy];
    nw_path_monitor_t monitor = api->create();
    api->setQueue(monitor, queue);
    api->setHandler(monitor, ^(nw_path_t path) {
        callback(api->status(path) == nw_path_status_satisfied);
    });
    api->start(monitor);
    return monitor;
}

static inline void RPVNetworkPathMonitorStop(nw_path_monitor_t monitor) {
    const RPVNetworkPathAPI *api = RPVNetworkPathGetAPI();
    if (api && monitor)
        api->cancel(monitor);
}

/// Blocks the calling thread (never call on the main thread) until the network is
/// reachable or `timeout` seconds pass. Returns YES when reachable, and also when
/// Network.framework is unavailable.
static inline BOOL RPVNetworkWaitUntilReachable(NSTimeInterval timeout) {
    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
    dispatch_queue_t queue = dispatch_queue_create("jp.soh.reprovision.network-check", DISPATCH_QUEUE_SERIAL);

    nw_path_monitor_t monitor = RPVNetworkPathMonitorStart(queue, ^(BOOL reachable) {
        if (reachable)
            dispatch_semaphore_signal(semaphore);
    });
    if (!monitor)
        return YES;

    long result = dispatch_semaphore_wait(semaphore, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC)));
    RPVNetworkPathMonitorStop(monitor);
    return result == 0;
}

/// YES when the error (or any underlying error) means the network itself failed, as
/// opposed to Apple rejecting the request. Only these are worth retrying quickly.
static inline BOOL RPVErrorIsNetworkFailure(NSError *error) {
    for (int depth = 0; depth < 5 && [error isKindOfClass:[NSError class]]; depth++) {
        if ([error.domain isEqualToString:NSURLErrorDomain]) {
            switch (error.code) {
                case NSURLErrorNotConnectedToInternet:
                case NSURLErrorTimedOut:
                case NSURLErrorNetworkConnectionLost:
                case NSURLErrorCannotFindHost:
                case NSURLErrorCannotConnectToHost:
                case NSURLErrorDNSLookupFailed:
                case NSURLErrorInternationalRoamingOff:
                case NSURLErrorDataNotAllowed:
                    return YES;
                default:
                    break;
            }
        }
        error = error.userInfo[NSUnderlyingErrorKey];
    }
    return NO;
}

#pragma clang diagnostic pop

#endif /* RPVNetworkPath_h */
