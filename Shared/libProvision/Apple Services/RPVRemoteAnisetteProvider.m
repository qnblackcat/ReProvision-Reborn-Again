#import "RPVRemoteAnisetteProvider.h"

#import <corecrypto/ccdigest.h>
#import <corecrypto/ccsha2.h>
#import <CommonCrypto/CommonDigest.h>
#import <Security/Security.h>

NSString *const RPVAnisetteServerPreferenceKey = @"anisetteServer";
NSString *const RPVAnisetteCustomServerPreferenceKey = @"anisetteCustomServer";
NSString *const RPVAnisetteCustomServerValue = @"custom";
NSString *const RPVAnisetteAuthKitValue = @"authkit";
// Mac anisette server. The previous default, mac-ani.jkcoxson.com, serves an
// identity Apple answers with 503.
NSString *const RPVAnisetteDefaultServer = @"ani3.stikstore.app";

// Must match RPVGrandSlamUserAgent in RPVLoginImpl.m.
static NSString *const RPVGrandSlamUserAgent = @"AuthKit/1 (Macintosh; OS X 26.5.2) (com.apple.dt.Xcode/26.0)";

static NSString *const RPVAnisetteErrorDomain = @"jp.soh.reprovision.anisette";
static NSString *const RPVAnisetteUUIDKey = @"RPVAnisetteLocalUserUUID";
// ADI identities belong to the server that provisioned them, so they are
// stored per server: "<prefix>.<host>".
static NSString *const RPVAnisetteProvisioningKeyPrefix = @"RPVAnisetteProvisioningInfo";
static NSString *const RPVAnisetteRoutingInfoKeyPrefix = @"RPVAnisetteRoutingInfo";
static NSString *const RPVAnisetteStateDidResetNotification = @"RPVAnisetteStateDidResetNotification";
static const NSInteger RPVAnisetteIdentityRejectedError = 20;

static NSError *RPVAnisetteError(NSInteger code, NSString *description) {
    return [NSError errorWithDomain:RPVAnisetteErrorDomain
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: description ?: @"Anisette request failed"}];
}

// Accepts "host", "host:port/path" or a full https URL; returns nil if invalid.
static NSString *RPVAnisetteNormalizedServerURL(id value) {
    if (![value isKindOfClass:[NSString class]]) return nil;
    NSString *string = [value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (string.length == 0) return nil;
    if ([string rangeOfString:@"://"].location == NSNotFound) {
        string = [@"https://" stringByAppendingString:string];
    }
    NSURLComponents *components = [NSURLComponents componentsWithString:string];
    if (components.host.length == 0 ||
        !([components.scheme isEqualToString:@"https"] || [components.scheme isEqualToString:@"http"])) {
        return nil;
    }
    components.query = nil;
    components.fragment = nil;
    while ([components.path hasSuffix:@"/"]) {
        components.path = [components.path substringToIndex:components.path.length - 1];
    }
    return components.string;
}

static NSString *RPVAnisetteClientInfo(NSDictionary *response) {
    if (![response isKindOfClass:NSDictionary.class]) return nil;
    id clientInfo = response[@"client_info"] ?: response[@"clientInfo"];
    return [clientInfo isKindOfClass:NSString.class] && [clientInfo length] > 0 ? clientInfo : nil;
}

// Identifies a server in storage keys, e.g. "mac-ani.jkcoxson.com".
static NSString *RPVAnisetteServerStorageName(NSString *serverURL) {
    NSURLComponents *components = [NSURLComponents componentsWithString:serverURL];
    NSString *name = components.host ?: serverURL;
    if (components.port) name = [name stringByAppendingFormat:@":%@", components.port];
    if (components.path.length > 0) name = [name stringByAppendingString:components.path];
    return name;
}

static NSString *RPVAnisetteProvisioningKey(NSString *serverURL) {
    return [NSString stringWithFormat:@"%@.%@", RPVAnisetteProvisioningKeyPrefix, RPVAnisetteServerStorageName(serverURL)];
}

static NSString *RPVAnisetteRoutingInfoKey(NSString *serverURL) {
    return [NSString stringWithFormat:@"%@.%@", RPVAnisetteRoutingInfoKeyPrefix, RPVAnisetteServerStorageName(serverURL)];
}

static NSString *RPVSHA256String(NSString *string) {
    NSData *data = [string dataUsingEncoding:NSUTF8StringEncoding];
    const struct ccdigest_info *digestInfo = ccsha256_di();
    unsigned char digest[digestInfo->output_size];
    ccdigest(digestInfo, data.length, data.bytes, digest);

    NSMutableString *result = [NSMutableString stringWithCapacity:digestInfo->output_size * 2];
    for (size_t index = 0; index < digestInfo->output_size; index++) {
        [result appendFormat:@"%02X", digest[index]];
    }
    return result;
}

#pragma mark - WebSocket client

typedef void (^RPVWebSocketErrorBlock)(NSError *_Nullable error);
typedef void (^RPVWebSocketMessageBlock)(NSString *_Nullable message, NSError *_Nullable error);

static NSString *const RPVWebSocketGUID = @"258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

/**
 Minimal text-only WebSocket client for the anisette provisioning session.
 iOS 13+ wraps NSURLSessionWebSocketTask. Older systems have no system
 WebSocket API, so they use a small RFC 6455 client over CFStream (TLS).
 */
@interface RPVWebSocketClient : NSObject <NSStreamDelegate, NSURLSessionWebSocketDelegate>
- (instancetype)initWithURL:(NSURL *)URL;
- (void)openWithCompletion:(RPVWebSocketErrorBlock)completion;
- (void)sendString:(NSString *)string completion:(RPVWebSocketErrorBlock)completion;
- (void)receiveStringWithCompletion:(RPVWebSocketMessageBlock)completion;
- (void)close;
@end

@implementation RPVWebSocketClient {
    NSURL *_URL;
    RPVWebSocketErrorBlock _openCompletion;
    BOOL _legacy;

    // iOS 13+
    NSURLSession *_session;
    id _task;

    // iOS 11-12. Everything below is only touched on _thread.
    NSThread *_thread;
    volatile BOOL _stop;
    NSInputStream *_input;
    NSOutputStream *_output;
    NSMutableData *_readBuffer;
    NSMutableData *_writeBuffer;
    NSMutableData *_fragments;
    NSString *_key;
    BOOL _handshakeDone;
    NSUInteger _queuedBytes;
    NSUInteger _writtenBytes;
    NSMutableArray<RPVWebSocketMessageBlock> *_receivers;
    NSMutableArray<NSString *> *_inbox;
    NSMutableArray<NSDictionary *> *_sendWaiters;
    NSError *_failure;
}

- (instancetype)initWithURL:(NSURL *)URL {
    self = [super init];
    if (self) {
        _URL = URL;
    }
    return self;
}

#pragma mark Open / close

- (void)openWithCompletion:(RPVWebSocketErrorBlock)completion {
    @synchronized (self) {
        _openCompletion = [completion copy];
    }

    if (@available(iOS 13.0, *)) {
        NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        configuration.timeoutIntervalForRequest = 20.0;
        configuration.timeoutIntervalForResource = 60.0;
        configuration.waitsForConnectivity = YES;
        _session = [NSURLSession sessionWithConfiguration:configuration delegate:self delegateQueue:nil];
        NSURLSessionWebSocketTask *task = [_session webSocketTaskWithURL:_URL];
        _task = task;
        [task resume];
    } else {
        _legacy = YES;
        _readBuffer = [NSMutableData data];
        _writeBuffer = [NSMutableData data];
        _receivers = [NSMutableArray array];
        _inbox = [NSMutableArray array];
        _sendWaiters = [NSMutableArray array];
        _thread = [[NSThread alloc] initWithTarget:self selector:@selector(_threadMain) object:nil];
        _thread.name = @"jp.soh.reprovision.websocket";
        [_thread start];
        [self _onThread:^{ [self _startConnection]; }];
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20.0 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [self _finishOpenWithError:[NSError errorWithDomain:NSURLErrorDomain
                                                       code:NSURLErrorTimedOut
                                                   userInfo:@{NSLocalizedDescriptionKey: @"The anisette provisioning socket timed out"}]];
    });
}

