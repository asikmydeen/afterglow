// The one place that knows the Keychain. A service's key is kept by the system, under the name of this app and the
// service, and never in a file of ours. This translation unit uses manual reference counting.
#import <Foundation/Foundation.h>
#import <Security/Security.h>

static NSMutableDictionary *query(NSString *service) {
    return [@{
        (__bridge id)kSecClass : (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService : @"app.afterglow.player",
        (__bridge id)kSecAttrAccount : service,
    } mutableCopy];
}

/// Calls `receive` once with the key of `service` and its length, or with "" and 0 when there is none.
/// Returns 0 when it was read, 1 when there is none, and 2 when it could not be read.
int64_t afterglow_keychain_get(const char *service, void (*receive)(const char *, int64_t)) {
    @autoreleasepool {
        NSString *name = [NSString stringWithUTF8String:service] ?: @"";
        NSMutableDictionary *q = query(name);
        q[(__bridge id)kSecReturnData] = @YES;
        q[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitOne;
        CFTypeRef out = NULL;
        OSStatus why = SecItemCopyMatching((__bridge CFDictionaryRef)q, &out);
        if (why == errSecItemNotFound) { receive("", 0); return 1; }
        if (why != errSecSuccess || out == NULL) { receive("", 0); return 2; }
        NSData *data = CFBridgingRelease(out);
        NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        const char *utf8 = text.UTF8String ?: "";
        receive(utf8, (int64_t)strlen(utf8));
        return 0;
    }
}

/// Keeps `key` for `service`. Returns 0, or 2 when the system would not have it.
int64_t afterglow_keychain_set(const char *service, const char *key) {
    @autoreleasepool {
        NSString *name = [NSString stringWithUTF8String:service] ?: @"";
        NSString *text = [NSString stringWithUTF8String:key] ?: @"";
        NSMutableDictionary *q = query(name);
        NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
        OSStatus why = SecItemUpdate((__bridge CFDictionaryRef)q, (__bridge CFDictionaryRef)@{(__bridge id)kSecValueData : data});
        if (why == errSecItemNotFound) {
            q[(__bridge id)kSecValueData] = data;
            q[(__bridge id)kSecAttrAccessible] = (__bridge id)kSecAttrAccessibleAfterFirstUnlock;
            why = SecItemAdd((__bridge CFDictionaryRef)q, NULL);
        }
        return why == errSecSuccess ? 0 : 2;
    }
}

/// Forgets the key of `service`. Returns 0, whether there was one or not.
int64_t afterglow_keychain_remove(const char *service) {
    @autoreleasepool {
        NSString *name = [NSString stringWithUTF8String:service] ?: @"";
        SecItemDelete((__bridge CFDictionaryRef)query(name));
        return 0;
    }
}
