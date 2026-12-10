#import "TVPlatform.h"
#import <Security/Security.h>
#import "../../LiveContainer/UIKitPrivate.h"
#import "../../LiveContainer/utils.h"
#include <signal.h>

BOOL TVRelaunch(void (^completion)(NSError *)) {
    Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    if (![workspaceClass respondsToSelector:@selector(defaultWorkspace)]) return NO;
    LSApplicationWorkspace *workspace = [workspaceClass defaultWorkspace];
    BOOL configurationAPI = [workspace respondsToSelector:@selector(openApplicationWithBundleIdentifier:configuration:completionHandler:)];
    BOOL usingConfigurationAPI = [workspace respondsToSelector:@selector(openApplicationWithBundleIdentifier:usingConfiguration:completionHandler:)];
    if (!configurationAPI && !usingConfigurationAPI) return NO;
    NSString *bundleID = NSUserDefaults.lcMainBundle.bundleIdentifier;
    // Relaunch sequence: the guest can only take over in a fresh process
    // (LCBootstrap runs before UIKit starts), so the system has to start
    // TVContainer again after this process dies. Device evidence
    // (1.0.16-1.0.18): chaining the requests -- firing the second open
    // inside the first completion handler and killing synchronously --
    // lands on the tvOS home screen; the selection persists, so tapping
    // TVContainer again enters the guest. The second request dies with
    // the process before LaunchServices has registered it. Upstream
    // LiveContainer on iOS instead fires its open requests up front and
    // kills inside the first completion, so the remaining requests are
    // already registered with LaunchServices and still pending when the
    // process dies, forcing a fresh launch. Mirror that here, with one
    // extra request for tvOS scheduling slack, and attach a payload URL
    // (our own tvcontainer:// scheme, host "relaunch", ignored by the
    // URL handler) so each request is a URL delivery the system must
    // hand to a live process rather than a plain foreground no-op.
    [NSUserDefaults.lcUserDefaults synchronize];
    const NSUInteger requestCount = 3;
    __block NSUInteger failures = 0;
    __block BOOL finished = NO;
    void (^fail)(NSError *) = ^(NSError *error) {
        if (finished) return;
        finished = YES;
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(error ?: [NSError errorWithDomain:@"TVContainer" code:1 userInfo:@{NSLocalizedDescriptionKey: @"tvOS refused the relaunch request. Close and reopen TVContainer to launch the selected app."}]);
        });
    };
    for (NSUInteger i = 0; i < requestCount; i++) {
        _LSOpenConfiguration *configuration = [NSClassFromString(@"_LSOpenConfiguration") new];
        if ([configuration respondsToSelector:@selector(setFrontBoardOptions:)]) {
            configuration.frontBoardOptions = @{FBSOpenApplicationOptionKeyPayloadURL:
                [NSURL URLWithString:@"tvcontainer://relaunch"]};
        }
        void (^handler)(BOOL, NSError *) = ^(BOOL success, NSError *error) {
            if (finished) return;
            if (!success) {
                if (++failures >= requestCount) fail(error);
                return;
            }
            // First completed request: die now, while the other requests
            // fired up front are still pending with LaunchServices.
            finished = YES;
            kill(getpid(), SIGKILL);
        };
        if (configurationAPI) [workspace openApplicationWithBundleIdentifier:bundleID configuration:configuration completionHandler:handler];
        else [workspace openApplicationWithBundleIdentifier:bundleID usingConfiguration:configuration completionHandler:handler];
    }
    // If LaunchServices never answers, surface an error instead of leaving
    // the launcher waiting forever; the selection stays queued either way.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        fail(nil);
    });
    return YES;
}

NSURL *TVStorageRoot(void) {
    const char *hostHome = getenv("LC_HOST_HOME_PATH") ?: getenv("HOME");
    return [NSURL fileURLWithPath:[NSString stringWithFormat:@"%s/Library/Caches/TVContainer", hostHome] isDirectory:YES];
}

NSString *TVTopShelfLaunchFolder(NSURL *url) {
    NSURLComponents *parts = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    if (![parts.scheme.lowercaseString isEqualToString:@"tvcontainer"] ||
        ![parts.host isEqualToString:@"top-shelf"] || parts.path.length ||
        parts.user || parts.password || parts.port || parts.fragment || parts.queryItems.count != 1) return nil;
    NSURLQueryItem *item = parts.queryItems.firstObject;
    NSString *folder = item.value;
    if (![item.name isEqualToString:@"app"] || ![folder.pathExtension isEqualToString:@"app"] ||
        ![[NSUUID alloc] initWithUUIDString:folder.stringByDeletingPathExtension]) return nil;
    return folder;
}

