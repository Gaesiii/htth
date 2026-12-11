#import "CfTunnelProxy.h"
#import "TiDbClient.h"
#import <arpa/inet.h>
#import <netdb.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <pthread.h>
#import <sys/socket.h>
#import <unistd.h>

@interface HtthTunnelSession : NSObject
@property (nonatomic, assign) int localFd;
@property (nonatomic, strong) NSURLSession *urlSession;
@property (nonatomic, strong) NSURLSessionWebSocketTask *wsTask;
@property (nonatomic, assign) int directFd;
@property (nonatomic, assign) BOOL closed;
@property (nonatomic, assign) BOOL keyReady;
@property (nonatomic, strong) NSMutableData *s2cPrefix;
@property (nonatomic, assign) uint8_t keyBuf[64];
@property (nonatomic, assign) size_t keyLen;
@property (nonatomic, assign) size_t writeIdx;
// Client->Server frame boundary parser (0=cmd, 1=sizeHi, 2=sizeLo, 3=payload)
@property (nonatomic, assign) int frameState;
@property (nonatomic, assign) int frameRem;
@property (nonatomic, assign) uint8_t sizeHi;
@property (nonatomic, assign) BOOL pendingLockSend;
@property (nonatomic, assign) BOOL pendingLockValue;
@property (nonatomic, strong) NSLock *sendLock;
@end

@implementation HtthTunnelSession
- (instancetype)init {
    self = [super init];
    if (self) {
        _localFd = -1;
        _directFd = -1;
        _s2cPrefix = [NSMutableData data];
        _sendLock = [[NSLock alloc] init];
    }
    return self;
}
@end

@interface HtthCfTunnelProxy ()
@property (nonatomic, assign) int listenFd;
@property (nonatomic, assign) uint16_t boundPort;
@property (nonatomic, strong) NSDictionary *tidbConfig;
@property (nonatomic, strong) HtthRoomEndpoint *cachedEndpoint;
@property (nonatomic, assign) NSTimeInterval cachedAt;
@property (nonatomic, strong) NSLock *epLock;
@property (nonatomic, strong) NSLock *sessionsLock;
@property (nonatomic, strong) NSMutableArray<HtthTunnelSession *> *activeSessions;
@property (nonatomic, assign) BOOL lockMap;
@end

@implementation HtthCfTunnelProxy

+ (instancetype)sharedProxy {
    static HtthCfTunnelProxy *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[HtthCfTunnelProxy alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _listenFd = -1;
        _epLock = [[NSLock alloc] init];
        _sessionsLock = [[NSLock alloc] init];
        _activeSessions = [NSMutableArray array];
        _tidbConfig = [HtthTiDbClient loadBundledConfig];
    }
    return self;
}

- (uint16_t)localPort {
    return self.boundPort;
}

- (BOOL)isLockMapEnabled {
    return self.lockMap;
}

- (BOOL)toggleLockMap {
    self.lockMap = !self.lockMap;
    BOOL val = self.lockMap;
    [self.sessionsLock lock];
    NSArray<HtthTunnelSession *> *copy = [self.activeSessions copy];
    [self.sessionsLock unlock];
    for (HtthTunnelSession *s in copy) {
        [self queueLockMap:val onSession:s];
    }
    return val;
}

- (void)queueLockMap:(BOOL)enabled onSession:(HtthTunnelSession *)s {
    [s.sendLock lock];
    s.pendingLockValue = enabled;
    s.pendingLockSend = YES;
    // If key is ready and we are cleanly at a frame boundary, flush right away!
    if (!s.closed && s.keyReady && s.frameState == 0) {
        [self flushPendingLockLocked:s];
    }
    [s.sendLock unlock];
}

- (void)flushPendingLockLocked:(HtthTunnelSession *)s {
    if (!s.pendingLockSend || !s.keyReady || s.keyLen == 0 || s.closed) return;
    s.pendingLockSend = NO;
    uint8_t plain[4] = { (uint8_t)0x82, 0x00, 0x01, (uint8_t)(s.pendingLockValue ? 1 : 0) };
    uint8_t enc[4];
    for (int i = 0; i < 4; i++) {
        enc[i] = plain[i] ^ s.keyBuf[s.writeIdx % s.keyLen];
        s.writeIdx++;
    }
    [self sendUpstreamLocked:s bytes:enc length:4];
}

