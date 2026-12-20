#!/bin/bash
set -euo pipefail
[[ "$(uname -s)" == Darwin ]] || { echo '需要 macOS 和 Xcode 命令行工具。' >&2; exit 1; }
native_root="$(cd "$(dirname "$0")" && pwd -P)"
project_root="$(dirname "$native_root")"
python="${MAIL_LITE_PYTHON:-python3}"
command -v "$python" >/dev/null || { echo "找不到用于生成安装包元数据的 Python。" >&2; exit 1; }
source "$native_root/release-version.sh"
version="$(mail_release_version "$project_root")"
arch="$(uname -m)"
case "$arch" in arm64|x86_64) ;; *) echo '不支持的处理器架构' >&2; exit 1;; esac
output="$project_root/dist/atlas-preview"
[[ ! -L "$output" && ! -L "$project_root/dist" ]] || exit 1
mkdir -p "$output"
stage="$(mktemp -d "$output/stage.XXXXXX")"
trap 'rm -rf -- "$stage"' EXIT
app="$stage/payload/Atlas Desk.app"
name="Atlas-Desk-Preview-$version-$arch.dmg"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$stage/compiler-cache"
CLANG_MODULE_CACHE_PATH="$stage/compiler-cache" xcrun swiftc -module-cache-path "$stage/compiler-cache" \
  -swift-version 5 -O -target "$arch-apple-macosx14.0" -D MAIL_LITE_TESTS -D ATLAS_PREVIEW \
  -framework AppKit -framework WebKit -framework CryptoKit -framework Security -framework ImageIO \
  -framework PDFKit -framework Quartz -framework SwiftUI -framework UserNotifications -framework Network -lsqlite3 \
  "$native_root"/Sources/*.swift -o "$app/Contents/MacOS/Atlas Desk"
cp "$project_root/assets/Mail_macOS.icns" "$app/Contents/Resources/MailLite.icns"
cp "$project_root/assets/logo.png" "$app/Contents/Resources/MailLiteBrand.png"
"$python" - "$app" "$version" <<'PY'
import plistlib, sys
from pathlib import Path
app, version = sys.argv[1:]
info = dict(CFBundleExecutable='Atlas Desk', CFBundleIdentifier='local.mail-lite.atlas-preview',
            CFBundleName='Atlas Desk', CFBundleDisplayName='Atlas Desk',
            CFBundlePackageType='APPL', CFBundleShortVersionString=version, CFBundleVersion=version,
            CFBundleIconFile='MailLite.icns', LSMinimumSystemVersion='14.0', NSHighResolutionCapable=True,
            NSPrincipalClass='NSApplication')
with (Path(app) / 'Contents/Info.plist').open('wb') as f:
    plistlib.dump(info, f)
PY
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
hdiutil create -quiet -volname 'Atlas Desk Preview' -srcfolder "$stage/payload" -format UDZO "$stage/$name"
hdiutil verify "$stage/$name"
if [[ -e "$output/$name" ]]; then
    name="Atlas-Desk-Preview-$version-$arch-$(date '+%Y%m%d-%H%M%S').dmg"
fi
image="$(find "$stage" -maxdepth 1 -type f -name '*.dmg' -print -quit)"
mv "$image" "$output/$name"
shasum -a 256 "$output/$name"
