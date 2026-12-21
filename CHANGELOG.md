# Changelog

## v0.8.6-rootful (branch `ios10-13`, iOS 11 to 13)

Includes everything in **v0.8.6** below. The default anisette server is now
StikStore (`ani3.stikstore.app`) instead of Jkcoxson. Build the package with
`Scripts/build-rootful.sh`.

**Not tested on an iOS 11 to 13 device yet.**

## v0.8.6

### Anisette servers

- **The status dots now mean the server can sign you in.** Before, a server was
  green as long as it answered, even when Apple rejected the identity it serves,
  so sign-in failed on a "working" server. ReProvision now asks Apple about each
  server's identity and shows blocked ones in red. The check sends a made-up
  account, never your Apple ID.
- **The first working server is picked for you.** On the sign-in screen, while no
  server has been chosen yet, ReProvision takes the first one in the list that
  passes and warns you if none does. Signing out clears the choice, so the next
  sign-in checks again.
- **New default.** `ani3.stikstore.app` replaces `mac-ani.jkcoxson.com`, which
  Apple currently rejects. If you already picked a server, it is kept.
- Added four SideStore servers (`.io`, `.app`, `.zip`, `.xyz`).
- The server list has a short note on what the colours mean. The check can be
  wrong, so you can still pick a red server.
- **Custom** is now an entry in the server list, instead of a separate field in
  **Settings → Advanced**.

### Fixes

- Errors from Apple's developer services now show the failed request, Apple's
  code and Apple's message, instead of being swallowed or reworded. An account
  with no developer team now says so.
- An error from Apple whose number matched one of ReProvision's own codes is no
  longer mistaken for "already signing" or "no signing required".

### Other changes

- On the sign-in screen, **Clear log** sits under **Share log**. In
  **Settings → Advanced**, both only show while **Debug Log** is on.
- The server list can be pulled down to check the servers again.
- **Sign Out** asks for confirmation.
- The debug log records which anisette server was used.

## v0.8.5-rootful (branch `ios10-13`, iOS 11 to 13)

Rootful package for **iOS 11 to 13**. Build it with `Scripts/build-rootful.sh`.

It also includes everything in **v0.8.5** below (battery life, fixes). The one
difference: waiting for the network before signing needs iOS 12 or newer. On
iOS 11 ReProvision assumes the network is up, so a check that is due while
offline simply fails and is retried after 5, 15, 30 and then 60 minutes.

### Changes

- Sign-in always uses an anisette server (Jkcoxson by default). **Device
  (AuthKit)** is removed: Apple no longer accepts it. An old saved Device
  (AuthKit) choice falls back to the default server.
- The anisette server choice is available on every supported iOS version.
- Added a WebSocket client for iOS 11 and 12, which have no system WebSocket
  API. It is needed once per server to provision the anisette identity. iOS 13
  keeps using the system API.
- Added light-mode fallbacks for the system colors, navigation bar and tab bar
  appearance, and blur style the UI uses, so the app starts on iOS 11 and 12.
- The package requires iOS 11 or newer instead of iOS 15 and is not restricted to rootless.

### Note

**Not tested on a device yet.** Please report the iOS version, the jailbreak,
and the debug log (Settings → Advanced → Debug Log) for any sign-in error.
Servers whose certificate chain is newer than the device's trust store can fail
on iOS 11; pick another server or a custom one in that case.

## v0.8.5

### Battery life

Automatic re-signing now does far less work while nothing needs signing.

- **Sleeps until the first check is actually needed.** Before, the background
  daemon woke the device every heartbeat (every 2 hours by default) to look for
  expiring apps, even when none were close. With a 7-day certificate and the
  default 2-day threshold, that is about 60 wake-ups per cycle that could never
  find anything to do. ReProvision now remembers when your soonest app
  expires and sleeps until **expiry − threshold − 12 hours**. From that point
  it checks at your chosen interval until the app has been renewed, so the
  renewal itself is not delayed. The 12-hour margin leaves room to retry if the
  device is off or offline at that moment.
