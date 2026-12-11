#import "TiDbClient.h"
#import <CFNetwork/CFNetwork.h>
#import <CommonCrypto/CommonDigest.h>
#import <Security/Security.h>
#import <arpa/inet.h>
#import <netdb.h>
#import <sys/socket.h>
#import <unistd.h>

@implementation HtthRoomEndpoint
@end

static const uint32_t kClientLongPassword = 0x00000001;
static const uint32_t kClientConnectWithDb = 0x00000008;
static const uint32_t kClientProtocol41 = 0x00000200;
static const uint32_t kClientSSL = 0x00000800;
static const uint32_t kClientTransactions = 0x00002000;
static const uint32_t kClientSecureConnection = 0x00008000;
static const uint32_t kClientPluginAuth = 0x00080000;

static BOOL readExactStream(CFReadStreamRef rs, uint8_t *buf, size_t len) {
    size_t got = 0;
    while (got < len) {
        CFIndex n = CFReadStreamRead(rs, buf + got, (CFIndex)(len - got));
        if (n <= 0) return NO;
        got += (size_t)n;
    }
    return YES;
}

static BOOL writeExactStream(CFWriteStreamRef ws, const uint8_t *buf, size_t len) {
    size_t sent = 0;
    while (sent < len) {
        CFIndex n = CFWriteStreamWrite(ws, buf + sent, (CFIndex)(len - sent));
        if (n <= 0) return NO;
        sent += (size_t)n;
    }
    return YES;
}

static NSData *readMysqlPacket(CFReadStreamRef rs, uint8_t *seqOut) {
    NSMutableData *full = nil;
    while (1) {
        uint8_t hdr[4];
        if (!readExactStream(rs, hdr, 4)) return nil;
        uint32_t len = (uint32_t)hdr[0] | ((uint32_t)hdr[1] << 8) | ((uint32_t)hdr[2] << 16);
        if (seqOut) *seqOut = (uint8_t)(hdr[3] + 1);
        NSMutableData *chunk = [NSMutableData dataWithLength:len];
        if (len > 0 && !readExactStream(rs, (uint8_t *)chunk.mutableBytes, len)) return nil;
        if (len < 0xFFFFFF) {
            if (!full) return chunk;
            [full appendData:chunk];
            return full;
        }
        if (!full) full = [NSMutableData dataWithCapacity:len * 2];
        [full appendData:chunk];
    }
}

static BOOL writeMysqlPacket(CFWriteStreamRef ws, NSData *payload, uint8_t *seqIO) {
    const uint8_t *bytes = (const uint8_t *)payload.bytes;
    size_t total = payload.length;
    size_t off = 0;
    do {
        uint32_t chunk = (uint32_t)((total - off) > 0xFFFFFF ? 0xFFFFFF : (total - off));
        uint8_t hdr[4];
        hdr[0] = (uint8_t)(chunk & 0xFF);
        hdr[1] = (uint8_t)((chunk >> 8) & 0xFF);
        hdr[2] = (uint8_t)((chunk >> 16) & 0xFF);
        hdr[3] = (*seqIO)++;
        if (!writeExactStream(ws, hdr, 4)) return NO;
        if (chunk > 0 && !writeExactStream(ws, bytes + off, chunk)) return NO;
        off += chunk;
    } while (off < total);
    return YES;
}

static uint64_t readLenEncInt(const uint8_t *b, size_t len, size_t *pos) {
    if (*pos >= len) return 0;
    uint8_t first = b[(*pos)++];
    if (first < 0xFB) return first;
    if (first == 0xFC && *pos + 2 <= len) {
        uint64_t v = (uint64_t)b[*pos] | ((uint64_t)b[*pos + 1] << 8);
        *pos += 2;
        return v;
    }
    if (first == 0xFD && *pos + 3 <= len) {
        uint64_t v = (uint64_t)b[*pos] | ((uint64_t)b[*pos + 1] << 8) | ((uint64_t)b[*pos + 2] << 16);
        *pos += 3;
        return v;
    }
    if (first == 0xFE && *pos + 8 <= len) {
        uint64_t v = 0;
        for (int i = 0; i < 8; i++) v |= ((uint64_t)b[*pos + i] << (8 * i));
        *pos += 8;
        return v;
    }
    return 0;
}