- (void)_finishOpenWithError:(NSError *)error {
    RPVWebSocketErrorBlock block = nil;
    @synchronized (self) {
        block = _openCompletion;
        _openCompletion = nil;
    }
    if (!block) return;
    if (error) [self close];
    block(error);
}

- (void)close {
    if (_legacy) {
        [self _onThread:^{ [self _teardown]; }];
        return;
    }
    if (@available(iOS 13.0, *)) {
        NSURLSessionWebSocketTask *task = _task;
        _task = nil;
        [task cancelWithCloseCode:NSURLSessionWebSocketCloseCodeNormalClosure reason:nil];
        [_session invalidateAndCancel];
        _session = nil;
    }
}

#pragma mark Send / receive

- (void)sendString:(NSString *)string completion:(RPVWebSocketErrorBlock)completion {
    if (_legacy) {
        if (_stop) {
            if (completion) completion(RPVAnisetteError(16, @"The anisette provisioning socket is closed"));
            return;
        }
        [self _onThread:^{
            if (self->_failure) {
                if (completion) completion(self->_failure);
                return;
            }
            [self _enqueueFrameWithOpcode:0x1
                                  payload:[string dataUsingEncoding:NSUTF8StringEncoding]
                               completion:completion];
        }];
        return;
    }
    if (@available(iOS 13.0, *)) {
        NSURLSessionWebSocketTask *task = _task;
        if (!task) {
            if (completion) completion(RPVAnisetteError(16, @"The anisette provisioning socket is closed"));
            return;
        }
        [task sendMessage:[[NSURLSessionWebSocketMessage alloc] initWithString:string]
        completionHandler:^(NSError *error) { if (completion) completion(error); }];
    }
}

- (void)receiveStringWithCompletion:(RPVWebSocketMessageBlock)completion {
    if (_legacy) {
        if (_stop) {
            completion(nil, _failure ?: RPVAnisetteError(5, @"The anisette provisioning session ended early"));
            return;
        }
        [self _onThread:^{
            if (self->_inbox.count > 0) {
                NSString *message = self->_inbox.firstObject;
                [self->_inbox removeObjectAtIndex:0];
                completion(message, nil);
            } else if (self->_failure) {
                completion(nil, self->_failure);
            } else {
                [self->_receivers addObject:[completion copy]];
            }
        }];
        return;
    }
    if (@available(iOS 13.0, *)) {
        NSURLSessionWebSocketTask *task = _task;
        if (!task) {
            completion(nil, RPVAnisetteError(5, @"The anisette provisioning session ended early"));
            return;
        }
        [task receiveMessageWithCompletionHandler:^(NSURLSessionWebSocketMessage *message, NSError *error) {
            if (error || !message) {
                completion(nil, error ?: RPVAnisetteError(5, @"The anisette provisioning session ended early"));
                return;
            }
            NSString *string = message.string;
            if (!string && message.data) {
                string = [[NSString alloc] initWithData:message.data encoding:NSUTF8StringEncoding];
            }
            completion(string, string ? nil : RPVAnisetteError(6, @"The anisette provider returned invalid data"));
        }];
    }
}

#pragma mark NSURLSessionWebSocketDelegate (iOS 13+)

- (void)URLSession:(NSURLSession *)session
      webSocketTask:(NSURLSessionWebSocketTask *)webSocketTask
 didOpenWithProtocol:(NSString *)protocol API_AVAILABLE(ios(13.0)) {
    [self _finishOpenWithError:nil];
}

- (void)URLSession:(NSURLSession *)session
      webSocketTask:(NSURLSessionWebSocketTask *)webSocketTask
  didCloseWithCode:(NSURLSessionWebSocketCloseCode)closeCode
             reason:(NSData *)reason API_AVAILABLE(ios(13.0)) {
    [self _finishOpenWithError:RPVAnisetteError(16, @"The anisette provisioning socket closed before it was ready")];
}

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
didCompleteWithError:(NSError *)error {
    if (error) {
        [self _finishOpenWithError:error];
    }
}

#pragma mark Legacy socket thread

- (void)_threadMain {
    @autoreleasepool {
        NSRunLoop *loop = [NSRunLoop currentRunLoop];
        [loop addPort:[NSMachPort port] forMode:NSDefaultRunLoopMode];
        while (!_stop && [loop runMode:NSDefaultRunLoopMode beforeDate:[NSDate distantFuture]]) {
        }
    }
}

- (void)_onThread:(dispatch_block_t)block {
    if (!_thread || _stop) return;
    [self performSelector:@selector(_runBlock:) onThread:_thread withObject:[block copy] waitUntilDone:NO];
}

- (void)_runBlock:(dispatch_block_t)block {
    block();
}

- (void)_startConnection {
    NSString *host = _URL.host;
    NSInteger port = _URL.port ? _URL.port.integerValue : 443;

    CFReadStreamRef readStream = NULL;
    CFWriteStreamRef writeStream = NULL;
    CFStreamCreatePairWithSocketToHost(kCFAllocatorDefault, (__bridge CFStringRef)host, (UInt32)port,
                                       &readStream, &writeStream);
    if (!readStream || !writeStream) {
        if (readStream) CFRelease(readStream);
        if (writeStream) CFRelease(writeStream);
        [self _failWithError:RPVAnisetteError(16, @"Could not open a connection to the anisette server")];
        return;
    }
    _input = CFBridgingRelease(readStream);
    _output = CFBridgingRelease(writeStream);
    [_input setProperty:NSStreamSocketSecurityLevelNegotiatedSSL forKey:NSStreamSocketSecurityLevelKey];
    [_output setProperty:NSStreamSocketSecurityLevelNegotiatedSSL forKey:NSStreamSocketSecurityLevelKey];

    uint8_t keyBytes[16];
    if (SecRandomCopyBytes(kSecRandomDefault, sizeof(keyBytes), keyBytes) != errSecSuccess) {
        arc4random_buf(keyBytes, sizeof(keyBytes));
    }
    _key = [[NSData dataWithBytes:keyBytes length:sizeof(keyBytes)] base64EncodedStringWithOptions:0];

    NSString *path = _URL.path.length > 0 ? _URL.path : @"/";
    if (_URL.query.length > 0) path = [path stringByAppendingFormat:@"?%@", _URL.query];
    NSString *hostHeader = (_URL.port && port != 443) ? [NSString stringWithFormat:@"%@:%ld", host, (long)port] : host;
    NSString *request = [NSString stringWithFormat:
        @"GET %@ HTTP/1.1\r\nHost: %@\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
        @"Sec-WebSocket-Key: %@\r\nSec-WebSocket-Version: 13\r\n\r\n", path, hostHeader, _key];
    NSData *requestData = [request dataUsingEncoding:NSUTF8StringEncoding];
    [_writeBuffer appendData:requestData];
    _queuedBytes += requestData.length;

    NSRunLoop *loop = [NSRunLoop currentRunLoop];
    for (NSStream *stream in @[_input, _output]) {
        stream.delegate = self;
        [stream scheduleInRunLoop:loop forMode:NSDefaultRunLoopMode];
        [stream open];
    }
}