- **No more wake-ups while nothing is due.** To run while the screen is off,
  ReProvision asks the system to wake the device at the next check. That alarm
  used to be set again for every interval, so the device was woken every few
  hours just to find nothing to do. It is now set once for the first check of
  the cycle and not again until then.
- **Quieter wake alarm.** The wake request is no longer marked as user-visible
  (like a clock alarm).
- **Nothing is skipped by mistake.** The soonest expiry is read from each app's
  own provisioning profile and refreshed whenever you open ReProvision and
  after every signing run. Changing the *Re-sign Applications When* threshold
  re-plans the schedule immediately. The daemon never sleeps longer than 48
  hours, and falls back to the normal interval if it has no expiry date yet, so
  a stale or missing value costs at most a little battery, never a missed
  renewal.
- **No wasted runs without a network.** If a check is due while the device is
  offline, ReProvision no longer launches itself just to fail and wait for the
  next interval. It waits for the network to come back, lets the connection
  settle for 10 seconds, then signs. If the network looks fine but Apple cannot
  be reached (captive Wi-Fi, outage), it retries after 5, 15, 30 and then 60
  minutes, never longer than your interval.

### Fixes

- **Checks now run on time while the device sleeps.** The daemon's timer did not
  count the time the device spent asleep, so a check could slip by however long
  the device had slept, until you next turned the screen on. The timer now
  follows the wall clock, and the wake alarm is set one second *after* the
  check is due, so the check runs as soon as the device wakes instead of the
  device going back to sleep first. On an iPhone 15 Pro (roothide, iOS 17.1.1)
  overnight checks with the screen off ran within 1 second of their time.
- Fixed the **Force Re-sign** switch in **Settings → Advanced** doing nothing.
  The switch and the signing code used different setting names, so the code
  always behaved as if it were on. If you had turned it off, ReProvision will
  now leave your AltStore certificate alone, as intended.

### Other changes

- Background re-signing that fails only because of the network no longer shows
  an **Error** notification. After three failures in a row you get a single
  **No Network** notification. Manual re-signing still shows errors as before.
- Re-signing now waits up to 20 seconds for the network before giving up, which
  helps right after the device wakes and Wi-Fi is still reconnecting.
- **Debug Log:** the background daemon now records its scheduling decisions
  (when the next check is planned, whether the wake alarm was set, when a check
  ran and how late, network changes) in the same log, only while the Debug Log
  switch is on. When the log reaches 512 KB it is rolled over to
  `ReProvision-2FA-Debug.log.old`, so the previous 512 KB are kept. Uninstalling
  the package removes both files.

### Note

Open ReProvision once after updating so it can tell the daemon when your apps
expire; until then the daemon keeps using the regular interval. The battery gain
has not been measured: it depends on how many apps you sign and how often you
check. The new schedule was tested on an iPhone 15 Pro (roothide, iOS 17.1.1);
the case where a check is due while the device has no network has not been
observed yet. Please report if the device does not wake on time with the
screen off, and attach the debug log.

## v0.8.4-rootless.31 / v0.8.4-roothide.6

### Changes

- Added a **roothide** package (`iphoneos-arm64e`) alongside the rootless
  package. Build it with `Scripts/build-roothide.sh`.
- Fixed Apple ID sign-in failing with **-80045** on iOS 17. ReProvision now
  sends the anisette server's own client info and User-Agent, matching the
  fix in iloader 2.3.7.
- Added anisette resync: when Apple asks for fresh anisette data during
  sign-in, ReProvision resyncs with the server and retries once.
- Added an **Anisette Server** choice in **Settings → Advanced** and on the
  sign-in screen (iOS 15+): Jkcoxson (Mac, default), SideStore (Mac),
  StikStore (Mac), iloader or a custom server. Settings
  also has a **Reset Anisette** button.
