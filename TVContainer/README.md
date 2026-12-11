# TVContainer

Standalone LiveContainer port for Apple TV (tvOS 17 or later, arm64).

The tvOS build uses a separate SwiftUI interface and the upstream in-process
hosting runtime. It does not build or package SideStore, the iPhone interface,
ShareExtension, LaunchAppExtension, or LiveProcess. The original iOS project is
retained as upstream source; build the **TVContainer** scheme in the generated
**TVContainer.xcodeproj**.

## Build

On a Mac with Xcode and XcodeGen:

```sh
brew install xcodegen
git submodule update --init --recursive
bash scripts/generate_project.sh
xcodebuild archive -project TVContainer.xcodeproj -scheme TVContainer \
  -sdk appletvos -destination 'generic/platform=tvOS' \
  -configuration Release -archivePath build/TVContainer.xcarchive \
  CODE_SIGNING_ALLOWED=NO
bash .github/build_github.sh
```

GitHub Actions runs archive extraction tests and builds only the standalone
`TVContainer.ipa`. The artifact is unsigned. Sign it with an Apple TV development
provisioning profile for your device, preserving `get-task-allow` and the supplied
keychain groups. The host and imported P12 signing identity must use the same
developer team. A successful build does not establish device compatibility of
private dyld hooks or the system relaunch API; test on a provisioned Apple TV.

The supplied TVContainer artwork is kept in `TVContainer/Artwork/TVContainerIcon.jpg`.
The project generator exports its layered Apple TV icon and Top Shelf renditions.
App and certificate downloads display progress in B, KB, MB, GB, or larger units
with fixed-width tabular counters. Known-length downloads keep the unit selected
from the total size; servers without a content length show an indeterminate bar.
The Apps page replicates the tvOS Home Screen: 400×240 tiles in a
four-column grid, the app name shown only on the focused tile, and selecting
a tile launching it directly. Long-press offers Edit Home Screen first —
tiles jiggle, a selected tile can be carried with the remote to reorder
(press a direction twice to swap) or stacked onto another app to create a
folder — and the app info item (exclamation-mark-in-circle) last. Ordering
and folders persist in UserDefaults; folders can be renamed, opened,
dissolved, and apps moved back out of them. Tiles are built eagerly in
rows (not a lazy grid) so the focus engine can always move down and scroll
the page, and the first row sits clear of the floating tab bar.

## Use

Settings also offers an optional **SideTVStore TCP Server** with a persisted
toggle, live listener and authenticated connection status, device name, bound port,
and TLS fingerprint. In SideTVStore, select a saved TV through Settings → TVContainer
and enter this port. Connections use the paired TV's address directly without
custom Bonjour publication. The receiver reuses its last successfully bound port;
Settings offers a different port or explicit automatic selection if it is busy.
Pairing uses mutual TLS with iPhone approval first, then Apple TV approval and
certificate fingerprints, followed by separate confirmation
for each incoming IPA or P12. Existing signing certificates cannot be replaced
through TCP. See [the shared sender/receiver contract](../docs/SIDETVSTORE-RECEIVER.md)
for the SideTVStore handshake and exact wire framing.

1. Open Settings and enter a direct P12 certificate download URL and its password.
   The identity is validated and saved in the device Keychain.
2. Open the Install tab (安装) and enter and enter a direct download link to a decrypted tvOS IPA.
   ZIP downloads containing one IPA are also supported, including `.ipa.zip`.
3. Select an app tile to launch it directly (long-press for Edit Home Screen, Delete, and App Info).
4. Inside a guest, hold Play/Pause for two seconds to request a return to the library.

Normal Back and Select presses stay with the guest's native tvOS focus engine.
The launcher provides explicit focusable controls for every action, including
app deletion, download cancellation, and certificate removal. Deep links of the
form `tvcontainer://install?url=<percent-encoded-download-url>` prefill the URL
form without installing automatically.

### Top Shelf signing

The standalone IPA includes `PlugIns/TVContainerTopShelf.appex`. Sign the app
and extension with tvOS profiles from the same developer team. The app ID is
`com.hubzzzgr.tvcontainer` and the extension ID is
`com.hubzzzgr.tvcontainer.topshelf`. Enable the same registered App Group on
both IDs and preserve that entitlement on both signatures. The default is
`group.com.hubzzzgr.tvcontainer.topshelf`. To use a group registered to your own
team, set `TV_TOP_SHELF_APP_GROUP` at build time or update
`TVTopShelfAppGroup` in both Info.plists before signing them with that group.

Open the launcher once to publish existing apps. Then place TVContainer in the
top row and focus it to see installed apps. TVContainer updates the shelf after
app installs and deletions. The shared group holds only the shelf’s names,
launch identifiers, and artwork.

## Hosting and limitations

The installer verifies arm64 tvOS platform commands and rejects encrypted,
simulator and iOS binaries. Universal device executables and embedded libraries are thinned to their arm64 slice before patching and signing. It patches the executable to a dylib with
`LCPatchExecSlice`, signs the staged app with ZSign, and publishes it only after
signing succeeds. On relaunch, `LCBootstrap` redirects the main bundle, executable
path, preferences, home directory, app groups, and keychain access before entering
the guest's `LC_MAIN` entry point. No iPhone rotation, file picker, multitasking,
or WebKit cookie workaround is injected into tvOS guests.