- (void)stream:(NSStream *)stream handleEvent:(NSStreamEvent)event {
    if (_stop) return;
    switch (event) {
        case NSStreamEventHasBytesAvailable:
            [self _readAvailable];
            break;
        case NSStreamEventHasSpaceAvailable:
            [self _flush];
            break;
        case NSStreamEventErrorOccurred:
            [self _failWithError:stream.streamError ?: RPVAnisetteError(16, @"The anisette provisioning socket failed")];
            break;
        case NSStreamEventEndEncountered:
            [self _failWithError:RPVAnisetteError(16, @"The anisette provisioning socket closed unexpectedly")];
            break;
        default:
            break;
    }
}

- (void)_readAvailable {
    uint8_t buffer[4096];
    while (!_stop && _input.hasBytesAvailable) {
        NSInteger count = [_input read:buffer maxLength:sizeof(buffer)];
        if (count < 0) {
            [self _failWithError:_input.streamError ?: RPVAnisetteError(16, @"The anisette provisioning socket failed")];
            return;
        }
        if (count == 0) break;
        [_readBuffer appendBytes:buffer length:(NSUInteger)count];
    }
    [self _processReadBuffer];
}

- (void)_flush {
    while (!_stop && _writeBuffer.length > 0 && _output.hasSpaceAvailable) {
        NSInteger count = [_output write:_writeBuffer.bytes maxLength:_writeBuffer.length];
        if (count < 0) {
            [self _failWithError:_output.streamError ?: RPVAnisetteError(16, @"The anisette provisioning socket failed")];
            return;
        }
        if (count == 0) break;
        [_writeBuffer replaceBytesInRange:NSMakeRange(0, (NSUInteger)count) withBytes:NULL length:0];
        _writtenBytes += (NSUInteger)count;
    }

    NSArray *waiters = [_sendWaiters copy];
    for (NSDictionary *waiter in waiters) {
        if ([waiter[@"offset"] unsignedIntegerValue] <= _writtenBytes) {
            [_sendWaiters removeObject:waiter];
            ((RPVWebSocketErrorBlock)waiter[@"block"])(nil);
        }
    }
}