- **Device (AuthKit)** is no longer offered: a new sign-in with it fails with
  error **22410** (confirmed on iOS 16). If you already use it, it stays in the
  list so you can switch to a server, and your current session keeps working.
- iOS 15 and 16 can now pick an anisette server too, and use Jkcoxson by
  default. If you were signed in with Device (AuthKit) on iOS 16, **sign out
  and sign in again**.
- Added a **Debug log** switch with **Share log** and **Clear** buttons on the
  sign-in screen and in **Settings → Advanced → Debug Log**. The log records
  sign-in and re-sign steps (with the bundle IDs of the apps you sign) and the
  structure of Apple's responses, never passwords or tokens, to help find
  errors. Turning the switch off, or uninstalling ReProvision, deletes the log.
- Fixed re-signing failing with **The anisette provider returned incomplete
  headers** after the anisette server changed the device it emulates.
  ReProvision now discards the rejected identity and asks you to sign in
  again.
- Anisette server errors now show the server's own message instead of a
  generic error.
- Fixed the sign-in screen hanging after removing a certificate when the
  account already had two, and show an error instead of a spinner that never
  ends when checking teams or certificates fails.

### Note

After updating, or after changing the anisette server, **sign out and sign in
again**: the login is tied to the anisette identity it was created with.

Tested on an iPhone 15 Pro (iOS 17.1.1, roothide): sign-in and signing with an
anisette server (the -80045 fix) and with Device (AuthKit). The certificate
removal fix and the sign-in-screen server button have not been tested on a
device yet. Device (AuthKit) has not been tested on other iOS versions. On an
iPhone 12 (iOS 16.3.1, rootless), sign-in with Device (AuthKit) failed with
-22410, and sign-in with the default server (Jkcoxson) works. iOS 15 has not
been tested.

## v0.8.4-rootless.28

### Changes

- Fixed a cause of **HTTP 503** errors at the start of Apple ID sign-in.
- Updated authentication compatibility while preserving existing account and certificate data.
- Disabled test diagnostic logging in the regular release.

### Note

Regression tests pass; full login on the affected reporter's device still needs confirmation.

## v0.8.4-rootless.27

### Changes

- Fixed Apple ID login failing with **HTTP 503** after authentication.
- Improved recovery from temporary Apple authentication service errors.
- Fixed a bug that could interrupt signing when the device was locked.
- Improved background signing reliability when ReProvision reconnects to its daemon.

### Note

The login fix has been confirmed by a tester. Locked-device background signing
passed local regression tests but still needs physical-device confirmation.
For scheduled signing, enable **Automatically Re-sign** and **True Background Signing**.

## v0.8.4-rootless.26 - 2026-09-05

### Changes

- Fixed a race that could replace a new login's credentials with an older
  session while contacting Apple, including during retries.
- Improved handling of failed or unreadable Apple verification responses.
- Clarified when sign-in succeeds but Developer account setup fails, instead
  of implying that the verification code was wrong.
- Clear the previous verification code when requesting a new one.

### Testing note

Authentication regression tests pass, but the affected reporter's account and
iPad have not been tested. This is a candidate fix, not confirmation that every
**Session expired** or **Incorrect 2FA code** report is resolved.

## v0.8.4-rootless.25 - 2026-09-04

### Changes

- Fixed signing failing with **Apple returned an unreadable Developer Services
  response** when the device was locked immediately after pressing **Sign**.
- ReProvision now keeps an active signing operation alive through the lock
  transition and preserves the Apple authentication identity for the full
  signing pass.
- Added automatic recovery for temporary Apple response failures caused by the
  Wi-Fi/background transition.
- Removed the duplicate generic error notification after an app-specific
  signing error had already been shown.

## v0.8.4-rootless.24 - 2026-09-04

### Changes

- Fixed **Initiate Background Signing** doing nothing when the daemon was
  disconnected or no applications needed signing.
- The button now runs a real background-signing check and reports whether it
  succeeded, found no apps to sign, needs login, or could not reach the daemon.
