#import <Foundation/Foundation.h>

// The same cache root is used by the installer and the pre-UIKit bootstrap.
NSURL *TVStorageRoot(void);
NSDictionary *TVReadSigningIdentity(void);
BOOL TVSaveSigningIdentity(NSData *certificate, NSString *password, NSError **error);
BOOL TVSaveSigningIdentityIfAbsent(NSData *certificate, NSString *password, NSError **error);
BOOL TVRemoveSigningIdentity(NSError **error);
BOOL TVRelaunch(void (^completion)(NSError *error));
// One-line summary of the last relaunch attempt (exec/spawn errno etc.),
// shown in Settings so a screenshot identifies why the no-flash path
// did or did not run. Empty when no relaunch has been recorded yet.
NSString *TVRelaunchDiagnostic(void);
NSString * _Nullable TVTopShelfLaunchFolder(NSURL *url);
void TVLaunchGuestFolder(NSString *folder, void (^completion)(NSError *error));
