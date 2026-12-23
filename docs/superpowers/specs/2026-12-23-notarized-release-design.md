# Free Notarized Download: Design

**Date:** 2026-12-23
**Status:** Approved
**Scope:** packaging, signing and release of the `Coding AI Usage` macOS app

## Intent

Let anyone download the app for free and open it without macOS blocking it, with every current
feature intact.

## Approaches

| Approach | Trade-off |
|---|---|
| **Notarized DMG on GitHub Releases (chosen)** | Keeps every feature. Needs the Apple Developer Program, $99 a year. |
| Reduced Mac App Store app | The sandbox removes Claude support. Codex and Devin need folder pickers and could still be rejected. |
| Download without notarization | Free, but macOS blocks the first launch until the user allows it in System Settings. |

## What gets built

1. **`release.sh`**, a new script that stops at the first failure:
   1. Check for a Developer ID Application identity, a notarization keychain profile and a clean
      git tree.
   2. Build and sign the app through `build.sh`.
   3. Put the app and an Applications shortcut in `Coding-AI-Usage-<version>.dmg`, and sign it.
   4. Submit with `xcrun notarytool submit --wait`. Print Apple's log if it is rejected.
   5. Staple the ticket, then check the result with `stapler validate` and `spctl`.
   6. Write a SHA-256 checksum and print the `gh release create` command. It does not run it.
2. **Universal build.** Release builds cover Apple silicon and Intel, since the app supports
   macOS 14. Local `./deploy.sh` builds stay as they are.
3. **`sign.sh` changes.** Add the entitlements file, and a secure timestamp for Developer ID
   signatures. The self-signed route for local builds keeps working.
4. **Terminal permission.** "Re-login Claude Code" and "Set Up Claude Usage" control Terminal with
   `osascript`. Add the `com.apple.security.automation.apple-events` entitlement and an
   `NSAppleEventsUsageDescription` message, so macOS can ask for permission.
5. **Version.** `Info.plist` stays the only source. The first release is 1.0.0, tagged `v1.0.0`.
6. **`LICENSE`.** Add the MIT text the README already links to, copyright Ovidiu Adorian.
7. **README.** Put the download first and building from source second. List the Terminal
   permission. State that the app is unofficial and not affiliated with Anthropic, OpenAI or the
   makers of Devin.
8. **`.gitignore`.** Ignore the generated DMG and checksum.

## Constraints

- No Apple password, key or token goes in the repository, scripts or logs. `release.sh` takes only
  the name of a keychain profile.
- Publishing the GitHub release is a separate step that Ovidiu approves each time.

## Not included

App Store submission, automatic updates, a Homebrew cask and releases from CI. Each can be added
later without changing this design.

## Steps only Ovidiu can do

1. Confirm which Apple Developer Program membership should own the app. Its name is visible in the
   app's signature.
2. Create a **Developer ID Application** certificate in that account.
3. Store the notarization credentials with `xcrun notarytool store-credentials`.

The code can be written before these are done. Notarization cannot be tested until they are.

## Checks before the first release

- Existing Swift and shell tests pass. A new shell test covers `release.sh` stopping when the
  identity or keychain profile is missing.
- The executable contains both `arm64` and `x86_64`.
- Apple accepts the DMG, and `stapler` and `spctl` pass.
- A copy downloaded through a browser opens normally on a Mac or user account that has never run
  the app. Claude, Codex and Devin each refresh, and both Terminal buttons work.