- (void)sendUpstreamLocked:(HtthTunnelSession *)s bytes:(const uint8_t *)bytes length:(size_t)len {
    if (s.closed || len == 0) return;
    if (s.wsTask) {
        NSData *d = [NSData dataWithBytes:bytes length:len];
        NSURLSessionWebSocketMessage *msg = [[NSURLSessionWebSocketMessage alloc] initWithData:d];
        [s.wsTask sendMessage:msg completionHandler:^(NSError * _Nullable err) {
            if (err) {
                [self closeSession:s];
            }
        }];
    } else if (s.directFd >= 0) {
        size_t sent = 0;
        while (sent < len) {
            ssize_t n = send(s.directFd, bytes + sent, len - sent, 0);
            if (n <= 0) {
                [self closeSession:s];
                break;
            }
            sent += (size_t)n;
        }
    }
}

- (void)observeServerToClientBytes:(const uint8_t *)bytes length:(size_t)len session:(HtthTunnelSession *)s {
    if (s.keyReady || len == 0) return;
    [s.sendLock lock];
    if (!s.keyReady) {
        size_t need = 128 - s.s2cPrefix.length;
        if (need > 0) {
            [s.s2cPrefix appendBytes:bytes length:MIN(len, need)];
        }
        const uint8_t *b = (const uint8_t *)s.s2cPrefix.bytes;
        size_t avail = s.s2cPrefix.length;
        if (avail >= 4 && b[0] == 0xE5) {
            size_t payloadLen = ((size_t)b[1] << 8) | (size_t)b[2];
            if (payloadLen >= 2 && payloadLen <= 64 && avail >= 3 + payloadLen) {
                size_t klen = b[3];
                if (klen == payloadLen - 1 && klen > 0 && klen <= 64) {
                    s.keyBuf[0] = b[4];
                    for (size_t i = 1; i < klen; i++) {
                        s.keyBuf[i] = b[4 + i] ^ s.keyBuf[i - 1];
                    }
                    s.keyLen = klen;
                    s.keyReady = YES;
                    s.writeIdx = 0;
                    s.frameState = 0;
                    s.frameRem = 0;
                    if (self.lockMap) {
                        s.pendingLockValue = YES;
                        s.pendingLockSend = YES;
                    }
                }
            }
        }
    }
    [s.sendLock unlock];
}

- (void)forwardClientToServerBytes:(uint8_t *)buf length:(size_t)len session:(HtthTunnelSession *)s {
    [s.sendLock lock];
    if (!s.keyReady || s.keyLen == 0) {
        [self sendUpstreamLocked:s bytes:buf length:len];
        [s.sendLock unlock];
        return;
    }

    // Track exact XOR writeIdx & frame boundaries so Lock Map injections never corrupt a frame
    size_t chunkStart = 0;
    for (size_t i = 0; i < len; i++) {
        uint8_t plain = buf[i] ^ s.keyBuf[s.writeIdx % s.keyLen];
        s.writeIdx++;

        if (s.frameState == 0) {
            // cmd byte (note: cmd -39 = 0xD9 is server->client only; client->server always 2-byte length)
            s.frameState = 1;
        } else if (s.frameState == 1) {
            s.sizeHi = plain;
            s.frameState = 2;
        } else if (s.frameState == 2) {
            int sz = ((int)s.sizeHi << 8) | (int)plain;
            if (sz <= 0) {
                s.frameState = 0;
                s.frameRem = 0;
            } else {
                s.frameRem = sz;
                s.frameState = 3;
            }
        } else if (s.frameState == 3) {
            s.frameRem--;
            if (s.frameRem <= 0) {
                s.frameState = 0;
            }
        }

        if (s.frameState == 0 && s.pendingLockSend) {
            // Send bytes up to and including i, then inject Lock Map frame right at boundary!
            [self sendUpstreamLocked:s bytes:buf + chunkStart length:(i - chunkStart + 1)];
            chunkStart = i + 1;
            [self flushPendingLockLocked:s];
        }
    }

    if (chunkStart < len) {
        [self sendUpstreamLocked:s bytes:buf + chunkStart length:(len - chunkStart)];
    }
    if (s.frameState == 0 && s.pendingLockSend) {
        [self flushPendingLockLocked:s];
    }
    [s.sendLock unlock];
}