- Added a lock-screen notification for the test result so background signing
  can be verified after locking the device.
- Prevented repeated taps and overlapping background wakes from starting
  duplicate signing operations.

## v0.8.4-rootless.23 - 2026-09-04

### Changes

- Fixed successful 2FA verification sometimes requiring the user to cancel
  and sign in a second time before the account was accepted.
- Added automatic retries while Apple finishes creating the trusted login
  session after accepting a verification code.
- Prevented an already-consumed verification session from being reused by
  **Confirm** or **Send New Code**.
- Removed duplicate Developer account requests that could turn a successful
  Apple login into **Your session has expired**.
- Improved compatibility with account-specific Apple authentication response
  formats and incomplete account metadata.
- Fixed automatic re-signing not starting when the device was locked or asleep.
- Migrated existing saved credentials so they remain available to automatic
  signing after the first unlock.
- Added a native background-fetch fallback and combined duplicate wake requests
  into one signing pass.
- Fixed the daemon reading background-signing switches from the wrong settings
  domain.

## v0.8.4-rootless.22 - 2026-09-01

### Changes

- Fixed **Apple did not return a usable trusted phone number** even when the
  verification SMS was delivered successfully.
- Improved SMS and voice verification by using the trusted phone identifier
  and delivery method returned for the Apple account.
- Fixed a valid verification code sometimes appearing to fail after Apple had
  already accepted it.
- Removed the duplicate account-team check after 2FA and added a retry when
  Apple temporarily fails to return the account's developer team.
- Prevented expired or already-consumed verification sessions from being used
  again by **Send New Code** or **Confirm**.

### Login notice

- Apple may accept the verification code and cache the trusted session before
  ReProvision finishes loading the developer account. If the first attempt
  then reports **Your session has expired**, **Apple authentication session is
  incomplete**, or returns to the login screen, fully close ReProvision from
  the App Switcher, reopen it, and sign in again. Apple may reuse the cached
  trusted session, so a second verification code might not be requested.
- If several codes were requested, only the newest code is valid. Do not keep
  submitting an older code.
- The corrected SMS flow was confirmed on a physical iOS 16.7.15 device, but
  Apple's private authentication service can behave differently between
  accounts and iOS versions. A successful login on one account does not
  guarantee identical behavior for every account.

## v0.8.4-rootless.21 - 2026-09-01

### Fixed

- Fixed automatic re-sign timers being recreated on inactive XPC and Darwin-
  notification worker run loops, which silently prevented later checks from
  firing until the display was turned on again.
- Background wake scheduling now defaults on for automatic re-signing and is
  rebuilt immediately when its switch, check interval, or automatic re-sign
  preference changes.
- Fixed Low Power Mode skips permanently stopping the one-shot signing timer;
  the next check is now scheduled even when the current check is deferred.
- Fixed app-side and daemon-side XPC invalidation races where an old
  connection callback could destroy a newly established replacement.
- Added bounded retries for locked-device SpringBoard launches and delayed
  process registration, with an unlock fallback only after background launch
  retries are exhausted.
- Added a suspended-launch compatibility fallback when modern SpringBoard
  rejects the legacy background-fetch activation-options dictionary.

### Compatibility

- Renamed the advanced option to **Wake for Background Re-sign** and enabled
  it by default for new installations while preserving an explicit user choice
  to disable it.
- Built and launch-tested on an iOS 18.5 simulator. Hardware wake and locked-
  device assertion behavior still require validation with the rootless package
  installed on a physical device.

## v0.8.4-rootless.20 - 2026-08-31

### Fixed

- Fixed valid Apple verification codes being rejected for accounts whose
  trusted phone-number identifier is not `1`.
- ReProvision now reads Apple's current trusted-phone metadata and uses the
  account's actual phone-number identifier and `sms` or `voice` delivery mode.
- Phone-delivered codes are now submitted through Apple's phone-verification
  endpoint instead of the incompatible trusted-device validation endpoint.
