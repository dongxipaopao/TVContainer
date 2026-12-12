#import "TVInstaller.h"
#import "TVArchive.h"
#import "TVMachOSlice.h"
#import "TVExecutable.h"
#import "../Runtime/TVPlatform.h"
#import "../../LiveContainer/LCMachOUtils.h"
#import "../../LiveContainer/LCSharedUtils.h"
#import "../../ZSign/zsigner.h"
#import "../../LiveContainerSwiftUI/Utilities/unarchive.h"
#include <mach-o/loader.h>
#include <mach-o/fat.h>

static NSError *TVError(NSString *message) {
    return [NSError errorWithDomain:@"TVContainer" code:1 userInfo:@{NSLocalizedDescriptionKey: message}];
}

/// Single-use prepared extraction. Every install flow first calls
/// incomingAppInfo (to show the confirm prompt) and then installArchive;
/// extracting a multi-GB IPA twice doubles disk peak and wait time.
/// incomingAppInfo therefore keeps its extracted stage here, keyed by
/// archive path+size+mtime, and installArchive consumes it. A prepared
/// stage that is never installed (user cancelled) is discarded when the
/// next archive is prepared or after 30 minutes.
static NSDictionary *TVPreparedArchive = nil;

static NSString *TVArchiveKey(NSURL *archive) {
    NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:archive.path error:nil];
    return [NSString stringWithFormat:@"%@|%llu|%f", archive.path,
            attrs.fileSize, attrs.fileModificationDate.timeIntervalSince1970];
}

static void TVDiscardPreparedArchive(void) {
    NSDictionary *prepared = nil;
    @synchronized (TVInstaller.class) {
        prepared = TVPreparedArchive;
        TVPreparedArchive = nil;
    }
    if (prepared) [NSFileManager.defaultManager removeItemAtURL:prepared[@"stage"] error:nil];
}

/// Returns and clears the prepared entry iff it matches this archive and
/// the extracted app is still on disk.
static NSDictionary *TVConsumePreparedArchive(NSURL *archive) {
    NSDictionary *prepared = nil;
    @synchronized (TVInstaller.class) {
        if ([TVPreparedArchive[@"key"] isEqualToString:TVArchiveKey(archive)] &&
            [NSFileManager.defaultManager fileExistsAtPath:((NSURL *)TVPreparedArchive[@"app"]).path]) {
            prepared = TVPreparedArchive;
            TVPreparedArchive = nil;
        }
    }
    return prepared;
}


/// Installed guests whose original bundle identifier matches, oldest first.
/// Each entry is @{@"folder": folder name, @"metadata": LCAppInfo.plist}.
/// The signed guest's own Info.plist carries the host bundle identifier, so
/// LCOrignalBundleIdentifier in LCAppInfo.plist is the reliable key.
static NSArray<NSDictionary *> *TVExistingGuests(NSURL *applicationsURL, NSString *identifier) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSDictionary *> *matches = [NSMutableArray array];
    NSArray<NSURL *> *installed = [fm contentsOfDirectoryAtURL:applicationsURL
        includingPropertiesForKeys:@[NSURLContentModificationDateKey] options:0 error:nil] ?: @[];
    for (NSURL *app in installed) {
        if (![app.pathExtension isEqualToString:@"app"]) continue;
        NSDictionary *metadata = [NSDictionary dictionaryWithContentsOfURL:[app URLByAppendingPathComponent:@"LCAppInfo.plist"]];
        NSString *guestID = metadata[@"LCOrignalBundleIdentifier"];
        if (![guestID isKindOfClass:NSString.class] || !guestID.length) {
            NSDictionary *info = [NSDictionary dictionaryWithContentsOfURL:[app URLByAppendingPathComponent:@"Info.plist"]];
            guestID = info[@"CFBundleIdentifier"];
        }
        if (![guestID isEqualToString:identifier]) continue;
        NSDate *modified = nil;
        [app getResourceValue:&modified forKey:NSURLContentModificationDateKey error:nil];
        [matches addObject:@{@"folder": app.lastPathComponent, @"metadata": metadata ?: @{},
                             @"modified": modified ?: NSDate.distantPast}];
    }
    [matches sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"modified"] compare:b[@"modified"]];
    }];
    return matches;
}