- (BOOL)_validateHandshakeResponse:(NSString *)head {
    NSArray<NSString *> *lines = [head componentsSeparatedByString:@"\r\n"];
    if (lines.count == 0 || ![lines[0] hasPrefix:@"HTTP/1.1 101"]) return NO;

    NSData *input = [[_key stringByAppendingString:RPVWebSocketGUID] dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char digest[CC_SHA1_DIGEST_LENGTH];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CC_SHA1(input.bytes, (CC_LONG)input.length, digest);
#pragma clang diagnostic pop
    NSString *expected = [[NSData dataWithBytes:digest length:sizeof(digest)] base64EncodedStringWithOptions:0];

    for (NSString *line in lines) {
        NSRange colon = [line rangeOfString:@":"];
        if (colon.location == NSNotFound) continue;
        NSString *name = [[line substringToIndex:colon.location] lowercaseString];
        NSString *value = [[line substringFromIndex:colon.location + 1]
                           stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if ([name isEqualToString:@"sec-websocket-accept"]) {
            return [value isEqualToString:expected];
        }
    }
    return NO;
}

- (void)_processReadBuffer {
    if (!_handshakeDone) {
        NSData *terminator = [@"\r\n\r\n" dataUsingEncoding:NSASCIIStringEncoding];
        NSRange range = [_readBuffer rangeOfData:terminator options:0 range:NSMakeRange(0, _readBuffer.length)];
        if (range.location == NSNotFound) {
            if (_readBuffer.length > 16384) {
                [self _failWithError:RPVAnisetteError(16, @"Invalid WebSocket handshake response")];
            }
            return;
        }
        NSString *head = [[NSString alloc] initWithData:[_readBuffer subdataWithRange:NSMakeRange(0, range.location)]
                                               encoding:NSISOLatin1StringEncoding];
        [_readBuffer replaceBytesInRange:NSMakeRange(0, NSMaxRange(range)) withBytes:NULL length:0];
        if (![self _validateHandshakeResponse:head]) {
            [self _failWithError:RPVAnisetteError(16, @"The anisette server refused the WebSocket upgrade")];
            return;
        }
        _handshakeDone = YES;
        [self _finishOpenWithError:nil];
    }

    while (!_stop && [self _parseFrame]) {
    }
}

- (BOOL)_parseFrame {
    NSUInteger length = _readBuffer.length;
    const uint8_t *bytes = _readBuffer.bytes;
    if (length < 2) return NO;

    BOOL fin = (bytes[0] & 0x80) != 0;
    uint8_t opcode = bytes[0] & 0x0F;
    BOOL masked = (bytes[1] & 0x80) != 0;
    uint64_t payloadLength = bytes[1] & 0x7F;
    NSUInteger offset = 2;

    if (payloadLength == 126) {
        if (length < 4) return NO;
        payloadLength = ((uint64_t)bytes[2] << 8) | bytes[3];
        offset = 4;
    } else if (payloadLength == 127) {
        if (length < 10) return NO;
        payloadLength = 0;
        for (int index = 2; index < 10; index++) payloadLength = (payloadLength << 8) | bytes[index];
        offset = 10;
    }
    if (payloadLength > 4 * 1024 * 1024) {
        [self _failWithError:RPVAnisetteError(6, @"The anisette provider returned invalid data")];
        return NO;
    }

    uint8_t mask[4] = {0, 0, 0, 0};
    if (masked) {
        if (length < offset + 4) return NO;
        memcpy(mask, bytes + offset, 4);
        offset += 4;
    }
    if (length < offset + payloadLength) return NO;

    NSMutableData *payload = [NSMutableData dataWithBytes:bytes + offset length:(NSUInteger)payloadLength];
    if (masked) {
        uint8_t *payloadBytes = payload.mutableBytes;
        for (NSUInteger index = 0; index < payload.length; index++) payloadBytes[index] ^= mask[index % 4];
    }
    [_readBuffer replaceBytesInRange:NSMakeRange(0, offset + (NSUInteger)payloadLength) withBytes:NULL length:0];

    switch (opcode) {
        case 0x0:
        case 0x1:
        case 0x2:
            if (opcode != 0x0) {
                _fragments = payload;
            } else {
                [_fragments appendData:payload];
            }
            if (fin && _fragments) {
                NSString *message = [[NSString alloc] initWithData:_fragments encoding:NSUTF8StringEncoding];
                _fragments = nil;
                [self _deliverMessage:message];
            }
            return YES;
        case 0x8:
            [self _failWithError:RPVAnisetteError(16, @"The anisette provisioning socket was closed by the server")];
            return NO;
        case 0x9:
            [self _enqueueFrameWithOpcode:0xA payload:payload completion:nil];
            return YES;
        default:
            return YES;
    }
}

- (void)_deliverMessage:(NSString *)message {
    if (!message) {
        [self _failWithError:RPVAnisetteError(6, @"The anisette provider returned invalid data")];
        return;
    }
    if (_receivers.count > 0) {
        RPVWebSocketMessageBlock block = _receivers.firstObject;
        [_receivers removeObjectAtIndex:0];
        block(message, nil);
    } else {
        [_inbox addObject:message];
    }
}

- (void)_enqueueFrameWithOpcode:(uint8_t)opcode payload:(NSData *)payload completion:(RPVWebSocketErrorBlock)completion {
    NSMutableData *frame = [NSMutableData data];
    uint8_t first = 0x80 | opcode;
    [frame appendBytes:&first length:1];

    NSUInteger count = payload.length;
    if (count < 126) {
        uint8_t second = 0x80 | (uint8_t)count;
        [frame appendBytes:&second length:1];
    } else if (count <= 0xFFFF) {
        uint8_t header[3] = {0x80 | 126, (uint8_t)(count >> 8), (uint8_t)(count & 0xFF)};
        [frame appendBytes:header length:3];
    } else {
        uint8_t header[9] = {0x80 | 127, 0, 0, 0, 0,
                             (uint8_t)(count >> 24), (uint8_t)(count >> 16), (uint8_t)(count >> 8), (uint8_t)count};
        [frame appendBytes:header length:9];
    }

    uint8_t mask[4];
    if (SecRandomCopyBytes(kSecRandomDefault, sizeof(mask), mask) != errSecSuccess) {
        arc4random_buf(mask, sizeof(mask));
    }
    [frame appendBytes:mask length:4];
    NSMutableData *masked = [payload mutableCopy];
    uint8_t *maskedBytes = masked.mutableBytes;
    for (NSUInteger index = 0; index < masked.length; index++) maskedBytes[index] ^= mask[index % 4];
    [frame appendData:masked];

    [_writeBuffer appendData:frame];
    _queuedBytes += frame.length;
    if (completion) {
        [_sendWaiters addObject:@{@"offset": @(_queuedBytes), @"block": [completion copy]}];
    }
    [self _flush];
}

- (void)_failWithError:(NSError *)error {
    if (!_failure) _failure = error;
    [self _finishOpenWithError:error];
    [self _teardown];
}

- (void)_teardown {
    if (_stop) return;
    NSError *error = _failure ?: RPVAnisetteError(16, @"The anisette provisioning socket closed");

    for (NSStream *stream in @[_input ?: [NSNull null], _output ?: [NSNull null]]) {
        if (![stream isKindOfClass:[NSStream class]]) continue;
        stream.delegate = nil;
        [stream removeFromRunLoop:[NSRunLoop currentRunLoop] forMode:NSDefaultRunLoopMode];
        [stream close];
    }
    _input = nil;
    _output = nil;

    NSArray *receivers = [_receivers copy];
    NSArray *waiters = [_sendWaiters copy];
    [_receivers removeAllObjects];
    [_sendWaiters removeAllObjects];
    _stop = YES;

    for (RPVWebSocketMessageBlock block in receivers) block(nil, error);
    for (NSDictionary *waiter in waiters) ((RPVWebSocketErrorBlock)waiter[@"block"])(error);
}

@end

@interface RPVRemoteAnisetteProvider ()
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) NSUUID *localUserUUID;
@property (nonatomic, copy) NSString *localUserID;
@property (nonatomic, copy) NSString *serverURL;
@property (nonatomic, copy) NSString *clientInfo;
@property (nonatomic, copy, readwrite) NSString *userAgent;
@property (nonatomic, copy) NSData *cachedProvisioningInfo;
@property (nonatomic, copy) NSString *cachedRoutingInfo;
@end

@implementation RPVRemoteAnisetteProvider

- (instancetype)init {
    self = [super init];
    if (self) {
        NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        configuration.timeoutIntervalForRequest = 20.0;
        configuration.timeoutIntervalForResource = 60.0;
        configuration.waitsForConnectivity = YES;
        self.session = [NSURLSession sessionWithConfiguration:configuration delegate:nil delegateQueue:nil];

        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        NSString *uuidString = [defaults stringForKey:RPVAnisetteUUIDKey];
        self.localUserUUID = uuidString ? [[NSUUID alloc] initWithUUIDString:uuidString] : nil;
        if (!self.localUserUUID) {
            self.localUserUUID = [NSUUID UUID];
            [defaults setObject:self.localUserUUID.UUIDString forKey:RPVAnisetteUUIDKey];
        }
        self.localUserID = RPVSHA256String(self.localUserUUID.UUIDString);

        // A cached ADI identity may already have a persisted GS token bound to
        // it from an earlier app launch. Treat it as pinned by default; a new
        // user-initiated login explicitly unpins it before GrandSlam starts.
        [self useCurrentServer];
        self.identityPinned = self.cachedProvisioningInfo.length > 0 && self.cachedRoutingInfo.length > 0;

        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(storedStateDidReset:)
                                                     name:RPVAnisetteStateDidResetNotification
                                                   object:nil];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

+ (NSArray<NSDictionary<NSString *, NSString *> *> *)serverOptions {
    // "name" is the short label; "title" adds the address for the pickers.
    NSArray *servers = @[
        @[@"mac-ani.jkcoxson.com", @"Jkcoxson (Mac)"],
        @[@"new.ani.sidestore.io", @"SideStore (Mac)"],
        @[RPVAnisetteDefaultServer, @"StikStore (Mac)"],
        @[@"ani.iloader.app", @"iloader"],
        @[@"ani.sidestore.io", @"SideStore (.io)"],
        @[@"ani.sidestore.app", @"SideStore (.app)"],
        @[@"ani.sidestore.zip", @"SideStore (.zip)"],
        @[@"ani.846969.xyz", @"SideStore (.xyz)"],
    ];
    NSMutableArray *options = [NSMutableArray array];
    for (NSArray *server in servers) {
        [options addObject:@{@"value": server[0], @"name": server[1],
                             @"title": [NSString stringWithFormat:@"%@ · %@", server[1], server[0]]}];
    }
    [options addObject:@{@"value": RPVAnisetteCustomServerValue, @"name": @"Custom", @"title": @"Custom"}];
    return options;
}

+ (BOOL)supportsServerSelection {
    // This branch targets iOS 11-13, where the device's own AuthKit anisette is
    // no longer accepted by Apple, so a server is always used.
    return YES;
}

// Sends a GrandSlam "init" for a made-up account with the server's identity and
// no Apple ID. Apple answers 503 at its front door to identities it blocks. It
// also drops connections or answers 503 now and then, so those are retried, and
// only a 5xx on the last attempt counts as blocked.
+ (void)_probeAppleWithClientInfo:(NSString *)clientInfo
                        userAgent:(NSString *)userAgent
                    configuration:(NSURLSessionConfiguration *)configuration
                         attempts:(NSUInteger)attempts
                       completion:(void (^)(BOOL accepted))completion {
    uint8_t bytes[256];
    arc4random_buf(bytes, sizeof(bytes));
    NSDictionary *body = @{
        @"Header": @{@"Version": @"1.0.1"},
        @"Request": @{
            @"o": @"init",
            @"u": @"probe@example.invalid",
            @"ps": @[@"s2k", @"s2k_fo"],
            @"A2k": [NSData dataWithBytes:bytes length:sizeof(bytes)],
            @"cpd": @{
                @"bootstrap": @YES, @"icscrec": @YES, @"loc": @"en_US",
                @"pbe": @NO, @"prkgen": @YES, @"svct": @"iCloud",
                @"X-MMe-Client-Info": clientInfo
            }
        }
    };

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:
        [NSURL URLWithString:@"https://gsa.apple.com/grandslam/GsService2"]];
    request.HTTPMethod = @"POST";
    request.HTTPBody = [NSPropertyListSerialization dataWithPropertyList:body
                                                                  format:NSPropertyListXMLFormat_v1_0
                                                                 options:0
                                                                   error:nil];
    [request setValue:clientInfo forHTTPHeaderField:@"X-MMe-Client-Info"];
    [request setValue:userAgent forHTTPHeaderField:@"User-Agent"];
    [request setValue:@"text/x-xml-plist" forHTTPHeaderField:@"Content-Type"];
    [request setValue:@"*/*" forHTTPHeaderField:@"Accept"];

    // Own session: the caller may invalidate its session at any moment, and
    // creating a task on an invalidated session throws.
    NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration];
    [[session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class]
            ? ((NSHTTPURLResponse *)response).statusCode : 0;
        BOOL serverError = !error && status >= 500;
        if ((error || serverError) && attempts > 1) {
            [self _probeAppleWithClientInfo:clientInfo
                                  userAgent:userAgent
                              configuration:configuration
                                   attempts:attempts - 1
                                 completion:completion];
            return;
        }
        // A dropped connection says nothing about the identity.
        completion(!serverError);
    }] resume];
    [session finishTasksAndInvalidate];
}