static void appendInt32LE(NSMutableData *d, uint32_t v) {
    uint8_t b[4] = {
        (uint8_t)(v & 0xFF),
        (uint8_t)((v >> 8) & 0xFF),
        (uint8_t)((v >> 16) & 0xFF),
        (uint8_t)((v >> 24) & 0xFF)
    };
    [d appendBytes:b length:4];
}

static int connectRawTcp(NSString *host, int port, int timeoutSec) {
    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;

    char portStr[16];
    snprintf(portStr, sizeof(portStr), "%d", port);
    struct addrinfo *res = NULL;
    if (getaddrinfo(host.UTF8String, portStr, &hints, &res) != 0 || !res) {
        return -1;
    }
    int fd = -1;
    for (struct addrinfo *p = res; p != NULL; p = p->ai_next) {
        fd = socket(p->ai_family, p->ai_socktype, p->ai_protocol);
        if (fd < 0) continue;
        struct timeval tv;
        tv.tv_sec = timeoutSec;
        tv.tv_usec = 0;
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
        int one = 1;
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
        if (connect(fd, p->ai_addr, p->ai_addrlen) == 0) {
            break;
        }
        close(fd);
        fd = -1;
    }
    freeaddrinfo(res);
    return fd;
}

@implementation HtthTiDbClient

+ (nullable NSDictionary *)loadBundledConfig {
    NSString *path = [[NSBundle mainBundle] pathForResource:@"htth_tidb" ofType:@"json"];
    if (!path) return nil;
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [obj isKindOfClass:[NSDictionary class]] ? (NSDictionary *)obj : nil;
}

