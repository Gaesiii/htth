#ifndef HTTH_TIDB_CLIENT_H
#define HTTH_TIDB_CLIENT_H

#import <Foundation/Foundation.h>

@interface HtthRoomEndpoint : NSObject
@property (nonatomic, copy) NSString *state;
@property (nonatomic, copy) NSString *mode;
@property (nonatomic, copy) NSString *host;
@property (nonatomic, assign) NSInteger port;
@end

@interface HtthTiDbClient : NSObject
+ (nullable NSDictionary *)loadBundledConfig;
+ (nullable HtthRoomEndpoint *)fetchRoomEndpointWithConfig:(NSDictionary *)cfg error:(NSError **)outError;
+ (NSData *)scrambleNativePassword:(NSString *)password salt:(NSData *)salt;
@end

#endif