+ (void)checkServer:(NSString *)server
       usingSession:(NSURLSession *)session
         probeCache:(NSMutableDictionary *)probeCache
         completion:(void (^)(BOOL))completion {
    NSString *serverURL = RPVAnisetteNormalizedServerURL(server);
    NSURL *URL = serverURL ? [NSURL URLWithString:[serverURL stringByAppendingString:@"/v3/client_info"]] : nil;
    if (URL.host.length == 0) {
        completion(NO);
        return;
    }

    NSURLSessionConfiguration *configuration = session.configuration;
    [[session dataTaskWithURL:URL completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSHTTPURLResponse *HTTPResponse = [response isKindOfClass:NSHTTPURLResponse.class]
            ? (NSHTTPURLResponse *)response : nil;
        if (error || data.length == 0 || HTTPResponse.statusCode != 200) {
            completion(NO);
            return;
        }

        NSDictionary *JSON = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        NSString *clientInfo = RPVAnisetteClientInfo(JSON);
        if (!clientInfo) {
            completion(NO);
            return;
        }
        // Sign-in falls back to the same User-Agent when the server has none.
        id userAgent = JSON[@"user_agent"] ?: JSON[@"userAgent"];
        if (![userAgent isKindOfClass:NSString.class] || [userAgent length] == 0) {
            userAgent = RPVGrandSlamUserAgent;
        }

        // Ask Apple once per identity. The cache holds the answer, or the
        // completions waiting for it.
        NSArray *identity = @[clientInfo, userAgent];
        NSNumber *known = nil;
        @synchronized (probeCache) {
            id entry = probeCache[identity];
            if ([entry isKindOfClass:NSNumber.class]) {
                known = entry;
            } else if (entry) {
                [entry addObject:[completion copy]];
                return;
            } else {
                probeCache[identity] = [NSMutableArray arrayWithObject:[completion copy]];
            }
        }
        if (known) {
            completion(known.boolValue);
            return;
        }

        [self _probeAppleWithClientInfo:clientInfo
                              userAgent:userAgent
                          configuration:configuration
                               attempts:3
                             completion:^(BOOL accepted) {
            NSArray *waiting = nil;
            @synchronized (probeCache) {
                waiting = probeCache[identity];
                probeCache[identity] = @(accepted);
            }
            for (void (^block)(BOOL) in waiting) block(accepted);
        }];
    }] resume];
}

+ (NSString *)defaultServerValue {
    // Device (AuthKit) anisette is rejected on iOS 16 (error 22410), so every
    // supported system starts with a server until the user picks otherwise.
    return RPVAnisetteDefaultServer;
}

+ (NSString *)currentServerTitle {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSString *selection = [defaults stringForKey:RPVAnisetteServerPreferenceKey] ?: [self defaultServerValue];
    if ([selection isEqualToString:RPVAnisetteCustomServerValue]) {
        NSURL *URL = [NSURL URLWithString:[self currentServerURL]];
        return URL.host ?: @"Custom";
    }
    for (NSDictionary *option in [self serverOptions]) {
        if ([option[@"value"] isEqualToString:selection]) return option[@"name"];
    }
    return @"StikStore (Mac)";
}

+ (BOOL)selectServerValue:(NSString *)value customHost:(NSString *)customHost {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if ([value isEqualToString:RPVAnisetteCustomServerValue]) {
        if (!RPVAnisetteNormalizedServerURL(customHost)) return NO;
        [defaults setObject:customHost forKey:RPVAnisetteCustomServerPreferenceKey];
    }
    [defaults setObject:value forKey:RPVAnisetteServerPreferenceKey];
    [defaults synchronize];
    return YES;
}

+ (NSString *)currentServerURL {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    id selection = [defaults objectForKey:RPVAnisetteServerPreferenceKey];
    if ([selection isEqual:RPVAnisetteCustomServerValue]) {
        selection = [defaults objectForKey:RPVAnisetteCustomServerPreferenceKey];
    } else if ([selection isEqual:RPVAnisetteAuthKitValue]) {
        // Not a server; only reached if something asks for a URL anyway.
        selection = RPVAnisetteDefaultServer;
    }
    return RPVAnisetteNormalizedServerURL(selection) ?: RPVAnisetteNormalizedServerURL(RPVAnisetteDefaultServer);
}

+ (BOOL)usesDeviceAnisette {
    // Apple rejects device (AuthKit) anisette, so it is never used. A stored
    // "authkit" selection falls back to the default server.
    return NO;
}

+ (void)resetStoredStateForCurrentServer {
    NSString *serverURL = [self currentServerURL];
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults removeObjectForKey:RPVAnisetteProvisioningKey(serverURL)];
    [defaults removeObjectForKey:RPVAnisetteRoutingInfoKey(serverURL)];
    [defaults synchronize];
    [[NSNotificationCenter defaultCenter] postNotificationName:RPVAnisetteStateDidResetNotification object:nil];
}

