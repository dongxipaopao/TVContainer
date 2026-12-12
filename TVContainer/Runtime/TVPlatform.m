#import "TVPlatform.h"
#import <Security/Security.h>
#import "../../LiveContainer/UIKitPrivate.h"
#import "../../LiveContainer/utils.h"
#include <signal.h>
#include <unistd.h>
#include <errno.h>
#include <string.h>
#include <stdlib.h>
#include <dlfcn.h>
extern char **environ;

// Relaunch diagnostics, visible in Settings (About) so a screenshot
// shows exactly why the no-flash exec path did or did not run on
// device, instead of guessing from the home-screen flash. Written to
// a file under the host storage root (readable from the container UI
// regardless of which defaults domain the guest process had) and
// mirrored into lcUserDefaults.
static void TVWriteRelaunchDiag(NSString *line) {
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.dateFormat = @"MM-dd HH:mm:ss";
    NSString *stamped = [NSString stringWithFormat:@"%@ %@", [formatter stringFromDate:[NSDate date]], line];
    NSURL *file = [TVStorageRoot() URLByAppendingPathComponent:@"relaunch-diag.txt"];
    [[NSFileManager defaultManager] createDirectoryAtURL:TVStorageRoot()
                             withIntermediateDirectories:YES attributes:nil error:nil];
    [stamped writeToURL:file atomically:YES encoding:NSUTF8StringEncoding error:nil];
    [NSUserDefaults.lcUserDefaults setObject:stamped forKey:@"tvRelaunchDiag"];
    [NSUserDefaults.lcUserDefaults synchronize];
}

NSString *TVRelaunchDiagnostic(void) {
    NSURL *file = [TVStorageRoot() URLByAppendingPathComponent:@"relaunch-diag.txt"];
    NSString *line = [NSString stringWithContentsOfURL:file encoding:NSUTF8StringEncoding error:nil];
    if (!line.length) line = [NSUserDefaults.lcUserDefaults stringForKey:@"tvRelaunchDiag"];
    return line ?: @"";
}