- (uint16_t)startProxy {
    @synchronized (self) {
        if (self.listenFd >= 0 && self.boundPort > 0) {
            return self.boundPort;
        }
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) return 0;
        int one = 1;
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));

        struct sockaddr_in addr;
        memset(&addr, 0, sizeof(addr));
        addr.sin_family = AF_INET;
        addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        addr.sin_port = htons(0);
        if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0 || listen(fd, 32) != 0) {
            close(fd);
            return 0;
        }
        socklen_t alen = sizeof(addr);
        if (getsockname(fd, (struct sockaddr *)&addr, &alen) != 0) {
            close(fd);
            return 0;
        }
        self.listenFd = fd;
        self.boundPort = ntohs(addr.sin_port);

        // Pre-warm TiDB endpoint in background
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            [self resolveEndpointForce:YES];
        });

        // Start accept loop
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
            [self acceptLoop];
        });
        return self.boundPort;
    }
}

- (HtthRoomEndpoint *)resolveEndpointForce:(BOOL)force {
    [self.epLock lock];
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (!force && self.cachedEndpoint && (now - self.cachedAt) < 3.5) {
        HtthRoomEndpoint *ep = self.cachedEndpoint;
        [self.epLock unlock];
        return ep;
    }
    [self.epLock unlock];

    if (!self.tidbConfig) {
        self.tidbConfig = [HtthTiDbClient loadBundledConfig];
    }
    if (!self.tidbConfig) return nil;

    NSError *err = nil;
    HtthRoomEndpoint *ep = [HtthTiDbClient fetchRoomEndpointWithConfig:self.tidbConfig error:&err];
    [self.epLock lock];
    if (ep && [ep.state isEqualToString:@"ready"] && ep.host.length > 0) {
        self.cachedEndpoint = ep;
        self.cachedAt = [NSDate timeIntervalSinceReferenceDate];
    } else {
        self.cachedEndpoint = nil;
        self.cachedAt = [NSDate timeIntervalSinceReferenceDate];
        ep = nil;
    }
    [self.epLock unlock];
    return ep;
}

- (void)acceptLoop {
    while (self.listenFd >= 0) {
        struct sockaddr_in cli;
        socklen_t clen = sizeof(cli);
        int cfd = accept(self.listenFd, (struct sockaddr *)&cli, &clen);
        if (cfd < 0) {
            usleep(50000);
            continue;
        }
        int one = 1;
        setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
        setsockopt(cfd, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof(one));
        setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));

        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            [self handleClientFd:cfd];
        });
    }
}

- (void)handleClientFd:(int)cfd {
    HtthRoomEndpoint *ep = [self resolveEndpointForce:NO];
    if (!ep) ep = [self resolveEndpointForce:YES];
    if (!ep || ep.host.length == 0) {
        close(cfd);
        return;
    }

    HtthTunnelSession *session = [[HtthTunnelSession alloc] init];
    session.localFd = cfd;
    [self.sessionsLock lock];
    [self.activeSessions addObject:session];
    [self.sessionsLock unlock];

    if ([ep.mode isEqualToString:@"direct"]) {
        [self runDirectBridge:session endpoint:ep];
    } else {
        [self runWssBridge:session endpoint:ep];
    }
}

- (void)runWssBridge:(HtthTunnelSession *)session endpoint:(HtthRoomEndpoint *)ep {
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"wss://%@/", ep.host]];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    [req setValue:@"cloudflared/2024.1.0" forHTTPHeaderField:@"User-Agent"];
    req.timeoutInterval = 15.0;

    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForRequest = 15.0;
    cfg.timeoutIntervalForResource = 0; // Keep open indefinitely while playing
    NSURLSession *urlSession = [NSURLSession sessionWithConfiguration:cfg];
    NSURLSessionWebSocketTask *task = [urlSession webSocketTaskWithRequest:req];
    session.urlSession = urlSession;
    session.wsTask = task;
    [task resume];

    // Start WSS -> local game TCP reader
    [self readNextWssMessage:session];

    // Start local game TCP -> WSS reader
    uint8_t buf[16384];
    while (!session.closed) {
        ssize_t n = recv(session.localFd, buf, sizeof(buf), 0);
        if (n <= 0) {
            break;
        }
        [self forwardClientToServerBytes:buf length:(size_t)n session:session];
    }
    [self closeSession:session];
}

