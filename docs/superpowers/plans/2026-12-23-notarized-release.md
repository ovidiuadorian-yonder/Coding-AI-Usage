# Free Notarized Download Implementation Plan

**Goal:** Produce a signed, notarized, universal DMG with one command, without publishing it.

**Architecture:** `release.sh` runs preflight checks, calls `build.sh` (which calls `sign.sh`), then
packages, notarizes, staples and verifies. Local `deploy.sh` builds keep the self-signed route.

**Tech Stack:** Bash 3.2, SwiftPM, `codesign`, `hdiutil`, `notarytool`, `stapler`, `spctl`

**Spec:** `docs/superpowers/specs/2026-12-23-notarized-release-design.md`

## Global Constraints

- macOS 14.0 minimum, `arm64` and `x86_64`.
- No Apple password, key or token in the repository, scripts or logs.
- `release.sh` never publishes. It prints the `gh release create` command.
- `CodingAIUsage/Info.plist` is the only source of the version.

## Review Focus

- `notarytool` exits 0 for a rejected submission: read the status, print the log, stop.
- Several Developer ID identities are installed: stop and ask for `SIGN_IDENTITY`.
- `SIGN_IDENTITY` names a self-signed or development certificate: stop before building.
- The version is already tagged: stop before building.
- The working tree is dirty: stop before building.

## Tasks

### Task 1: Signing

**Files:** create `CodingAIUsage.entitlements`; modify `sign.sh`, `CodingAIUsage/Info.plist`,
`Tests/sign_sh_test.sh`

- [ ] Test that `sign.sh` passes `--entitlements`, uses `--timestamp`, and that both plists declare
  the Terminal permission. Run it and see it fail.
- [ ] Add `com.apple.security.automation.apple-events` and `NSAppleEventsUsageDescription`. Use
  `--timestamp` only for `Developer ID Application:` identities.
- [ ] Run the test and see it pass.

### Task 2: Universal build

**Files:** modify `build.sh`, `Tests/build_sh_test.sh`

**Produces:** `UNIVERSAL=1 ./build.sh` builds both architectures. The default stays native.

- [ ] Update the test for the `UNIVERSAL` switch and `--show-bin-path`. See it fail.
- [ ] Copy the executable from the path SwiftPM reports. See the test pass.

### Task 3: Release script

**Files:** create `release.sh`, `Tests/release_sh_test.sh`; modify `.gitignore`

**Consumes:** `UNIVERSAL=1`, `SIGN_IDENTITY`

**Produces:** `Coding-AI-Usage-<version>.dmg` and `.dmg.sha256`. `NOTARY_PROFILE` defaults to
`coding-ai-usage`.

- [ ] Write a test that stubs the system tools and covers every Review Focus line, a missing
  identity, a missing profile and a successful run. See it fail.
- [ ] Implement the script. See the test pass.

### Task 4: Licence and README

**Files:** create `LICENSE`; modify `README.md`

- [ ] Add the MIT text, the download section, the Terminal permission, the unofficial notice and
  the release steps.

### Task 5: Verification

- [ ] Run the Swift tests and all shell tests.
- [ ] Build a universal bundle and check its architectures, minimum macOS version, entitlements and
  signature. Build and mount a DMG.
