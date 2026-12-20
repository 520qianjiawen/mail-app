# Shared by the macOS build and DMG packager; package.json is the version source.
mail_release_version() {
  "$python" - "$1/package.json" <<'PYVERSION'
import json, re, sys

with open(sys.argv[1], encoding="utf-8") as manifest:
    version = json.load(manifest).get("version")
if not isinstance(version, str) or re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version) is None:
    sys.exit("package.json must specify a numeric macOS release version (e.g. 0.4.97)")
print(version)
PYVERSION
}

mail_verify_bundle_version() {
  "$python" - "$1" "$2" <<'PYBUNDLE'
import pathlib, plistlib, sys

bundle, expected = pathlib.Path(sys.argv[1]), sys.argv[2]
try:
    with (bundle / "Contents" / "Info.plist").open("rb") as plist:
        metadata = plistlib.load(plist)
except (OSError, ValueError, plistlib.InvalidFileException):
    sys.exit(f"No valid app at {bundle}; run bash native/build.sh first")
if metadata.get("CFBundleIdentifier") != "local.mail-lite.native" or any(
    metadata.get(key) != expected for key in ("CFBundleShortVersionString", "CFBundleVersion")
):
    sys.exit(f"Unexpected Mail Lite bundle ID or version in {bundle}; expected version {expected}. Rebuild before packaging.")
PYBUNDLE
}
