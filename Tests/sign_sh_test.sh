#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SIGN_SCRIPT="${SCRIPT_DIR}/../sign.sh"

[[ -f "${SIGN_SCRIPT}" ]] || { echo "sign.sh is missing"; exit 1; }
[[ -x "${SIGN_SCRIPT}" ]] || { echo "sign.sh is not executable"; exit 1; }

grep -q -- '--force --options runtime' "${SIGN_SCRIPT}" || { echo "expected a forced hardened-runtime signature in sign.sh"; exit 1; }
grep -q 'SIGN_IDENTITY' "${SIGN_SCRIPT}" || { echo "expected overridable SIGN_IDENTITY in sign.sh"; exit 1; }
grep -q 'find-identity' "${SIGN_SCRIPT}" || { echo "expected an identity-existence check in sign.sh"; exit 1; }

ROOT="${SCRIPT_DIR}/.."
grep -q -- '--entitlements' "${SIGN_SCRIPT}" || { echo "expected sign.sh to apply the entitlements"; exit 1; }
grep -q -- '--timestamp' "${SIGN_SCRIPT}" || { echo "expected a secure timestamp for Developer ID signatures"; exit 1; }

# The Terminal buttons run osascript; the hardened runtime blocks that without both of these.
[[ "$(plutil -extract 'com\.apple\.security\.automation\.apple-events' raw "${ROOT}/CodingAIUsage.entitlements")" == "true" ]] \
    || { echo "expected the apple-events entitlement"; exit 1; }
[[ -n "$(plutil -extract NSAppleEventsUsageDescription raw "${ROOT}/CodingAIUsage/Info.plist")" ]] \
    || { echo "expected NSAppleEventsUsageDescription in Info.plist"; exit 1; }

# With a guaranteed-missing identity the script must fail loudly (missing bundle or missing identity).
if SIGN_IDENTITY="nonexistent-identity-$$" bash "${SIGN_SCRIPT}" >/dev/null 2>&1; then
    echo "expected sign.sh to exit non-zero for a missing identity"
    exit 1
fi

echo "sign.sh checks passed"