// First choice for a relaunch: execve our own executable in place. The
// selection is already queued in defaults, so the fresh image's
// LCBootstrap reads it and takes over as the target guest (or the
// library) exactly like a cold start -- but the process never dies, so
// FrontBoard never drops to the tvOS home screen in between, which is
// the flash the kill-and-relaunch path below cannot avoid. 1.0.27
// device evidence: switching and returning to the library still
// flashed the home screen, so execve either was refused by the app
// sandbox (process-exec is denied to third-party apps on iOS/tvOS;
// fork/posix_spawn of a new process is denied the same way, and
// FrontBoard/RunningBoard private launch APIs need entitlements a
// sideloaded app cannot hold) or the fresh image died before UIKit
// registered a scene. 1.0.28 therefore (a) retries with a cleaned
// environment (no DYLD_*/guest LC_*/LP_* variables leaking into the
// fresh image, which could make dyld or LCBootstrap abort it), (b)
// tries posix_spawn with POSIX_SPAWN_SETEXEC as a second in-place
// exec spelling, and (c) records both errnos where Settings can show
// them. Environment is restored to the host container first (a guest
// process runs with HOME/TMPDIR rewritten to its data container), and
// put back if exec fails so the still-running guest is untouched.
static NSString *TVTryExecRelaunch(void) {
    NSString *executable = NSUserDefaults.lcMainBundle.executablePath;
    if (!executable.length) return @"exec: no executable path";
    const char *hostHome = getenv("LC_HOST_HOME_PATH");
    if (!hostHome || !hostHome[0]) hostHome = getenv("HOME");
    if (!hostHome || !hostHome[0]) return @"exec: no host home";
    static const char *keys[] = {"HOME", "CFFIXED_USER_HOME", "TMPDIR",
                                 "LC_HOME_PATH", "LP_HOME_PATH", "LC_GLOBAL_TWEAKS_FOLDER"};
    char *saved[sizeof(keys) / sizeof(keys[0])] = {0};
    for (size_t i = 0; i < sizeof(keys) / sizeof(keys[0]); i++) {
        const char *value = getenv(keys[i]);
        saved[i] = value ? strdup(value) : NULL;
    }
    setenv("HOME", hostHome, 1);
    setenv("CFFIXED_USER_HOME", hostHome, 1);
    unsetenv("TMPDIR");
    unsetenv("LC_HOME_PATH");
    unsetenv("LP_HOME_PATH");
    unsetenv("LC_GLOBAL_TWEAKS_FOLDER");
    [NSUserDefaults.lcUserDefaults synchronize];
    // Cleaned envp for the fresh image: drop dyld injection and guest
    // container variables; keep the rest (incl. LC_HOST_HOME_PATH).
    size_t envCount = 0;
    for (char **e = environ; *e; e++) envCount++;
    char **cleanEnv = calloc(envCount + 1, sizeof(char *));
    size_t cleanCount = 0;
    for (char **e = environ; *e; e++) {
        if (!strncmp(*e, "DYLD_", 5) || !strncmp(*e, "LP_", 3)) continue;
        if (!strncmp(*e, "LC_", 3) && strncmp(*e, "LC_HOST_HOME_PATH=", 18)) continue;
        cleanEnv[cleanCount++] = *e;
    }
    char *const argv[] = {(char *)executable.fileSystemRepresentation, NULL};
    // execve is marked unavailable in the tvOS SDK headers; resolve it
    // at runtime. If the symbol or the sandbox refuses, we fall through.
    typedef int (*TVExecveFn)(const char *, char *const *, char *const *);
    TVExecveFn execFn = (TVExecveFn)dlsym(RTLD_DEFAULT, "execve");
    if (execFn) execFn(executable.fileSystemRepresentation, argv, cleanEnv);
    else errno = ENOSYS;
    int execErrno = errno;
    // Second spelling of in-place exec: posix_spawn + SETEXEC replaces
    // this process image without a fork. Same sandbox gate in theory,
    // but cheap to try and its errno is diagnostic either way.
    int spawnErrno = ENOSYS;
    typedef int (*TVSpawnFn)(pid_t *, const char *, const void *, void *,
                             char *const *, char *const *);
    typedef int (*TVSpawnAttrFn)(void **);
    typedef int (*TVSpawnAttrFlagsFn)(void *, short);
    TVSpawnFn spawnFn = (TVSpawnFn)dlsym(RTLD_DEFAULT, "posix_spawn");
    TVSpawnAttrFn attrInit = (TVSpawnAttrFn)dlsym(RTLD_DEFAULT, "posix_spawnattr_init");
    TVSpawnAttrFlagsFn attrSetFlags =
        (TVSpawnAttrFlagsFn)dlsym(RTLD_DEFAULT, "posix_spawnattr_setflags");
    TVSpawnAttrFn attrDestroy = (TVSpawnAttrFn)dlsym(RTLD_DEFAULT, "posix_spawnattr_destroy");
    if (spawnFn && attrInit && attrSetFlags) {
        void *attr = NULL;
        if (attrInit(&attr) == 0) {
            attrSetFlags(attr, 0x0400 /* POSIX_SPAWN_SETEXEC */);
            pid_t pid = 0;
            int rc = spawnFn(&pid, executable.fileSystemRepresentation,
                             NULL, attr, argv, cleanEnv);
            spawnErrno = rc ? rc : 0;
            if (attrDestroy) attrDestroy(&attr);
        }
    }
    free(cleanEnv);
    for (size_t i = 0; i < sizeof(keys) / sizeof(keys[0]); i++) {
        if (saved[i]) { setenv(keys[i], saved[i], 1); free(saved[i]); }
        else unsetenv(keys[i]);
    }
    [NSUserDefaults.lcUserDefaults setInteger:execErrno forKey:@"tvExecRelaunchErrno"];
    NSString *diag = [NSString stringWithFormat:
        @"exec errno=%d (%s), spawn-setexec errno=%d (%s)",
        execErrno, strerror(execErrno), spawnErrno, strerror(spawnErrno)];
    TVWriteRelaunchDiag(diag);
    return diag;
}

