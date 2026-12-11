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
    // TVContainer again after this process dies. Device evidence:
    // 1.0.16-1.0.18 chained the requests (second open fired inside the
    // first completion, then a synchronous kill) and landed on the tvOS
    // home screen; the selection persisted, so tapping TVContainer again
    // entered the guest. 1.0.20 fired the requests up front like upstream
    // LiveContainer on iOS, but also attached a frontBoardOptions payload
    // URL (tvcontainer://relaunch) -- and every launch then failed with
    // OSStatus -50 (paramErr): tvOS LaunchServices rejects that option
    // dictionary, so guests stopped opening at all. Keep the up-front
    // firing (the remaining requests are already registered and pending
    // when the process dies in the first completion, forcing a fresh
    // launch) but use upstream's exact parameters: one shared
    // _LSOpenConfiguration with frontBoardOptions left nil, which is the
    // configuration that opened guests on device in 1.0.18.
    [NSUserDefaults.lcUserDefaults synchronize];
    // Two requests, like upstream LiveContainer (tries = 2): one
    // completes against the still-running process and we die inside
    // that completion, the other is still pending with LaunchServices
    // and forces the fresh launch. A third pending request only risks
    // an extra foreground cycle after the new process connects,
    // prolonging the tvOS home-screen flash that process-restart
    // takeover cannot avoid entirely (FrontBoard shows Home between
    // this process dying and the new scene's first frame).
    const NSUInteger requestCount = 2;
    __block NSUInteger failures = 0;
    __block BOOL finished = NO;
    void (^fail)(NSError *) = ^(NSError *error) {
        if (finished) return;
        finished = YES;
        dispatch_async(dispatch_get_main_queue(), ^{
            // Never surface the raw OSStatus error; tell the user what to
            // do instead, keeping the code for diagnosis.
            NSString *message = error
                ? [NSString stringWithFormat:@"启动失败：tvOS 拒绝了重启请求（错误 %ld）。所选应用已保持排队，关闭并重新打开 TVContainer 即可进入。", (long)error.code]
                : @"启动失败：tvOS 没有响应重启请求。所选应用已保持排队，关闭并重新打开 TVContainer 即可进入。";
            completion([NSError errorWithDomain:@"TVContainer" code:1 userInfo:@{NSLocalizedDescriptionKey: message}]);
        });
    };
    _LSOpenConfiguration *configuration = [NSClassFromString(@"_LSOpenConfiguration") new];
    for (NSUInteger i = 0; i < requestCount; i++) {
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
        completion([NSError errorWithDomain:@"TVContainer" code:1 userInfo:@{NSLocalizedDescriptionKey: @"应用路径无效，请重新安装该应用。"}]);
        return;
    }
    NSURL *apps = [TVStorageRoot() URLByAppendingPathComponent:@"Documents/Applications" isDirectory:YES];
    NSURL *app = [apps URLByAppendingPathComponent:folder isDirectory:YES];
    NSDictionary *metadata = [NSDictionary dictionaryWithContentsOfURL:[app URLByAppendingPathComponent:@"LCAppInfo.plist"]];
    NSString *container = metadata[@"LCDataUUID"];
    if (![container isKindOfClass:NSString.class] || ![[NSUUID alloc] initWithUUIDString:container]) {
        completion([NSError errorWithDomain:@"TVContainer" code:1 userInfo:@{NSLocalizedDescriptionKey: @"应用或其数据容器已丢失，请重新安装该应用。"}]);
        return;
    }
    if ([NSUserDefaults.guestAppInfo[@"LCDataUUID"] isEqual:container]) return;
    NSUserDefaults *defaults = NSUserDefaults.lcUserDefaults ?: NSUserDefaults.standardUserDefaults;
    [defaults setObject:folder forKey:@"selected"];
    [defaults setObject:container forKey:@"selectedContainer"];
    [defaults synchronize];
    if (!TVRelaunch(completion)) {
        completion([NSError errorWithDomain:@"TVContainer" code:1 userInfo:@{NSLocalizedDescriptionKey: @"启动失败：tvOS 无法重启 TVContainer。所选应用已保持排队，关闭并重新打开 TVContainer 即可进入。"}]);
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
