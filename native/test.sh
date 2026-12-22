#!/bin/bash
set -euo pipefail
native_root="$(cd "$(dirname "$0")" && pwd)"
native_test_dir="$(mktemp -d /tmp/mail-native-tests.XXXXXX)"
cleanup_test_dir() {
  local resolved expected_parent
  resolved="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "${native_test_dir:?}")"
  expected_parent="$(python3 -c 'import os; print(os.path.realpath("/tmp"))')"
  if [[ -d "$native_test_dir" && ! -L "$native_test_dir" && "$(dirname "$resolved")" == "$expected_parent" && "$(basename "$resolved")" == mail-native-tests.* ]]; then
    rm -rf -- "$resolved"
  fi
}
trap cleanup_test_dir EXIT

# Verify the same release contract used by both the build and DMG packager.
python="${MAIL_LITE_PYTHON:-python3}"
source "$native_root/release-version.sh"
release_version="$(mail_release_version "$(dirname "$native_root")")"
release_bundle_id="$(mail_bundle_id)"
test_app="$native_test_dir/Mail Lite.app"
"$python" - "$test_app" "$release_version" "$release_bundle_id" <<'PYRELEASE'
import pathlib, plistlib, sys

contents = pathlib.Path(sys.argv[1]) / "Contents"
contents.mkdir(parents=True)
with (contents / "Info.plist").open("wb") as plist:
    plistlib.dump({
        "CFBundleIdentifier": sys.argv[3],
        "CFBundleShortVersionString": sys.argv[2],
        "CFBundleVersion": sys.argv[2],
    }, plist)
PYRELEASE
mail_verify_bundle_version "$test_app" "$release_version" "$release_bundle_id"
if mail_verify_bundle_version "$test_app" "$release_version" "local.mail-lite.native" 2>/dev/null; then
  echo "FAIL: release helper accepted a legacy bundle ID" >&2
  exit 1
fi
if mail_verify_bundle_version "$test_app" "999.0.0" 2>/dev/null; then
  echo "FAIL: release helper accepted a stale bundle" >&2
  exit 1
fi
if mail_verify_bundle_version "$native_test_dir/nonexistent.app" "$release_version" 2>/dev/null; then
  echo "FAIL: release helper accepted a missing bundle" >&2
  exit 1
fi
echo "PASS: release version accepts the current bundle and rejects stale/missing bundles."

# 1. API harness tests
host_arch="$(uname -m)"
case "$host_arch" in arm64|x86_64) ;; *) echo "Unsupported host architecture: $host_arch" >&2; exit 1 ;; esac
xcrun swiftc -swift-version 5 -O -parse-as-library -target "$host_arch-apple-macosx14.0" \
  -framework WebKit -framework CryptoKit -framework ImageIO -framework Security \
  "$native_root/Sources/MailProviderPresets.swift" \
  "$native_root/Sources/Models.swift" \
  "$native_root/Sources/MailAppearanceMode.swift" \
  "$native_root/Sources/SenderIdentityModels.swift" \
  "$native_root/Sources/SenderIdentityDiscovery.swift" \
  "$native_root/Sources/MailReminderModels.swift" \
  "$native_root/Sources/SignatureModels.swift" \
  "$native_root/Sources/SignatureHTML.swift" \
  "$native_root/Sources/MailBodyPolicy.swift" \
  "$native_root/Sources/MailServerRejection.swift" \
  "$native_root/Sources/MailUploadProgress.swift" \
  "$native_root/Sources/MailUploadFailure.swift" \
  "$native_root/Sources/MailUploadDiagnostic.swift" \
  "$native_root/Sources/MailInlineImageSend.swift" \
  "$native_root/Sources/MailSourceIP.swift" \
  "$native_root/Sources/MailDetail.swift" \
  "$native_root/Sources/MailQuoteSeparator.swift" \
  "$native_root/Sources/MailInlineImageReference.swift" \
  "$native_root/Sources/MailOriginalHTML.swift" \
  "$native_root/Sources/MailRasterImage.swift" \
  "$native_root/Sources/MailOfficialProtocol.swift" \
  "$native_root/Sources/MailOfficialAPI.swift" \
  "$native_root/Sources/MailAPI.swift" \
  "$native_root/Sources/MailboxAPI.swift" \
  "$native_root/Sources/ZohoAPI.swift" \
  "$native_root/Sources/KeychainStore.swift" \
  "$native_root/Sources/ZohoOAuthManager.swift" \
  "$native_root/Tests/APIHarness.swift" \
  -o "$native_test_dir/api-tests"
"$native_test_dir/api-tests"

# 2. Full isolated self-test suite (compiled with MAIL_LITE_TESTS, never shipped in Mail Lite.app)
prod_sources=()
for src in "$native_root"/Sources/*.swift; do
  [[ "$(basename "$src")" == "main.swift" ]] && continue
  prod_sources+=("$src")
done
xcrun swiftc -swift-version 5 -O -D MAIL_LITE_TESTS -target "$host_arch-apple-macosx14.0" \
  -framework AppKit -framework WebKit -framework CryptoKit -framework Security \
  -framework ImageIO -framework PDFKit -framework Quartz -framework SwiftUI \
  -framework UserNotifications -lsqlite3 \
  "${prod_sources[@]}" \
  "$native_root"/Tests/Suite/*.swift \
  "$native_root/Tests/Runner/main.swift" \
  -o "$native_test_dir/self-tests"
"$native_test_dir/self-tests" --self-test
"$native_test_dir/self-tests" --smtp-test
"$native_test_dir/self-tests" --atlas-test

# These modes exercise AppKit/WebKit fixture workflows and may require a
# graphical macOS session. They reuse the same binary, without real mailboxes.
if [[ "${MAIL_LITE_EXTENDED_TESTS:-0}" == "1" ]]; then
  "$native_test_dir/self-tests" --send-repair-test
  "$native_test_dir/self-tests" --sync-test
  "$native_test_dir/self-tests" --workflow-repair-test
fi