BOOL TVRelaunch(void (^completion)(NSError *)) {
    // 1.0.29 timing pass. Device evidence from 1.0.28: exec and
    // spawn-setexec both fail with errno=1 (EPERM) -- the sandbox
    // forbids in-place exec, so every switch/return pays the
    // kill-and-relaunch home-screen flash. What can still shrink is
    // (a) the work done before the relaunch requests reach
    // LaunchServices and (b) the chance a request batch is consumed
    // without a fresh process starting (which is what leaves the user
    // sitting on the tvOS home screen). So: once EPERM is on record,
    // skip the exec/spawn attempts entirely; fire the requests before
    // writing the diagnostic file; and if no request completes
    // promptly, re-fire fresh batches while this process is still
    // alive instead of giving up after one batch. The selection stays
    // queued in defaults throughout, so whichever batch lands, the
    // fresh process enters the chosen guest (or the library for
    // selected=ui) directly -- never the home screen as a destination.
    BOOL execRefused = [NSUserDefaults.lcUserDefaults integerForKey:@"tvExecRelaunchErrno"] == EPERM;
    NSString *execDiag = execRefused
        ? @"exec errno=1 (Operation not permitted, cached), spawn-setexec skipped"
        : TVTryExecRelaunch();
    Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    if (![workspaceClass respondsToSelector:@selector(defaultWorkspace)]) return NO;
    LSApplicationWorkspace *workspace = [workspaceClass defaultWorkspace];
    BOOL configurationAPI = [workspace respondsToSelector:@selector(openApplicationWithBundleIdentifier:configuration:completionHandler:)];
    BOOL usingConfigurationAPI = [workspace respondsToSelector:@selector(openApplicationWithBundleIdentifier:usingConfiguration:completionHandler:)];
    if (!configurationAPI && !usingConfigurationAPI) return NO;
    NSString *bundleID = NSUserDefaults.lcMainBundle.bundleIdentifier;
    // Relaunch sequence: the guest can only take over in a fresh process
    // (LCBootstrap runs before UIKit starts), so the system has to start
    // TVContainer again after this process dies. Device evidence, in
    // order: 1.0.16-1.0.18 chained the requests (second open fired inside
    // the first completion, then a synchronous kill) and landed on the
    // tvOS home screen -- the second request died with the process
    // before LaunchServices registered it. 1.0.20 fired three requests
    // up front like upstream LiveContainer on iOS but attached a
    // frontBoardOptions payload URL, and tvOS LaunchServices rejected
    // every request with OSStatus -50 (paramErr), so guests stopped
    // opening at all. 1.0.23 kept the up-front firing with upstream's
    // exact parameters (frontBoardOptions nil) and three requests, and
    // launching from Apps and returning from the guest dock both
    // flashed Home and entered the target. 1.0.24 trimmed that to two
    // requests to shorten the flash, matching upstream's iOS count --
    // and dock switching started landing on the tvOS home screen and
    // staying there until TVContainer was tapped again (the selection
    // persisted, so the tap entered the guest: the queue was fine, the
    // relaunch request was not). Two identical requests for an
    // already-running app are evidently both consumed/coalesced by
    // tvOS LaunchServices before this process dies, leaving nothing
    // pending to force a fresh launch; three left one pending. So the
    // request count is load-bearing on tvOS, not slack: fire five,
    // each with its own _LSOpenConfiguration so identical shared
    // configurations cannot be coalesced into one, and die inside the
    // first successful completion while the rest are still pending.
    // Extra pending requests that arrive after the new process is up
    // merely foreground the already-running app, as the third one did
    // in 1.0.23.
    //
    // Second, independent channel: two URL-delivery requests for our
    // own registered tvcontainer:// scheme (project.yml
    // CFBundleURLTypes), host "livecontainer-relaunch" -- the host
    // upstream's guest URL hooks explicitly swallow
    // (TweakLoader/UIKit+GuestHooks.m LCHandleControlAppURL), and the
    // launcher's onOpenURL ignores it too. A URL request is not a
    // foreground no-op the system can coalesce away: if it is still
    // undelivered when this process dies, LaunchServices must start a
    // fresh process to deliver it, and LCBootstrap then reads the
    // queued selection. Sent through LSApplicationWorkspace directly,
    // not UIApplication, so guest openURL hooks cannot rewrite it.
    // This is the payload-URL idea from 1.0.20 in the form tvOS
    // accepts: a plain URL open, not a frontBoardOptions dictionary.
    [NSUserDefaults.lcUserDefaults synchronize];
    const NSUInteger requestCount = 5;
    __block NSUInteger failures = 0;
    __block NSUInteger batches = 0;
    __block BOOL finished = NO;
    void (^fail)(NSError *) = ^(NSError *error) {
        if (finished) return;
        finished = YES;
        dispatch_async(dispatch_get_main_queue(), ^{
            // Never surface the raw OSStatus error; tell the user what to
            // do instead, keeping the code for diagnosis. The selection
            // is deliberately left queued: reopening TVContainer then
            // enters the chosen guest / library directly.
            NSString *message = error
                ? [NSString stringWithFormat:@"启动失败：tvOS 拒绝了重启请求（错误 %ld）。所选应用已保持排队，关闭并重新打开 TVContainer 即可进入。", (long)error.code]
                : @"启动失败：tvOS 没有响应重启请求。所选应用已保持排队，关闭并重新打开 TVContainer 即可进入。";
            completion([NSError errorWithDomain:@"TVContainer" code:1 userInfo:@{NSLocalizedDescriptionKey: message}]);
        });
    };
    __block void (^fireBatch)(void);
    fireBatch = ^{
        if (finished) return;
        batches++;
        failures = 0;
        if ([workspace respondsToSelector:@selector(openURL:)]) {
            NSURL *relaunchURL = [NSURL URLWithString:@"tvcontainer://livecontainer-relaunch"];
            [workspace openURL:relaunchURL];
            [workspace openURL:relaunchURL];
        }
        for (NSUInteger i = 0; i < requestCount; i++) {
            _LSOpenConfiguration *configuration = [NSClassFromString(@"_LSOpenConfiguration") new];
            void (^handler)(BOOL, NSError *) = ^(BOOL success, NSError *error) {
                if (finished) return;
                if (!success) {
                    // A whole batch rejected: re-fire a fresh batch
                    // (up to three) rather than failing the switch --
                    // landing on the home screen is the outcome to avoid.
                    if (++failures >= requestCount) {
                        if (batches < 3) fireBatch();
                        else fail(error);
                    }
                    return;
                }
                // First completed request: die now, while the other
                // requests fired up front are still pending with
                // LaunchServices, so a fresh process starts at once.
                finished = YES;
                kill(getpid(), SIGKILL);
            };
            if (configurationAPI) [workspace openApplicationWithBundleIdentifier:bundleID configuration:configuration completionHandler:handler];
            else [workspace openApplicationWithBundleIdentifier:bundleID usingConfiguration:configuration completionHandler:handler];
        }
    };
    fireBatch();
    // Diagnostic after the requests are already with LaunchServices;
    // the file write must not delay them.
    TVWriteRelaunchDiag([NSString stringWithFormat:@"%@ -> LaunchServices relaunch", execDiag]);
    // Watchdog re-fires: if LaunchServices consumed the batch without
    // answering (the 1.0.24 stay-on-home failure), renew the pending
    // requests while this process is still alive to send them.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!finished && batches < 3) fireBatch();
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!finished && batches < 3) fireBatch();
    });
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