- Verification-code requests now validate the HTTP status and Apple error
  response instead of displaying a code-entry screen after a rejected request.
- Localized decimal digits from iOS keyboards and one-time-code AutoFill are
  normalized to the six ASCII digits required by Apple's authentication API.
- Clarified that requesting another verification code invalidates older codes.

### Compatibility

- Built and launch-tested on both iPhone and iPad iOS 18.5 simulators. Apple
  account authentication still requires confirmation on a physical device.

## v0.8.4-rootless.19 - 2026-08-31

### Fixed

- Fixed the **Loading...** and progress interfaces sometimes remaining visible
  after an app was installed, signed, or re-signed successfully.
- Prevented duplicate signing-completion callbacks from starting competing
  dismissal animations or leaving the application-detail panel on screen.
- Installation-interface cleanup now completes correctly even when UIKit
  interrupts its dismissal animation during an installer transition.
- Removed the unnecessary **Loading...** alert from local IPA and share imports
  and fixed the presentation race in the remote IPA download flow.

## v0.8.4-rootless.18 - 2026-08-31

### Fixed

- Fixed scheduled automatic re-sign checks being cancelled whenever the
  display turned off. The persistent daemon now keeps its timer armed and can
  launch ReProvision in the background while the device remains locked.

### Compatibility

- Rebuilt and launch-tested the current source on an iOS 18.5 simulator.
- A daemon-scheduled re-sign completed on the jailbroken iPhone VM while the
  device was locked and ReProvision was terminated before the timer fired.

## v0.8.4-rootless.17 - 2026-08-31

### Fixed

- Fixed intermittent **2FA code is incorrect** and **Your session has expired**
  failures caused by changing the remote ADI identity between GrandSlam login,
  verification-code submission, token issuance, and Developer Services calls.
- Transient anisette failures now retry with the identity already bound to the
  active session instead of silently reprovisioning it. A stale identity can
  still be replaced safely before a new manual sign-in begins.
- Added the iOS 26 `InstallCoordination` installation path and required
  platform entitlement, replacing the unsupported `LSApplicationWorkspace`
  install call that failed with `NSOSStatusErrorDomain` code `-4`.
- Dopamine and other re-signed applications now wait for the real asynchronous
  installation result before ReProvision reports success or removes the old
  working copy.
- Fixed failed installs incorrectly producing a second **Signed** success
  notification.
- Fixed the install/re-sign progress overlay remaining locked after the iOS 26
  asynchronous installer had already completed.

### Compatibility

- The new installation path is used on iOS 26 and later. iOS 15 through iOS 18
  retain the existing MobileInstallation-compatible path.

## v0.8.4-rootless.16 - 2026-08-27

### Added

- Added complete adaptive dark-mode styling across the app, including the
  dashboard, account flow, settings, detail screens, alerts, cells, and Add
  and Sign controls.

### Fixed

- Fixed apps that installed successfully on iOS 18 but were rejected when
  launched. The embedded signer now creates valid DER entitlements with
  variable-width lengths and correctly handles the value types used by modern
  entitlement dictionaries.
- Replaced obsolete bundle resource-sealing rules with the modern iOS
  `CodeResources` format accepted by strict code-signature validation.
- Preserved each extension and Watch app's own entitlements while sealing its
  parent application instead of applying the main app's entitlements to every
  nested executable.
- Corrected executable-segment flags and standards-compliant ad-hoc signature
  metadata used by simulator validation.

### Compatibility

- The signing and launch path was verified with native builds on iOS 16.4 and
  iOS 18.5 simulators. iOS 26 is not yet claimed as tested support and still
  requires verification on a compatible physical rootless-jailbroken device.

## v0.8.4-rootless.15 - 2026-08-27

### Fixed

- Fixed **Multiple .app bundles with the bundle ID** after an earlier signing
  attempt left stale application bundles in a shared extraction directory.
  Every signing operation now uses a clean, unique workspace and validates
  that the IPA contains exactly one top-level application bundle.