- (void)storedStateDidReset:(NSNotification *)notification {
    @synchronized (self) {
        // Reload everything for the current server on the next request.
        self.serverURL = nil;
        self.cachedProvisioningInfo = nil;
        self.cachedRoutingInfo = nil;
        self.identityPinned = NO;
    }
}

// Switches to the server selected in settings, loading its stored identity.
- (void)useCurrentServer {
    NSString *serverURL = [RPVRemoteAnisetteProvider currentServerURL];
    @synchronized (self) {
        if ([serverURL isEqualToString:self.serverURL]) return;
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        self.serverURL = serverURL;
        self.clientInfo = nil;
        self.userAgent = nil;
        self.cachedProvisioningInfo = [defaults dataForKey:RPVAnisetteProvisioningKey(serverURL)];
        self.cachedRoutingInfo = [defaults stringForKey:RPVAnisetteRoutingInfoKey(serverURL)];
    }
}

- (void)clearProvisioning {
    self.cachedProvisioningInfo = nil;
    self.cachedRoutingInfo = nil;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults removeObjectForKey:RPVAnisetteProvisioningKey(self.serverURL)];
    [defaults removeObjectForKey:RPVAnisetteRoutingInfoKey(self.serverURL)];
    [defaults synchronize];
}

- (NSData *)localUserUUIDData {
    uuid_t bytes;
    [self.localUserUUID getUUIDBytes:bytes];
    return [NSData dataWithBytes:bytes length:sizeof(bytes)];
}

- (void)fetchClientInfoWithCompletion:(void (^)(NSError *error))completion {
    if (self.clientInfo.length > 0) {
        completion(nil);
        return;
    }

    NSURL *URL = [NSURL URLWithString:[self.serverURL stringByAppendingString:@"/v3/client_info"]];
    [[self.session dataTaskWithURL:URL completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (error || !data || [(NSHTTPURLResponse *)response statusCode] != 200) {
            completion(error ?: RPVAnisetteError(1, @"Could not fetch anisette client information"));
            return;
        }

        NSDictionary *JSON = [NSJSONSerialization JSONObjectWithData:data options:0 error:&error];
        NSString *clientInfo = RPVAnisetteClientInfo(JSON);
        if (!clientInfo) {
            completion(error ?: RPVAnisetteError(2, @"The anisette provider returned invalid client information"));
            return;
        }
        NSString *userAgent = JSON[@"user_agent"] ?: JSON[@"userAgent"];
        self.userAgent = [userAgent isKindOfClass:[NSString class]] && userAgent.length > 0 ? userAgent : nil;
        self.clientInfo = clientInfo;
        completion(nil);
    }] resume];
}

- (void)sendAppleProvisioningRequestToURL:(NSString *)URLString
                                   values:(NSDictionary *)values
                               completion:(void (^)(NSDictionary *response, NSError *error))completion {
    NSDictionary *body = @{ @"Header": @{}, @"Request": values ?: @{} };
    NSError *serializationError = nil;
    NSData *bodyData = [NSPropertyListSerialization dataWithPropertyList:body
                                                                  format:NSPropertyListXMLFormat_v1_0
                                                                 options:0
                                                                   error:&serializationError];
    if (!bodyData) {
        completion(nil, serializationError);
        return;
    }

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:URLString]];
    request.HTTPMethod = @"POST";
    request.HTTPBody = bodyData;
    [request setValue:@"text/x-xml-plist" forHTTPHeaderField:@"Content-Type"];
    [request setValue:@"en_US" forHTTPHeaderField:@"Accept-Language"];
    [request setValue:@"akd/1.0 CFNetwork/978.0.7 Darwin/18.7.0" forHTTPHeaderField:@"User-Agent"];
    [request setValue:self.localUserID forHTTPHeaderField:@"X-Apple-I-MD-LU"];
    [request setValue:self.clientInfo forHTTPHeaderField:@"X-MMe-Client-Info"];
    [request setValue:self.localUserUUID.UUIDString forHTTPHeaderField:@"X-Mme-Device-Id"];
    NSString *country = NSLocale.currentLocale.countryCode;
    if (country.length > 0) {
        [request setValue:country forHTTPHeaderField:@"X-MMe-Country"];
    }

    [[self.session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (error || !data || [(NSHTTPURLResponse *)response statusCode] != 200) {
            completion(nil, error ?: RPVAnisetteError(3, @"Apple anisette provisioning was unavailable"));
            return;
        }

        NSDictionary *root = [NSPropertyListSerialization propertyListWithData:data
                                                                        options:0
                                                                         format:nil
                                                                          error:&error];
        NSDictionary *operationResponse = root[@"Response"];
        NSInteger resultCode = [operationResponse[@"Status"][@"ec"] integerValue];
        if (![operationResponse isKindOfClass:[NSDictionary class]] || resultCode != 0) {
            completion(nil, error ?: RPVAnisetteError(resultCode ?: 4, @"Apple rejected anisette provisioning"));
            return;
        }
        completion(operationResponse, nil);
    }] resume];
}

- (void)receiveJSONFromWebSocket:(RPVWebSocketClient *)socket
                      completion:(void (^)(NSDictionary *JSON, NSError *error))completion {
    [socket receiveStringWithCompletion:^(NSString *message, NSError *error) {
        NSData *data = [message dataUsingEncoding:NSUTF8StringEncoding];
        if (error || !data) {
            completion(nil, error ?: RPVAnisetteError(5, @"The anisette provisioning session ended early"));
            return;
        }
        NSError *JSONError = nil;
        NSDictionary *JSON = [NSJSONSerialization JSONObjectWithData:data options:0 error:&JSONError];
        completion([JSON isKindOfClass:[NSDictionary class]] ? JSON : nil,
                   [JSON isKindOfClass:[NSDictionary class]] ? nil : (JSONError ?: RPVAnisetteError(6, @"The anisette provider returned invalid data")));
    }];
}

- (void)sendJSON:(NSDictionary *)JSON
      toWebSocket:(RPVWebSocketClient *)socket
       completion:(void (^)(NSError *error))completion {
    NSError *error = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:JSON options:0 error:&error];
    if (!data) {
        completion(error);
        return;
    }
    NSString *string = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    [socket sendString:string completion:completion];
}

- (BOOL)message:(NSDictionary *)message hasResult:(NSString *)result {
    return [message[@"result"] isEqualToString:result];
}

