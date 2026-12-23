#!/bin/bash
set -euo pipefail

# Builds, signs, notarizes and packages a DMG for download. Never publishes it.
#
#   SIGN_IDENTITY   Developer ID Application identity (needed only if several are installed)
#   NOTARY_PROFILE  notarytool keychain profile (default: coding-ai-usage)

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "${SCRIPT_DIR}"

APP_NAME="Coding AI Usage"
APP_BUNDLE="${APP_NAME}.app"
NOTARY_PROFILE="${NOTARY_PROFILE:-coding-ai-usage}"
VERSION="$(plutil -extract CFBundleShortVersionString raw CodingAIUsage/Info.plist)"
TAG="v${VERSION}"
DMG="Coding-AI-Usage-${VERSION}.dmg"

die() { echo "error: $1" >&2; exit 1; }

# --- Preflight: everything that can fail cheaply fails before the build ---

identities="$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: .*\)".*/\1/p' | sort -u)"
if [[ -n "${SIGN_IDENTITY:-}" ]]; then
    grep -qxF -- "${SIGN_IDENTITY}" <<<"${identities}" \
        || die "\"${SIGN_IDENTITY}\" is not an installed Developer ID Application identity."
else
    [[ -n "${identities}" ]] \
        || die "no Developer ID Application identity found. Create one in Xcode > Settings > Accounts > Manage Certificates."
    [[ "$(wc -l <<<"${identities}")" -eq 1 ]] \
        || die "several Developer ID identities found. Set SIGN_IDENTITY to one of:
${identities}"
    SIGN_IDENTITY="${identities}"
fi
export SIGN_IDENTITY

[[ -z "$(git status --porcelain)" ]] || die "the working tree has uncommitted changes. Commit them first."
[[ -z "$(git tag --list "${TAG}")" ]] || die "${TAG} already exists. Raise the version in CodingAIUsage/Info.plist."

xcrun notarytool history --keychain-profile "${NOTARY_PROFILE}" >/dev/null \
    || die "cannot use notarization profile \"${NOTARY_PROFILE}\". If it does not exist yet, run:
  xcrun notarytool store-credentials \"${NOTARY_PROFILE}\""

# --- Build and package ---

echo "Releasing ${APP_NAME} ${VERSION} as \"${SIGN_IDENTITY}\"..."
UNIVERSAL=1 "${SCRIPT_DIR}/build.sh"

archs="$(lipo -archs "${APP_BUNDLE}/Contents/MacOS/CodingAIUsage")"
[[ "${archs}" == *arm64* && "${archs}" == *x86_64* ]] || die "expected a universal executable, got: ${archs}"

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
mkdir "${WORK}/dmg"
cp -R "${APP_BUNDLE}" "${WORK}/dmg/"
ln -s /Applications "${WORK}/dmg/Applications"

# Work on a temporary DMG so a failed run never leaves one that looks ready to publish.
rm -f "${DMG}" "${DMG}.sha256"
hdiutil create -quiet -volname "${APP_NAME}" -srcfolder "${WORK}/dmg" -format UDZO "${WORK}/${DMG}"
codesign --force --timestamp --sign "${SIGN_IDENTITY}" "${WORK}/${DMG}"

# --- Notarize ---

echo "Submitting to Apple for notarization. This usually takes a few minutes..."
xcrun notarytool submit "${WORK}/${DMG}" --keychain-profile "${NOTARY_PROFILE}" \
    --wait --output-format json > "${WORK}/result.json" \
    || { cat "${WORK}/result.json" >&2; die "the notarization request failed."; }

# notarytool can exit 0 for a rejected submission, so check the status itself.
status="$(plutil -extract status raw "${WORK}/result.json")"
if [[ "${status}" != "Accepted" ]]; then
    submission="$(plutil -extract id raw "${WORK}/result.json")"
    xcrun notarytool log "${submission}" --keychain-profile "${NOTARY_PROFILE}" >&2 || true
    die "Apple did not accept the app (status: ${status})."
fi

xcrun stapler staple "${WORK}/${DMG}"

# --- Verify what users will download ---

xcrun stapler validate "${WORK}/${DMG}"
spctl --assess --type open --context context:primary-signature --verbose=2 "${WORK}/${DMG}"
spctl --assess --type execute --verbose=2 "${APP_BUNDLE}"

mv "${WORK}/${DMG}" "${DMG}"
shasum -a 256 "${DMG}" > "${DMG}.sha256"

cat <<EOF

Ready: ${DMG}

Nothing has been published. After testing the DMG, publish it with:

  gh release create ${TAG} "${DMG}" "${DMG}.sha256" --target $(git rev-parse HEAD) --title "${APP_NAME} ${VERSION}" --generate-notes
EOF