- Fixed direct IPA installation failures caused by passing the app's original
  bundle identifier to MobileInstallation after signing changed it to the
  Personal Team identifier.
- ReProvision no longer removes an existing app before its signed replacement
  installs successfully. A failed replacement now leaves the working app in
  place.
- Replaced **NULL** installation alerts with the original installer
  description, error domain and code, plus the original and signed bundle IDs
  when they differ.
- Fixed the fallback IPA-signing API reusing extraction directories and
  repacking a path other than the one it had actually unpacked.

## v0.8.4-rootless.14 - 2026-08-27

### Fixed

- Fixed Apple rejecting signing with **You currently already have a current
  development certificate or a pending certificate request** after an upgrade
  or reinstall changed ReProvision's locally stored machine UUID.
- ReProvision now verifies an existing certificate against the private key in
  its keychain. A cryptographically matching, unexpired certificate is reused
  even if its old machine UUID differs, and the local UUID is reconciled for
  subsequent signing operations.
- Certificate recovery does not revoke unrelated AltStore, Xcode, or
  ReProvision certificates belonging to another device.

## v0.8.4-rootless.13 - 2026-08-27

This release is branded **ReProvision Reborn… Again** and brings ReProvision
to rootless jailbreaks on iOS 15 and newer. The complete sign-in, 2FA,
certificate, signing, installation, and re-signing flow was tested on a
physical iOS 17.2 device.

### Added

- Added a complete rootless package layout under `/var/jb` for the app, share
  extension, launch daemon, and maintainer scripts.
- Added rootless daemon loading and automatic background-signing support.
- Restored trusted-device two-factor authentication with an in-app six-digit
  code field, Confirm action, and resend support.
- Added a persistent per-installation anisette identity with connection
  timeouts and retry handling.
- Added an iOS 17.2 Simulator build and launch-validation workflow.
- Added `b4db1r3` as a maintainer while retaining the original author credits
  and package identifier for upgrade compatibility.

### Fixed

- Fixed apps signed by ReProvision installing successfully but being rejected
  before launch on iOS 17. The embedded signer now emits SHA-256 as the primary
  CodeDirectory and retains SHA-1 as a compatibility alternate.
- Updated the packaged app, extension, and daemon to modern CodeDirectory
  signatures accepted by iOS 17.
- Fixed the ReProvision startup crash caused by obsolete Firebase crash
  handling on modern iOS.
- Fixed the **Could not connect to daemon** condition that disabled automatic
  background signing on rootless jailbreaks.
- Fixed repeated **Your session has expired** failures after successful Apple
  account authentication.
- Fixed transient anisette WebSocket failures reported as **Socket is not
  connected (57)**.
- Fixed the inactive **Continue Authentication** action and missing trusted-
  device verification-code interface.
- Fixed apps whose bundle identifiers already contained a Personal Team
  suffix, preventing malformed double-suffixed App IDs and profiles.
- Fixed successfully signed apps incorrectly appearing under **Expiring
  Soon** instead of **Recently Signed** on modern iOS.
- Removed the obsolete exact Debian-receipt check that caused an immediate
  exit when a repository rewrote the package identifier.
- Hardened provisioning-profile parsing and removed sensitive authentication
  logging.

### Important

- Apps signed by revision 12 or older must be signed again after upgrading;
  updating ReProvision does not replace an app's existing invalid signature.
- Free Apple accounts remain subject to Apple's active-certificate and
  provisioning limits.
- No Apple credentials, session tokens, Team IDs, or device-specific values
  are embedded in the package.
- iOS 15 and iOS 16 meet the build target but have not received the same full
  physical-device validation as iOS 17.2.

## v0.8.4 - 2026-06-05

Repository maintenance release. No application binary is attached to this release.

- Documented the current conservative maintenance scope.
- Added security reporting guidance for sensitive workflows.
- Added structured issue templates for reproducible bug reports and non-sensitive security hardening suggestions.
- Added a best-effort DevSkim security scanning baseline.