@implementation TVInstaller
+ (NSURL *)applicationsURL {
    return [TVStorageRoot() URLByAppendingPathComponent:@"Documents/Applications" isDirectory:YES];
}
+ (BOOL)hasCertificate { return TVReadSigningIdentity()[@"certificate"] != nil; }
+ (BOOL)importCertificate:(NSData *)data password:(NSString *)password error:(NSError **)error {
    if (!data.length || data.length > 4 * 1024 * 1024 || ![ZSigner getTeamIdWithCert:data pass:password].length) {
        if (error) *error = TVError(@"Unable to read this signing identity. Check the P12 certificate and password.");
        return NO;
    }
    NSString *hostTeam = LCSharedUtils.teamIdentifier;
    NSString *certTeam = [ZSigner getTeamIdWithCert:data pass:password];
    if (hostTeam.length && ![hostTeam isEqualToString:certTeam]) {
        if (error) *error = TVError(@"The certificate must belong to the same Apple Developer team that signed TVContainer.");
        return NO;
    }
    return TVSaveSigningIdentity(data, password, error);
}
+ (BOOL)removeCertificateWithError:(NSError **)error { return TVRemoveSigningIdentity(error); }

+ (BOOL)importCertificateIfAbsent:(NSData *)data password:(NSString *)password error:(NSError **)error {
    if (self.hasCertificate) {
        if (error) *error = TVError(@"A signing certificate is already installed. It was not replaced.");
        return NO;
    }
    if (!data.length || data.length > 4 * 1024 * 1024) {
        if (error) *error = TVError(@"Invalid P12 signing identity.");
        return NO;
    }
    NSString *team = [ZSigner getTeamIdWithCert:data pass:password quiet:YES];
    if (!team.length) {
        if (error) *error = TVError(@"Unable to read this signing identity. Check the P12 file and password.");
        return NO;
    }
    if (LCSharedUtils.teamIdentifier.length && ![team isEqualToString:LCSharedUtils.teamIdentifier]) {
        if (error) *error = TVError(@"The certificate must belong to the Apple Developer team that signed TVContainer.");
        return NO;
    }
    return TVSaveSigningIdentityIfAbsent(data, password, error);
}

+ (void)incomingAppName:(NSURL *)archive completion:(void (^)(NSString *, NSError *))completion {
    [self incomingAppInfo:archive completion:^(NSString *name, BOOL isUpdate, NSError *error) {
        completion(name, error);
    }];
}

+ (void)incomingAppInfo:(NSURL *)archive completion:(void (^)(NSString *, BOOL, NSError *))completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSFileManager *fm = NSFileManager.defaultManager;
        // Already extracted for this exact archive: answer from the cache
        // and keep the stage for installArchive to consume.
        NSDictionary *cached = nil;
        @synchronized (TVInstaller.class) {
            if ([TVPreparedArchive[@"key"] isEqualToString:TVArchiveKey(archive)] &&
                [fm fileExistsAtPath:((NSURL *)TVPreparedArchive[@"app"]).path])
                cached = TVPreparedArchive;
        }
        if (cached) {
            NSString *identifier = cached[@"identifier"];
            BOOL isUpdate = [identifier isKindOfClass:NSString.class] && identifier.length &&
                TVExistingGuests(self.applicationsURL, identifier).count > 0;
            completion(cached[@"name"], isUpdate, nil);
            return;
        }
        TVDiscardPreparedArchive();
        NSURL *stage = [fm.temporaryDirectory URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
        NSError *error = nil;
        [fm createDirectoryAtURL:stage withIntermediateDirectories:YES attributes:nil error:&error];
        NSURL *app = error ? nil : TVExtractAppArchive(archive, stage, &error);
        NSDictionary *info = app ? [NSDictionary dictionaryWithContentsOfURL:[app URLByAppendingPathComponent:@"Info.plist"]] : nil;
        NSString *name = info[@"CFBundleDisplayName"] ?: info[@"CFBundleName"];
        if (![name isKindOfClass:NSString.class] || !name.length) name = app.lastPathComponent.stringByDeletingPathExtension;
        if (!error && !info) error = TVError(@"The IPA has no valid app Info.plist.");
        NSString *identifier = info[@"CFBundleIdentifier"];
        BOOL isUpdate = !error && [identifier isKindOfClass:NSString.class] && identifier.length &&
            TVExistingGuests(self.applicationsURL, identifier).count > 0;
        if (error || !app) {
            [fm removeItemAtURL:stage error:nil];
        } else {
            // Keep the extraction for installArchive (single-use); expire
            // it if the user never confirms.
            NSDictionary *prepared = @{@"key": TVArchiveKey(archive), @"stage": stage,
                                       @"app": app, @"name": name ?: @"",
                                       @"identifier": identifier ?: @""};
            @synchronized (TVInstaller.class) { TVPreparedArchive = prepared; }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(30 * 60 * NSEC_PER_SEC)),
                           dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                @synchronized (TVInstaller.class) {
                    if (TVPreparedArchive != prepared) return;
                    TVPreparedArchive = nil;
                }
                [fm removeItemAtURL:stage error:nil];
            });
        }
        completion(error ? nil : name, isUpdate, error);
    });
}

