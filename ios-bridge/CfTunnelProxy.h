#ifndef HTTH_CF_TUNNEL_PROXY_H
#define HTTH_CF_TUNNEL_PROXY_H

#import <Foundation/Foundation.h>

@interface HtthCfTunnelProxy : NSObject
+ (instancetype)sharedProxy;
- (uint16_t)startProxy;
- (uint16_t)localPort;
- (BOOL)isLockMapEnabled;
- (BOOL)toggleLockMap;
@end

#endif