- (void)readNextWssMessage:(HtthTunnelSession *)session {
    if (session.closed || !session.wsTask) return;
    __weak typeof(self) weakSelf = self;
    [session.wsTask receiveMessageWithCompletionHandler:^(NSURLSessionWebSocketMessage * _Nullable message, NSError * _Nullable error) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || session.closed) return;
        if (error || !message) {
            [strongSelf closeSession:session];
            return;
        }
        NSData *data = (message.type == NSURLSessionWebSocketMessageTypeData)
            ? message.data
            : [message.string dataUsingEncoding:NSUTF8StringEncoding];
        if (data.length > 0) {
            const uint8_t *bytes = (const uint8_t *)data.bytes;
            [strongSelf observeServerToClientBytes:bytes length:data.length session:session];
            size_t sent = 0;
            while (sent < data.length && !session.closed) {
                ssize_t n = send(session.localFd, bytes + sent, data.length - sent, 0);
                if (n <= 0) {
                    [strongSelf closeSession:session];
                    return;
                }
                sent += (size_t)n;
            }
        }
        [strongSelf readNextWssMessage:session];
    }];
}

- (void)runDirectBridge:(HtthTunnelSession *)session endpoint:(HtthRoomEndpoint *)ep {
    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    char portStr[16];
    snprintf(portStr, sizeof(portStr), "%ld", (long)ep.port);
    struct addrinfo *res = NULL;
    if (getaddrinfo(ep.host.UTF8String, portStr, &hints, &res) != 0 || !res) {
        [self closeSession:session];
        return;
    }
    int rfd = -1;
    for (struct addrinfo *p = res; p != NULL; p = p->ai_next) {
        rfd = socket(p->ai_family, p->ai_socktype, p->ai_protocol);
        if (rfd < 0) continue;
        int one = 1;
        setsockopt(rfd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
        setsockopt(rfd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
        if (connect(rfd, p->ai_addr, p->ai_addrlen) == 0) break;
        close(rfd);
        rfd = -1;
    }
    freeaddrinfo(res);
    if (rfd < 0) {
        [self closeSession:session];
        return;
    }
    session.directFd = rfd;

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        uint8_t rbuf[16384];
        while (!session.closed) {
            ssize_t n = recv(rfd, rbuf, sizeof(rbuf), 0);
            if (n <= 0) break;
            [self observeServerToClientBytes:rbuf length:(size_t)n session:session];
            size_t sent = 0;
            while (sent < (size_t)n && !session.closed) {
                ssize_t w = send(session.localFd, rbuf + sent, (size_t)n - sent, 0);
                if (w <= 0) {
                    [self closeSession:session];
                    return;
                }
                sent += (size_t)w;
            }
        }
        [self closeSession:session];
    });

    uint8_t buf[16384];
    while (!session.closed) {
        ssize_t n = recv(session.localFd, buf, sizeof(buf), 0);
        if (n <= 0) break;
        [self forwardClientToServerBytes:buf length:(size_t)n session:session];
    }
    [self closeSession:session];
}

- (void)closeSession:(HtthTunnelSession *)session {
    BOOL shouldClose = NO;
    [session.sendLock lock];
    if (!session.closed) {
        session.closed = YES;
        shouldClose = YES;
    }
    [session.sendLock unlock];
    if (!shouldClose) return;

    if (session.wsTask) {
        [session.wsTask cancelWithCloseCode:NSURLSessionWebSocketCloseCodeNormalClosure reason:nil];
        session.wsTask = nil;
    }
    if (session.urlSession) {
        [session.urlSession invalidateAndCancel];
        session.urlSession = nil;
    }
    if (session.directFd >= 0) {
        shutdown(session.directFd, SHUT_RDWR);
        close(session.directFd);
        session.directFd = -1;
    }
    if (session.localFd >= 0) {
        shutdown(session.localFd, SHUT_RDWR);
        close(session.localFd);
        session.localFd = -1;
    }
    [self.sessionsLock lock];
    [self.activeSessions removeObject:session];
    [self.sessionsLock unlock];
}

@end