void TVLaunchGuestFolder(NSString *folder, void (^completion)(NSError *)) {
    if (![folder.lastPathComponent isEqualToString:folder] || ![folder.pathExtension isEqualToString:@"app"]) {
        completion([NSError errorWithDomain:@"TVContainer" code:1 userInfo:@{NSLocalizedDescriptionKey: @"Invalid app path."}]);
        return;
    }
    NSURL *apps = [TVStorageRoot() URLByAppendingPathComponent:@"Documents/Applications" isDirectory:YES];
    NSURL *app = [apps URLByAppendingPathComponent:folder isDirectory:YES];
    NSDictionary *metadata = [NSDictionary dictionaryWithContentsOfURL:[app URLByAppendingPathComponent:@"LCAppInfo.plist"]];
    NSString *container = metadata[@"LCDataUUID"];
    if (![container isKindOfClass:NSString.class] || ![[NSUUID alloc] initWithUUIDString:container]) {
        completion([NSError errorWithDomain:@"TVContainer" code:1 userInfo:@{NSLocalizedDescriptionKey: @"The app or its container is missing. Reinstall it from its URL."}]);
        return;
    }
    if ([NSUserDefaults.guestAppInfo[@"LCDataUUID"] isEqual:container]) return;
    NSUserDefaults *defaults = NSUserDefaults.lcUserDefaults ?: NSUserDefaults.standardUserDefaults;
    [defaults setObject:folder forKey:@"selected"];
    [defaults setObject:container forKey:@"selectedContainer"];
    [defaults synchronize];
    if (!TVRelaunch(completion)) {
        completion([NSError errorWithDomain:@"TVContainer" code:1 userInfo:@{NSLocalizedDescriptionKey: @"tvOS could not relaunch TVContainer. Close and reopen it to launch the selected guest."}]);
    }
}

static NSDictionary *identityQuery(void) {
    return @{(__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
             (__bridge id)kSecAttrService: @"com.kdt.tvcontainer.signing",
             (__bridge id)kSecAttrAccount: @"identity"};
}

NSDictionary *TVReadSigningIdentity(void) {
    NSMutableDictionary *query = identityQuery().mutableCopy;
    query[(__bridge id)kSecReturnData] = @YES;
    CFTypeRef result = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)query, &result) != errSecSuccess) return nil;
    NSData *data = CFBridgingRelease(result);
    return [NSPropertyListSerialization propertyListWithData:data options:0 format:nil error:nil];
}

static BOOL checkStatus(OSStatus status, NSError **error) {
    if (status == errSecSuccess) return YES;
    if (error) *error = [NSError errorWithDomain:NSOSStatusErrorDomain code:status userInfo:nil];
    return NO;
}

BOOL TVSaveSigningIdentity(NSData *certificate, NSString *password, NSError **error) {
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:@{@"certificate": certificate, @"password": password}
        format:NSPropertyListBinaryFormat_v1_0 options:0 error:error];
    if (!data) return NO;
    NSDictionary *attributes = @{(__bridge id)kSecValueData: data,
        (__bridge id)kSecAttrAccessible: (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly};
    OSStatus status = SecItemUpdate((__bridge CFDictionaryRef)identityQuery(), (__bridge CFDictionaryRef)attributes);
    if (status == errSecItemNotFound) {
        NSMutableDictionary *query = identityQuery().mutableCopy;
        [query addEntriesFromDictionary:attributes];
        status = SecItemAdd((__bridge CFDictionaryRef)query, NULL);
    }
    return checkStatus(status, error);
}

BOOL TVRemoveSigningIdentity(NSError **error) {
    OSStatus status = SecItemDelete((__bridge CFDictionaryRef)identityQuery());
    return checkStatus(status == errSecItemNotFound ? errSecSuccess : status, error);
}

BOOL TVSaveSigningIdentityIfAbsent(NSData *certificate, NSString *password, NSError **error) {
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:@{@"certificate": certificate, @"password": password}
        format:NSPropertyListBinaryFormat_v1_0 options:0 error:error];
    if (!data) return NO;
    NSMutableDictionary *query = identityQuery().mutableCopy;
    query[(__bridge id)kSecValueData] = data;
    query[(__bridge id)kSecAttrAccessible] = (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly;
    // A TCP import must never update an existing identity, including a race
    // with a different importer between validation and this Keychain call.
    OSStatus status = SecItemAdd((__bridge CFDictionaryRef)query, NULL);
    if (status == errSecDuplicateItem) {
        if (error) *error = [NSError errorWithDomain:@"TVContainer" code:status
            userInfo:@{NSLocalizedDescriptionKey:@"A signing certificate is already installed. It was not replaced."}];
        return NO;
    }
    return checkStatus(status, error);
}