- (void)performRemoteProvisioningWithSPIM:(NSData *)SPIM
                               completion:(void (^)(NSData *provisioningInfo, NSString *routingInfo, NSError *error))finalCompletion {
    NSURL *URL = [NSURL URLWithString:[self.serverURL stringByAppendingString:@"/v3/provisioning_session"]];
    NSURLComponents *components = [NSURLComponents componentsWithURL:URL resolvingAgainstBaseURL:NO];
    components.scheme = @"wss";
    RPVWebSocketClient *task = [[RPVWebSocketClient alloc] initWithURL:components.URL];
    // Every exit path closes the socket (and its thread on older systems).
    void (^completion)(NSData *, NSString *, NSError *) = ^(NSData *provisioningInfo, NSString *routingInfo, NSError *error) {
        [task close];
        finalCompletion(provisioningInfo, routingInfo, error);
    };
    [task openWithCompletion:^(NSError *openError) {
        if (openError) {
            completion(nil, nil, openError);
            return;
        }
        [self receiveJSONFromWebSocket:task completion:^(NSDictionary *first, NSError *error) {
        if (error || ![self message:first hasResult:@"GiveIdentifier"]) {
            completion(nil, nil, error ?: RPVAnisetteError(7, @"Unexpected anisette provisioning handshake"));
            return;
        }
        NSString *identifier = [[self localUserUUIDData] base64EncodedStringWithOptions:0];
        [self sendJSON:@{ @"identifier": identifier } toWebSocket:task completion:^(NSError *error) {
            if (error) { completion(nil, nil, error); return; }
            [self receiveJSONFromWebSocket:task completion:^(NSDictionary *second, NSError *error) {
                if (error || ![self message:second hasResult:@"GiveStartProvisioningData"]) {
                    completion(nil, nil, error ?: RPVAnisetteError(8, @"Unexpected anisette start request"));
                    return;
                }
                [self sendJSON:@{ @"spim": [SPIM base64EncodedStringWithOptions:0] }
                    toWebSocket:task completion:^(NSError *error) {
                    if (error) { completion(nil, nil, error); return; }
                    [self receiveJSONFromWebSocket:task completion:^(NSDictionary *third, NSError *error) {
                        NSString *CPIMString = third[@"cpim"];
                        NSData *CPIM = [CPIMString isKindOfClass:[NSString class]] ?
                            [[NSData alloc] initWithBase64EncodedString:CPIMString options:0] : nil;
                        if (error || ![self message:third hasResult:@"GiveEndProvisioningData"] || !CPIM) {
                            completion(nil, nil, error ?: RPVAnisetteError(9, @"The anisette provider did not produce CPIM data"));
                            return;
                        }

                        [self sendAppleProvisioningRequestToURL:@"https://gsa.apple.com/grandslam/MidService/finishMachineProvisioning"
                                                        values:@{ @"cpim": [CPIM base64EncodedStringWithOptions:0] }
                                                    completion:^(NSDictionary *response, NSError *error) {
                            NSString *PTMString = response[@"ptm"];
                            NSString *TKString = response[@"tk"];
                            NSString *routingInfo = [response[@"X-Apple-I-MD-RINFO"] description];
                            NSData *PTM = [PTMString isKindOfClass:[NSString class]] ?
                                [[NSData alloc] initWithBase64EncodedString:PTMString options:0] : nil;
                            NSData *TK = [TKString isKindOfClass:[NSString class]] ?
                                [[NSData alloc] initWithBase64EncodedString:TKString options:0] : nil;
                            if (error || !PTM || !TK || routingInfo.length == 0) {
                                completion(nil, nil, error ?: RPVAnisetteError(10, @"Apple returned incomplete provisioning data"));
                                return;
                            }

                            [self sendJSON:@{
                                @"ptm": [PTM base64EncodedStringWithOptions:0],
                                @"tk": [TK base64EncodedStringWithOptions:0]
                            } toWebSocket:task completion:^(NSError *error) {
                                if (error) { completion(nil, nil, error); return; }
                                [self receiveJSONFromWebSocket:task completion:^(NSDictionary *final, NSError *error) {
                                    NSString *provisioningString = final[@"adi_pb"] ?: final[@"adiPb"];
                                    NSData *provisioningInfo = [provisioningString isKindOfClass:[NSString class]] ?
                                        [[NSData alloc] initWithBase64EncodedString:provisioningString options:0] : nil;
                                    if (error || ![self message:final hasResult:@"ProvisioningSuccess"] || !provisioningInfo) {
                                        completion(nil, nil, error ?: RPVAnisetteError(11, @"Anisette provisioning did not complete"));
                                        return;
                                    }
                                    completion(provisioningInfo, routingInfo, nil);
                                }];
                            }];
                        }];
                    }];
                }];
            }];
        }];
        }];
    }];
}

- (void)provisionWithCompletion:(void (^)(NSData *provisioningInfo, NSString *routingInfo, NSError *error))completion {
    [self sendAppleProvisioningRequestToURL:@"https://gsa.apple.com/grandslam/MidService/startMachineProvisioning"
                                    values:@{}
                                completion:^(NSDictionary *response, NSError *error) {
        NSString *SPIMString = response[@"spim"];
        NSData *SPIM = [SPIMString isKindOfClass:[NSString class]] ?
            [[NSData alloc] initWithBase64EncodedString:SPIMString options:0] : nil;
        if (error || !SPIM) {
            completion(nil, nil, error ?: RPVAnisetteError(12, @"Apple returned incomplete start-provisioning data"));
            return;
        }
        [self performRemoteProvisioningWithSPIM:SPIM completion:completion];
    }];
}

- (NSDictionary *)headersFromJSON:(NSDictionary *)JSON routingInfo:(NSString *)storedRoutingInfo error:(NSError **)error {
    NSString *machineID = JSON[@"X-Apple-I-MD-M"];
    NSString *OTP = JSON[@"X-Apple-I-MD"];
    NSString *routingInfo = [JSON[@"X-Apple-I-MD-RINFO"] description] ?: storedRoutingInfo;
    if (machineID.length == 0 || OTP.length == 0 || routingInfo.length == 0 || self.clientInfo.length == 0) {
        if (error) *error = RPVAnisetteError(14, @"The anisette provider returned incomplete headers");
        return nil;
    }

    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.calendar = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian];
    formatter.timeZone = [NSTimeZone timeZoneWithAbbreviation:@"UTC"];
    formatter.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss'Z'";
    NSString *locale = NSLocale.currentLocale.localeIdentifier ?: @"en_US";
    NSString *timeZone = NSTimeZone.localTimeZone.abbreviation ?: @"UTC";

    return @{
        @"X-Apple-I-MD-M": machineID,
        @"X-Apple-I-MD": OTP,
        @"X-Apple-I-MD-LU": self.localUserID,
        @"X-Apple-I-MD-RINFO": routingInfo,
        @"X-Mme-Device-Id": self.localUserUUID.UUIDString,
        @"X-MMe-Client-Info": self.clientInfo,
        @"X-Apple-I-Client-Time": [formatter stringFromDate:[NSDate date]],
        @"X-Apple-Locale": locale,
        @"X-Apple-I-Locale": locale,
        @"X-Apple-I-TimeZone": timeZone,
        @"X-Apple-I-SRL-NO": @"0"
    };
}

- (void)requestHeadersWithProvisioningInfo:(NSData *)provisioningInfo
                               routingInfo:(NSString *)routingInfo
                                completion:(void (^)(NSDictionary *headers, NSError *error))completion {
    [self requestHeadersWithProvisioningInfo:provisioningInfo routingInfo:routingInfo SIM:nil completion:completion];
}

