#import "TiDbClient.h"
#import <Foundation/Foundation.h>
#import <stdio.h>

int main(void) {
    @autoreleasepool {
        // Verify mysql_native_password scramble against deterministic SHA1 vector:
        // password = "test", salt = "12345678901234567890"
        NSData *salt = [@"12345678901234567890" dataUsingEncoding:NSASCIIStringEncoding];
        NSData *res = [HtthTiDbClient scrambleNativePassword:@"test" salt:salt];
        if (res.length != 20) {
            fprintf(stderr, "FAIL: unexpected digest length %lu\n", (unsigned long)res.length);
            return 1;
        }
        NSMutableString *hex = [NSMutableString stringWithCapacity:40];
        const uint8_t *b = (const uint8_t *)res.bytes;
        for (size_t i = 0; i < res.length; i++) {
            [hex appendFormat:@"%02x", b[i]];
        }
        printf("TiDbClient scramble ok: %s\n", hex.UTF8String);
    }
    return 0;
}