+ (NSData *)scrambleNativePassword:(NSString *)password salt:(NSData *)salt {
    if (!password || password.length == 0) return [NSData data];
    NSData *pw = [password dataUsingEncoding:NSUTF8StringEncoding];
    uint8_t s1[CC_SHA1_DIGEST_LENGTH];
    uint8_t s2[CC_SHA1_DIGEST_LENGTH];
    uint8_t out[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(pw.bytes, (CC_LONG)pw.length, s1);
    CC_SHA1(s1, CC_SHA1_DIGEST_LENGTH, s2);

    CC_SHA1_CTX ctx;
    CC_SHA1_Init(&ctx);
    size_t saltLen = salt.length > 20 ? 20 : salt.length;
    CC_SHA1_Update(&ctx, salt.bytes, (CC_LONG)saltLen);
    CC_SHA1_Update(&ctx, s2, CC_SHA1_DIGEST_LENGTH);
    CC_SHA1_Final(out, &ctx);

    for (int i = 0; i < CC_SHA1_DIGEST_LENGTH; i++) {
        out[i] ^= s1[i];
    }
    return [NSData dataWithBytes:out length:CC_SHA1_DIGEST_LENGTH];
}

+ (nullable HtthRoomEndpoint *)fetchRoomEndpointWithConfig:(NSDictionary *)cfg error:(NSError **)outError {
    NSString *host = cfg[@"host"];
    int port = cfg[@"port"] ? [cfg[@"port"] intValue] : 4000;
    NSString *user = cfg[@"user"];
    NSString *password = cfg[@"password"];
    NSString *database = cfg[@"database"];
    if (!host || !user || !password || !database) {
        if (outError) *outError = [NSError errorWithDomain:@"HTTH" code:1 userInfo:@{NSLocalizedDescriptionKey: @"Invalid htth_tidb.json"}];
        return nil;
    }

    int fd = connectRawTcp(host, port, 8);
    if (fd < 0) {
        if (outError) *outError = [NSError errorWithDomain:@"HTTH" code:2 userInfo:@{NSLocalizedDescriptionKey: @"Cannot connect to TiDB"}];
        return nil;
    }

    CFReadStreamRef rs = NULL;
    CFWriteStreamRef ws = NULL;
    CFStreamCreatePairWithSocket(kCFAllocatorDefault, fd, &rs, &ws);
    CFReadStreamSetProperty(rs, kCFStreamPropertyShouldCloseNativeSocket, kCFBooleanTrue);
    CFWriteStreamSetProperty(ws, kCFStreamPropertyShouldCloseNativeSocket, kCFBooleanTrue);
    CFReadStreamOpen(rs);
    CFWriteStreamOpen(ws);

    HtthRoomEndpoint *result = nil;
    @try {
        uint8_t seq = 0;
        NSData *hs = readMysqlPacket(rs, &seq);
        if (!hs || hs.length < 20) {
            return nil;
        }
        const uint8_t *b = (const uint8_t *)hs.bytes;
        if (b[0] == 0xFF) return nil;

        size_t pos = 1;
        while (pos < hs.length && b[pos] != 0) pos++;
        pos++; // NUL
        pos += 4; // conn id
        uint8_t salt[20];
        memset(salt, 0, sizeof(salt));
        if (pos + 8 > hs.length) return nil;
        memcpy(salt, b + pos, 8);
        pos += 8 + 1 + 2; // salt1 + filler + capLow
        if (pos + 16 < hs.length) {
            pos += 1 + 2 + 2; // charset + status + capHigh
            uint8_t authLen = b[pos++];
            pos += 10; // reserved
            size_t salt2Len = authLen > 8 ? (size_t)(authLen - 8) : 13;
            size_t copyLen = salt2Len < 12 ? salt2Len : 12;
            if (pos + copyLen <= hs.length) {
                memcpy(salt + 8, b + pos, copyLen);
            }
        }

        uint32_t caps = kClientLongPassword | kClientProtocol41 | kClientSSL
                | kClientTransactions | kClientSecureConnection
                | kClientConnectWithDb | kClientPluginAuth;

        // 1. Send SSLRequest (32 bytes)
        NSMutableData *sslReq = [NSMutableData dataWithCapacity:32];
        appendInt32LE(sslReq, caps);
        appendInt32LE(sslReq, 0x01000000);
        uint8_t cs = 45;
        [sslReq appendBytes:&cs length:1];
        uint8_t zeros[23] = {0};
        [sslReq appendBytes:zeros length:23];
        if (!writeMysqlPacket(ws, sslReq, &seq)) return nil;

        // 2. Upgrade the existing TCP stream to TLS with SNI = host
        NSDictionary *sslProps = @{
            (NSString *)kCFStreamSSLLevel: (NSString *)kCFStreamSocketSecurityLevelNegotiatedSSL,
            (NSString *)kCFStreamSSLPeerName: host,
            (NSString *)kCFStreamSSLValidatesCertificateChain: @YES,
        };
        CFReadStreamSetProperty(rs, kCFStreamPropertySSLSettings, (__bridge CFDictionaryRef)sslProps);
        CFWriteStreamSetProperty(ws, kCFStreamPropertySSLSettings, (__bridge CFDictionaryRef)sslProps);

        // 3. Send HandshakeResponse41
        NSData *authResp = [self scrambleNativePassword:password salt:[NSData dataWithBytes:salt length:20]];
        NSMutableData *resp = [NSMutableData dataWithCapacity:128];
        appendInt32LE(resp, caps);
        appendInt32LE(resp, 0x01000000);
        [resp appendBytes:&cs length:1];
        [resp appendBytes:zeros length:23];
        [resp appendData:[user dataUsingEncoding:NSUTF8StringEncoding]];
        uint8_t nul = 0;
        [resp appendBytes:&nul length:1];
        uint8_t authRespLen = (uint8_t)authResp.length;
        [resp appendBytes:&authRespLen length:1];
        [resp appendData:authResp];
        [resp appendData:[database dataUsingEncoding:NSUTF8StringEncoding]];
        [resp appendBytes:&nul length:1];
        const char *pluginName = "mysql_native_password";
        [resp appendBytes:pluginName length:strlen(pluginName) + 1];
        if (!writeMysqlPacket(ws, resp, &seq)) return nil;

        NSData *authRes = readMysqlPacket(rs, &seq);
        if (!authRes || authRes.length == 0) return nil;
        const uint8_t *ab = (const uint8_t *)authRes.bytes;
        if (ab[0] == 0xFE) {
            size_t p = 1;
            while (p < authRes.length && ab[p] != 0) p++;
            NSString *swPlugin = [[NSString alloc] initWithBytes:ab + 1 length:p - 1 encoding:NSASCIIStringEncoding];
            p++;
            NSData *newSalt = (p < authRes.length) ? [NSData dataWithBytes:ab + p length:MIN((size_t)20, authRes.length - p)] : [NSData data];
            NSData *reply = nil;
            if ([swPlugin isEqualToString:@"mysql_native_password"]) {
                reply = [self scrambleNativePassword:password salt:newSalt];
            } else {
                NSMutableData *pw = [[password dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
                [pw appendBytes:&nul length:1];
                reply = pw;
            }
            if (!writeMysqlPacket(ws, reply, &seq)) return nil;
            authRes = readMysqlPacket(rs, &seq);
            if (!authRes || authRes.length == 0) return nil;
            ab = (const uint8_t *)authRes.bytes;
        }
        if (ab[0] != 0x00) return nil;

        // 4. Query htth_autohost_status
        seq = 0;
        const char *sql = "SELECT state, endpoint FROM htth_autohost_status WHERE id=1";
        NSMutableData *q = [NSMutableData dataWithCapacity:1 + strlen(sql)];
        uint8_t comQuery = 0x03;
        [q appendBytes:&comQuery length:1];
        [q appendBytes:sql length:strlen(sql)];
        if (!writeMysqlPacket(ws, q, &seq)) return nil;

        NSData *colHdr = readMysqlPacket(rs, &seq);
        if (!colHdr || colHdr.length == 0 || ((const uint8_t *)colHdr.bytes)[0] == 0xFF) return nil;
        size_t off = 0;
        uint64_t colCount = readLenEncInt((const uint8_t *)colHdr.bytes, colHdr.length, &off);
        for (uint64_t i = 0; i < colCount; i++) {
            if (!readMysqlPacket(rs, &seq)) return nil;
        }
        readMysqlPacket(rs, &seq); // EOF after column defs

        NSData *row = readMysqlPacket(rs, &seq);
        if (row && row.length > 0 && !(((const uint8_t *)row.bytes)[0] == 0xFE && row.length < 9)) {
            const uint8_t *rb = (const uint8_t *)row.bytes;
            size_t rp = 0;
            NSMutableArray<NSString *> *cols = [NSMutableArray array];
            for (uint64_t c = 0; c < colCount; c++) {
                if (rp >= row.length || rb[rp] == 0xFB) {
                    if (rp < row.length && rb[rp] == 0xFB) rp++;
                    [cols addObject:@""];
                } else {
                    uint64_t clen = readLenEncInt(rb, row.length, &rp);
                    NSString *val = [[NSString alloc] initWithBytes:rb + rp length:(NSUInteger)clen encoding:NSUTF8StringEncoding];
                    rp += (size_t)clen;
                    [cols addObject:val ?: @""];
                }
            }
            if (cols.count >= 2) {
                HtthRoomEndpoint *ep = [[HtthRoomEndpoint alloc] init];
                ep.state = cols[0];
                if ([ep.state isEqualToString:@"ready"] && cols[1].length > 0) {
                    NSData *jdata = [cols[1] dataUsingEncoding:NSUTF8StringEncoding];
                    NSDictionary *jobj = [NSJSONSerialization JSONObjectWithData:jdata options:0 error:nil];
                    if ([jobj isKindOfClass:[NSDictionary class]]) {
                        ep.mode = jobj[@"mode"] ?: @"tunnel";
                        ep.host = jobj[@"host"] ?: @"";
                        ep.port = jobj[@"port"] ? [jobj[@"port"] integerValue] : 443;
                    }
                }
                result = ep;
            }
        }

        // Send COM_QUIT
        seq = 0;
        uint8_t quit = 0x01;
        writeMysqlPacket(ws, [NSData dataWithBytes:&quit length:1], &seq);
    } @finally {
        CFReadStreamClose(rs);
        CFWriteStreamClose(ws);
        CFRelease(rs);
        CFRelease(ws);
    }
    return result;
}

@end
