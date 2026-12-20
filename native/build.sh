#!/bin/bash
set -euo pipefail
native_root="$(cd "$(dirname "$0")" && pwd -P)"
project_root="$(dirname "$native_root")"
python="${MAIL_LITE_PYTHON:-python3}"
source "$native_root/release-version.sh"
native_version="$(mail_release_version "$project_root")"
native_output="$project_root/dist/$native_version"
native_app="$native_output/Mail Lite.app"
mkdir -p "$native_app/Contents/MacOS" "$native_app/Contents/Resources"
xcrun swiftc -swift-version 5 -O -target arm64-apple-macosx14.0 \
  -framework AppKit -framework WebKit -framework CryptoKit -framework Security -framework ImageIO -framework PDFKit -framework Quartz -framework SwiftUI -framework UserNotifications -framework Network -lsqlite3 \
  "$native_root"/Sources/*.swift -o "$native_app/Contents/MacOS/Mail Lite"
# Use one icon source so macOS cannot select a stale asset catalog.
rm -f -- "$native_app/Contents/Resources/Assets.car" "$native_app/Contents/Resources/Mail_macOS.icns"
cp "$project_root/assets/Mail_macOS.icns" "$native_app/Contents/Resources/MailLite.icns"
cp "$project_root/assets/logo.png" "$native_app/Contents/Resources/MailLiteBrand.png"
"$python" - "$native_app" "$native_version" <<'PY'
import sys, plistlib
from pathlib import Path
app, version = Path(sys.argv[1]), sys.argv[2]
info = {
    'CFBundleExecutable': 'Mail Lite', 'CFBundleIdentifier': 'local.mail-lite.native',
    'CFBundleName': 'Mail Lite', 'CFBundleDisplayName': 'Mail Lite', 'CFBundlePackageType': 'APPL',
    'CFBundleShortVersionString': version, 'CFBundleVersion': version,
    'CFBundleIconFile': 'MailLite.icns',
    'LSMinimumSystemVersion': '14.0', 'NSHighResolutionCapable': True,
    'NSPrincipalClass': 'NSApplication', 'LSApplicationCategoryType': 'public.app-category.productivity',
    'NSHumanReadableCopyright': 'Personal mail client - independent of Zoho',
}
with (app/'Contents/Info.plist').open('wb') as f: plistlib.dump(info,f)
PY
verified_output="$(cd "$native_output" && pwd -P)"
[[ "$verified_output" == "$project_root/dist/$native_version" ]] || { echo 'Unexpected build output path' >&2; exit 1; }
rm -f -- "$verified_output/icon-info.plist"
sign_identity="${MAIL_LITE_SIGN_IDENTITY:-}"
if [[ -z "$sign_identity" ]]; then
  if security find-identity -v -p codesigning 2>/dev/null | grep -q '"Mail Lite Local"'; then
    sign_identity="Mail Lite Local"
  else
    sign_identity="-"
  fi
fi
mail_verify_bundle_version "$native_app" "$native_version"
codesign --force --sign "$sign_identity" "$native_app"
if [[ "${MAIL_LITE_SKIP_CHECKS:-0}" != "1" ]]; then
  codesign --verify --deep --strict "$native_app"
  bash "$native_root/test.sh"
fi
# After packaging and installation, run native/cleanup.py. Cleaning here can
# remove the build copy before the DMG has been created.
printf '%s\n' "$native_app"