On tvOS, main-bundle access uses an Objective-C method hook and CoreFoundation
import rebinding for existing and newly loaded libraries. The private CF cache
is updated only when its symbol resolves to the original bundle. This avoids
depending on the iOS TBZ/TBNZ instruction patterns, which differ on tvOS 27.2.
Guest artwork is read from its own bundle, including layered assets and catalogs.

This does **not** emulate iOS frameworks. An iPhone IPA must be rebuilt or ported
for tvOS by its author. Bundled dylibs in Tweaks or Dylibs and filtered dylibs in Frameworks are loaded before the guest entry point; failures report the library name and loader error. Existing injected load commands are retained. Guest extensions and arbitrary external tweaks are not
supported in the initial standalone tvOS target.

The iOS LiveProcess mmap workaround and chained-fixup exception workaround use
Mach APIs unavailable on tvOS and are excluded. Apps needing that chained-fixup
workaround are rejected with an explanation. The launcher checks both known
system relaunch selectors and leaves the selected guest queued for a manual
close/reopen if the system does not permit automatic relaunch. Since 1.0.20
the relaunch mirrors upstream LiveContainer: several open requests (each
carrying a `tvcontainer://relaunch` payload URL) are fired up front and the
process terminates inside the first completion, so requests still pending
with LaunchServices start a fresh process straight into the selected guest
instead of dropping to the tvOS home screen.

tvOS permits purgeable local cache storage. Apps and containers live under
`Library/Caches/TVContainer/Documents`; they can be removed by tvOS when storage
is low. The signing identity remains in Keychain. Keep original IPAs and external
backups of important guest data.

Device validation checklist: import a valid/wrong-password P12, install a small
decrypted tvOS test app, navigate every control with the remote, launch the guest,
write and reload guest preferences, return with long Play/Pause, reject an iOS
IPA, cancel a download, and remove a guest and its data.

Since 1.0.21 the popup dock items handle the Select press themselves (a
custom UIControl on tvOS does not turn Select into a primary action on its
own, so the dock previously took focus but its buttons did nothing), and
the Play/Pause hold that opens the dock fires at exactly 2.0 seconds from
press-down via a dedicated timer instead of UILongPressGestureRecognizer's
later recognition, with instant presentation and asynchronous guest-icon
loading so the dock is on screen when the hold fires.

Since 1.0.22 the popup dock sizes itself like the iOS Dock: the bar hugs
exactly the smaller of the visible-count setting and the actual item
count on whichever edge it sits, so the shown items always fit whole
(previously a horizontal bar measured its length with the tile height and
cropped the last item in icon-only mode or with small icons), and only
items beyond the setting scroll in with focus. Guest artwork now fills
the whole dock tile like a tvOS home icon, with a focus border and
shadow; the return/cancel symbol tiles stay centered glyphs.

Since 1.0.23 Apps tiles focus like the tvOS Home Screen with no system
focus frame: the artwork scales up and the name appears underneath as
bare text (the pale frame the system focus effect drew around artwork
plus name is disabled, in the grid and in folder overlays; the edit-mode
stack target is a blue outline instead of white). Relaunch also drops
the frontBoardOptions payload URL added in 1.0.20, which tvOS
LaunchServices rejected with OSStatus -50 so guests stopped opening;
the up-front open requests now use upstream LiveContainer's exact
parameters (one shared configuration, frontBoardOptions nil), and
launch failures report a Chinese, actionable message instead of the raw
OSStatus error.

Since 1.0.24 a leftover guest selection whose bundle or LCAppInfo.plist
is gone (partial install, storage purge, an earlier failed launch) no
longer traps every start in an English "App bundle not found" dialog:
bootstrap clears the stale selection and opens the Apps list with a
light Chinese notice. Guests with a damaged Info.plist/LCAppInfo.plist
stay listed, marked 已损坏， so they can be long-press uninstalled
instead of being filtered out invisibly, and launch errors are Chinese.
Relaunch fires two open requests like upstream (was three) and skips
iOS-only legacy housekeeping on tvOS, trimming the tvOS home-screen
flash between process death and the new scene; that flash has an
inherent floor while guests take over by process restart, since
FrontBoard shows Home until the fresh process presents its first frame.

Since 1.0.25 relaunch fires five up-front open requests (each with its
own configuration, frontBoardOptions nil) plus two
`tvcontainer://livecontainer-relaunch` URL-delivery requests, and dies
inside the first successful completion. 1.0.24's trim to two requests
(the upstream iOS count) made dock switching land on the tvOS home
screen and stay there: both identical requests for the already-running
app were consumed/coalesced before the process died, leaving nothing
pending to force a fresh launch, while 1.0.23's three requests left one
pending and entered the target after the Home flash. The URL requests
are a second channel LaunchServices cannot coalesce into a foreground
no-op -- an undelivered URL must be handed to a fresh process, which
then reads the queued selection; the `livecontainer-relaunch` host is
swallowed by the guest URL hooks and ignored by the launcher.

Since 1.0.26 home tiles (Apps grid and folder overlay) use a custom
`TVTileButtonStyle` that renders the label verbatim. The pale rounded
frame around the focused tile in 1.0.23–1.0.25 was tvOS
PlainButtonStyle's own focused-state highlight plate behind the whole
label (artwork + name); `focusEffectDisabled` only disables the system
focus effect (scale/shadow/halo), not a button style's focused
background, so it never removed the plate. With no style decoration
left, focus is only the artwork scaling up with the bare name text
underneath, like the tvOS Home Screen. Edit-mode lift (scale + shadow)
and the blue stack-target outline are unchanged.