- (void)requestHeadersWithProvisioningInfo:(NSData *)provisioningInfo
                               routingInfo:(NSString *)routingInfo
                                       SIM:(NSString *)SIM
                                completion:(void (^)(NSDictionary *headers, NSError *error))completion {
    NSMutableDictionary *body = [@{
        @"identifier": [self.localUserUUIDData base64EncodedStringWithOptions:0],
        @"adi_pb": [provisioningInfo base64EncodedStringWithOptions:0]
    } mutableCopy];
    // A resync also needs the identity values GrandSlam saw. Based on isideload PR #26.
    if (SIM.length > 0) {
        body[@"sim"] = SIM;
        body[@"device_id"] = self.localUserUUID.UUIDString;
        body[@"md_lu"] = self.localUserID;
    }
    NSError *error = nil;
    NSData *bodyData = [NSJSONSerialization dataWithJSONObject:body options:0 error:&error];
    if (!bodyData) { completion(nil, error); return; }

    NSURL *URL = [NSURL URLWithString:[self.serverURL stringByAppendingString:@"/v3/get_headers"]];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:URL];
    request.HTTPMethod = @"POST";
    request.HTTPBody = bodyData;
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];

    [[self.session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (error || !data || [(NSHTTPURLResponse *)response statusCode] != 200) {
            completion(nil, error ?: RPVAnisetteError(15, @"Could not generate anisette headers"));
            return;
        }
        NSDictionary *JSON = [NSJSONSerialization JSONObjectWithData:data options:0 error:&error];
        if ([JSON isKindOfClass:[NSDictionary class]] && [self message:JSON hasResult:@"GetHeadersError"]) {
            NSString *message = [JSON[@"message"] isKindOfClass:[NSString class]] ? JSON[@"message"] : @"unknown error";
            // The server no longer accepts this identity, e.g. after it changed
            // the device it emulates. Based on isideload's -45061 handling.
            if ([message containsString:@"-45061"]) {
                [self clearProvisioning];
                completion(nil, RPVAnisetteError(RPVAnisetteIdentityRejectedError,
                    @"The anisette server no longer recognizes this device identity. Sign out of ReProvision and sign in again."));
                return;
            }
            completion(nil, RPVAnisetteError(21, [@"The anisette server could not generate headers: " stringByAppendingString:message]));
            return;
        }
        NSDictionary *headers = [self headersFromJSON:JSON routingInfo:routingInfo error:&error];
        completion(headers, error);
    }] resume];
}

- (void)provisionAndFetchWithCompletion:(void (^)(NSDictionary *headers, NSError *error))completion {
    [self provisionWithCompletion:^(NSData *provisioningInfo, NSString *routingInfo, NSError *error) {
        if (error || !provisioningInfo) { completion(nil, error); return; }
        // Retain the ADI identity in memory before writing it to preferences.
        // A user can lock the device immediately after tapping Sign, and the
        // active signing pass must not lose or replace the machine identity
        // that its GS token is bound to during that transition.
        self.cachedProvisioningInfo = provisioningInfo;
        self.cachedRoutingInfo = routingInfo;
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        [defaults setObject:provisioningInfo forKey:RPVAnisetteProvisioningKey(self.serverURL)];
        [defaults setObject:routingInfo forKey:RPVAnisetteRoutingInfoKey(self.serverURL)];
        [defaults synchronize];
        [self requestHeadersWithProvisioningInfo:provisioningInfo routingInfo:routingInfo completion:completion];
    }];
}

- (void)fetchAnisetteDataOnceWithCompletion:(void (^)(NSDictionary<NSString *, NSString *> *headers,
                                                       NSError *error))completion {
    [self fetchClientInfoWithCompletion:^(NSError *error) {
        if (error) { completion(nil, error); return; }

        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        NSData *provisioningInfo = self.cachedProvisioningInfo;
        NSString *routingInfo = self.cachedRoutingInfo;
        if (provisioningInfo.length == 0 || routingInfo.length == 0) {
            provisioningInfo = [defaults dataForKey:RPVAnisetteProvisioningKey(self.serverURL)];
            routingInfo = [defaults stringForKey:RPVAnisetteRoutingInfoKey(self.serverURL)];
            self.cachedProvisioningInfo = provisioningInfo;
            self.cachedRoutingInfo = routingInfo;
        }
        if (!provisioningInfo || routingInfo.length == 0) {
            [self provisionAndFetchWithCompletion:completion];
            return;
        }

        [self requestHeadersWithProvisioningInfo:provisioningInfo routingInfo:routingInfo completion:^(NSDictionary *headers, NSError *error) {
            if (!error && headers) {
                completion(headers, nil);
                return;
            }

            // A GrandSlam identity and its resulting GS token are bound to the
            // ADI provisioning blob used to create them. Reprovisioning in the
            // middle of login, 2FA, or a Developer Services request makes an
            // otherwise valid session look expired. When pinned, let the
            // outer retry loop request another OTP from this same identity.
            if (self.identityPinned) {
                completion(nil, error ?: RPVAnisetteError(18, @"Could not refresh the pinned anisette identity"));
                return;
            }

            // Apple can invalidate provisioning. Keep the stable UUID, reset
            // only the ADI blob, and recover once automatically. This is safe
            // only before a fresh manual login has started GrandSlam.
            self.cachedProvisioningInfo = nil;
            self.cachedRoutingInfo = nil;
            [defaults removeObjectForKey:RPVAnisetteProvisioningKey(self.serverURL)];
            [defaults removeObjectForKey:RPVAnisetteRoutingInfoKey(self.serverURL)];
            [self provisionAndFetchWithCompletion:completion];
        }];
    }];
}

- (void)fetchAnisetteDataWithAttemptsRemaining:(NSUInteger)attempts
                                      completion:(void (^)(NSDictionary<NSString *, NSString *> *headers,
                                                           NSError *error))completion {
    [self fetchAnisetteDataOnceWithCompletion:^(NSDictionary<NSString *,NSString *> *headers, NSError *error) {
        // A rejected identity must not be silently replaced while pinned.
        BOOL identityRejected = [error.domain isEqualToString:RPVAnisetteErrorDomain] &&
                                error.code == RPVAnisetteIdentityRejectedError;
        if (!error || headers.count > 0 || attempts <= 1 || identityRejected) {
            completion(headers, error);
            return;
        }

        // Short-lived disconnects are common while a WebSocket is upgrading
        // or the device is moving between network paths. Provisioning is
        // credential-free, so retry it without repeating Apple ID login.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.75 * NSEC_PER_SEC)),
                       dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            [self fetchAnisetteDataWithAttemptsRemaining:attempts - 1 completion:completion];
        });
    }];
}

- (void)fetchAnisetteDataWithCompletion:(void (^)(NSDictionary<NSString *, NSString *> * _Nullable headers,
                                                   NSError * _Nullable error))completion {
    [self useCurrentServer];
    [self fetchAnisetteDataWithAttemptsRemaining:3 completion:completion];
}

- (void)resyncAnisetteDataWithSIM:(NSString *)SIM
                       completion:(void (^)(NSDictionary<NSString *, NSString *> *headers,
                                            NSError *error))completion {
    [self useCurrentServer];
    [self fetchClientInfoWithCompletion:^(NSError *error) {
        if (error) { completion(nil, error); return; }

        // Resync keeps the identity the login started with; never reprovision here.
        NSData *provisioningInfo = self.cachedProvisioningInfo;
        NSString *routingInfo = self.cachedRoutingInfo;
        if (provisioningInfo.length == 0 || routingInfo.length == 0) {
            completion(nil, RPVAnisetteError(19, @"There is no anisette identity to resync"));
            return;
        }
        [self requestHeadersWithProvisioningInfo:provisioningInfo routingInfo:routingInfo SIM:SIM completion:completion];
    }];
}

@end
