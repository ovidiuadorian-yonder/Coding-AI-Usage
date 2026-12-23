#!/bin/bash
set -euo pipefail

# Runs release.sh in a throwaway copy with every system tool stubbed: no signing, no network.
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
RELEASE_SCRIPT="${SCRIPT_DIR}/../release.sh"
[[ -x "${RELEASE_SCRIPT}" ]] || { echo "release.sh is missing or not executable"; exit 1; }

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
mkdir -p "${WORK}/bin" "${WORK}/repo/CodingAIUsage"
cp "${RELEASE_SCRIPT}" "${WORK}/repo/release.sh"
cp "${SCRIPT_DIR}/../CodingAIUsage/Info.plist" "${WORK}/repo/CodingAIUsage/Info.plist"

stub() { printf '#!/bin/bash\n%s\n' "$2" > "$1"; chmod +x "$1"; }
stub "${WORK}/repo/build.sh" 'echo "build UNIVERSAL=${UNIVERSAL:-} SIGN_IDENTITY=${SIGN_IDENTITY:-}" >> "${CALLS}"
mkdir -p "Coding AI Usage.app/Contents/MacOS"'
stub "${WORK}/bin/security" 'printf "%b" "${IDENTITIES}"'
stub "${WORK}/bin/git" 'case "$1" in status) printf "%s" "${DIRTY:-}";; tag) printf "%s" "${TAGS:-}";; esac'
stub "${WORK}/bin/codesign" 'echo "codesign $*" >> "${CALLS}"'
stub "${WORK}/bin/spctl" 'echo "spctl $*" >> "${CALLS}"'
stub "${WORK}/bin/lipo" 'echo "x86_64 arm64"'
stub "${WORK}/bin/hdiutil" 'echo "hdiutil $*" >> "${CALLS}"; for last; do :; done; echo dmg > "${last}"'
stub "${WORK}/bin/xcrun" 'echo "xcrun $*" >> "${CALLS}"
case "$1 $2" in
    "notarytool history") exit "${PROFILE_EXIT:-0}";;
    "notarytool submit") echo "{\"id\":\"sub-1\",\"status\":\"${STATUS:-Accepted}\"}";;
    "notarytool log") echo "apple-log-detail";;
esac'

ONE='  1) AAA "Developer ID Application: Test One (T1)"\n'
TWO="${ONE}"'  2) BBB "Developer ID Application: Test Two (T2)"\n'
SELF='  1) CCC "Coding AI Usage Self-Signed"\n'
export CALLS="${WORK}/calls"

run() { # VAR=value... ; sets OUT and CODE
    : > "${CALLS}"
    CODE=0
    OUT="$(env -u SIGN_IDENTITY -u NOTARY_PROFILE PATH="${WORK}/bin:${PATH}" "$@" "${WORK}/repo/release.sh" 2>&1)" || CODE=$?
}
fail() { echo "FAIL: $1"; echo "${OUT}"; exit 1; }
stops_before_build() { # description, expected text
    [[ "${CODE}" -ne 0 ]] || fail "$1: expected a non-zero exit"
    [[ "${OUT}" == *"$2"* ]] || fail "$1: expected message containing '$2'"
    ! grep -q '^build' "${CALLS}" || fail "$1: built anyway"
}

run IDENTITIES="${SELF}";                      stops_before_build "no Developer ID" "Developer ID Application"
run IDENTITIES="${TWO}";                       stops_before_build "several identities" "SIGN_IDENTITY"
run IDENTITIES="${SELF}" SIGN_IDENTITY="Coding AI Usage Self-Signed"
stops_before_build "self-signed override" "Developer ID Application"
run IDENTITIES="${ONE}" PROFILE_EXIT=1;        stops_before_build "missing profile" "store-credentials"
run IDENTITIES="${ONE}" DIRTY=" M README.md";  stops_before_build "dirty tree" "uncommitted"
run IDENTITIES="${ONE}" TAGS="v1.0.0";         stops_before_build "existing tag" "v1.0.0"

# notarytool exits 0 even when Apple rejects the upload.
run IDENTITIES="${ONE}" STATUS=Invalid
[[ "${CODE}" -ne 0 ]] || fail "rejected: expected a non-zero exit"
[[ "${OUT}" == *"apple-log-detail"* ]] || fail "rejected: expected Apple's log"
! grep -q 'stapler' "${CALLS}" || fail "rejected: stapled anyway"
[[ "${OUT}" != *"gh release create"* ]] || fail "rejected: offered to publish"
[[ ! -e "${WORK}/repo/Coding-AI-Usage-1.0.0.dmg" ]] || fail "rejected: left a DMG behind"

run IDENTITIES="${ONE}"
[[ "${CODE}" -eq 0 ]] || fail "success: expected exit 0"
grep -q '^build UNIVERSAL=1 SIGN_IDENTITY=Developer ID Application: Test One (T1)$' "${CALLS}" || fail "success: wrong build settings"
grep -q '^xcrun stapler staple' "${CALLS}" || fail "success: not stapled"
grep -q '^xcrun stapler validate' "${CALLS}" || fail "success: staple not validated"
grep -q '^spctl' "${CALLS}" || fail "success: Gatekeeper not checked"
[[ "${OUT}" == *"gh release create v1.0.0"* ]] || fail "success: publish command not printed"
(cd "${WORK}/repo" && shasum -a 256 -c Coding-AI-Usage-1.0.0.dmg.sha256 >/dev/null) || fail "success: bad checksum"

echo "release.sh checks passed"