+ (void)installArchive:(NSURL *)archive completion:(void (^)(NSError *))completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSFileManager *fm = NSFileManager.defaultManager;
        // Reuse the extraction incomingAppInfo already did for the confirm
        // prompt; only extract here when there is no matching prepared stage.
        NSDictionary *prepared = TVConsumePreparedArchive(archive);
        if (!prepared) TVDiscardPreparedArchive();
        NSURL *stage = prepared[@"stage"] ?:
            [fm.temporaryDirectory URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
        NSError *error = nil;
        NSURL *app = prepared[@"app"];
        if (!app) {
            [fm createDirectoryAtURL:stage withIntermediateDirectories:YES attributes:nil error:&error];
            app = error ? nil : TVExtractAppArchive(archive, stage, &error);
        }
        if (!app) {
            [fm removeItemAtURL:stage error:nil];
            completion(error ?: TVError(@"Unable to find an app in the download."));
            return;
        }
        NSMutableDictionary *info = [NSMutableDictionary dictionaryWithContentsOfURL:[app URLByAppendingPathComponent:@"Info.plist"]];
        NSString *executable = info[@"CFBundleExecutable"], *identifier = info[@"CFBundleIdentifier"];
        if (![executable isKindOfClass:NSString.class]) executable = nil;
        if (![identifier isKindOfClass:NSString.class]) identifier = nil;
        if (!error && (!executable.length || !identifier.length || ![executable.lastPathComponent isEqualToString:executable])) error = TVError(@"The IPA has an invalid Info.plist.");
        NSURL *binary = [app URLByAppendingPathComponent:executable ?: @""];
        NSOperatingSystemVersion os = NSProcessInfo.processInfo.operatingSystemVersion;
        uint32_t version = (uint32_t)(os.majorVersion * 0x10000 + os.minorVersion * 0x100 + os.patchVersion);
        if (!error) error = TVPrepareExecutable(binary, YES, version);
        // Reject incompatible embedded libraries before changing or signing anything.
        for (NSURL *file in error ? @[] : [fm enumeratorAtURL:app includingPropertiesForKeys:@[NSURLIsRegularFileKey] options:0 errorHandler:nil]) {
            if (error) break;
            NSNumber *regular = nil;
            [file getResourceValue:&regular forKey:NSURLIsRegularFileKey error:nil];
            if (!regular.boolValue) continue;
            // Read only the 4-byte magic. Mapping every file whole would
            // map multi-GB resources (RomFS.img) just to sniff them.
            NSFileHandle *handle = [NSFileHandle fileHandleForReadingFromURL:file error:nil];
            NSData *prefix = [handle readDataOfLength:4];
            [handle closeFile];
            if (prefix.length < 4) continue;
            if (TVIsMachO(prefix)) error = TVPrepareExecutable(file, [file isEqual:binary], version);
        }
        NSDictionary *identity = TVReadSigningIdentity();
        if (!error && !identity) error = TVError(@"Import your signing certificate from a URL in Settings first.");
        __block int patchResult = 0;
        if (!error) {
            NSString *message = LCParseMachO(binary.fileSystemRepresentation, false, ^(const char *path, struct mach_header_64 *header, int fd, void *map) {
                patchResult = LCPatchExecSlice(path, header, false);
                LCChangeMachOUUID(header);
            });
            if (message) error = TVError(message);
            if (!error && (patchResult & PATCH_EXEC_RESULT_SEG_COUNT_MISMATCH))
                error = TVError(@"This executable has an incompatible chained-fixup layout. tvOS does not support the Mach exception workaround required to host it.");
        }
        // Same bundle identifier already installed: update that guest in
        // place, keeping its folder, data container, and saved settings.
        NSArray<NSDictionary *> *existing = (!error && identifier.length)
            ? TVExistingGuests(self.applicationsURL, identifier) : @[];
        NSDictionary *updateTarget = existing.firstObject;
        NSString *folder, *container;
        NSMutableDictionary *metadata;
        if (updateTarget) {
            folder = updateTarget[@"folder"];
            container = updateTarget[@"metadata"][@"LCDataUUID"];
            if (![container isKindOfClass:NSString.class] || !container.length ||
                ![container.lastPathComponent isEqualToString:container])
                container = NSUUID.UUID.UUIDString;
            metadata = [updateTarget[@"metadata"] mutableCopy];
        } else {
            folder = [NSUUID.UUID.UUIDString stringByAppendingPathExtension:@"app"];
            container = NSUUID.UUID.UUIDString;
            metadata = [NSMutableDictionary dictionary];
        }
        // Native tvOS apps need neither the iPhone file picker shim nor rotation hooks.
        metadata[@"LCDataUUID"] = container;
        metadata[@"LCOrignalBundleIdentifier"] = identifier ?: @"";
        if (![metadata[@"LCContainers"] isKindOfClass:NSArray.class] || ![metadata[@"LCContainers"] count])
            metadata[@"LCContainers"] = @[@{@"folderName": container, @"name": @"Default"}];
        metadata[@"dontInjectTweakLoader"] = @YES;
        metadata[@"dontLoadTweakLoader"] = @NO;
        metadata[@"helperProcessesSupport"] = @NO;
        metadata[@"classicMode"] = @NO;
        metadata[@"segCountMismatch"] = @((patchResult & PATCH_EXEC_RESULT_SEG_COUNT_MISMATCH) != 0);
        if (!error && ![metadata writeToURL:[app URLByAppendingPathComponent:@"LCAppInfo.plist"] error:&error]) {}
        if (error) {
            [fm removeItemAtURL:stage error:nil];
            completion(error);
            return;
        }
        [ZSigner signWithAppPath:app.path bundleId:NSBundle.mainBundle.bundleIdentifier cert:identity[@"certificate"] pass:identity[@"password"] completionHandler:^(BOOL success, NSError *signError) {
            NSError *result = signError;
            if (!success && !result) result = TVError(@"Signing failed.");
            if (!result)
                [fm createDirectoryAtURL:self.applicationsURL withIntermediateDirectories:YES attributes:nil error:&result];
            if (!result && updateTarget) {
                // Swap only after signing succeeded: park the old bundle,
                // move the new one in, and put the old one back on failure
                // so a failed update never destroys the installed guest.
                NSURL *destination = [self.applicationsURL URLByAppendingPathComponent:folder];
                NSURL *backup = [self.applicationsURL URLByAppendingPathComponent:
                    [@"." stringByAppendingString:[folder stringByAppendingString:@".backup"]]];
                [fm removeItemAtURL:backup error:nil];
                if ([fm moveItemAtURL:destination toURL:backup error:&result]) {
                    if ([fm moveItemAtURL:app toURL:destination error:&result]) {
                        [fm removeItemAtURL:backup error:nil];
                        // Older installs could leave duplicates of the same
                        // app; an update collapses them into the one guest.
                        for (NSDictionary *duplicate in [existing subarrayWithRange:NSMakeRange(1, existing.count - 1)])
                            [self removeApp:duplicate[@"folder"] error:nil];
                    } else {
                        [fm removeItemAtURL:destination error:nil];
                        [fm moveItemAtURL:backup toURL:destination error:nil];
                    }
                }
            } else if (!result) {
                [fm moveItemAtURL:app toURL:[self.applicationsURL URLByAppendingPathComponent:folder] error:&result];
            }
            [fm removeItemAtURL:stage error:nil];
            completion(result);
        }];
    });
}

+ (void)launchApp:(NSString *)folder completion:(void (^)(NSError *))completion {
    TVLaunchGuestFolder(folder, completion);
}
+ (BOOL)removeApp:(NSString *)folder error:(NSError **)error {
    if (![folder.lastPathComponent isEqualToString:folder]) return NO;
    NSURL *app = [self.applicationsURL URLByAppendingPathComponent:folder];
    NSDictionary *metadata = [NSDictionary dictionaryWithContentsOfURL:[app URLByAppendingPathComponent:@"LCAppInfo.plist"]];
    NSString *container = metadata[@"LCDataUUID"];
    if (![NSFileManager.defaultManager removeItemAtURL:app error:error]) return NO;
    if (container.length && [container.lastPathComponent isEqualToString:container]) {
        NSURL *data = [TVStorageRoot() URLByAppendingPathComponent:[@"Documents/Data/Application" stringByAppendingPathComponent:container]];
        if ([NSFileManager.defaultManager fileExistsAtPath:data.path]) return [NSFileManager.defaultManager removeItemAtURL:data error:error];
    }
    return YES;
}
@end
