# Shared by the macOS build and DMG packager; package.json is the version source.
mail_bundle_id() {
  printf '%s\n' "${ATLAS_BUNDLE_ID:-com.atlasmail.app}"
}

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
  local expected_id="${3:-$(mail_bundle_id)}"
  "$python" - "$1" "$2" "$expected_id" <<'PYBUNDLE'
import pathlib, plistlib, sys

bundle, expected, expected_id = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3]
try:
    with (bundle / "Contents" / "Info.plist").open("rb") as plist:
        metadata = plistlib.load(plist)
except (OSError, ValueError, plistlib.InvalidFileException):
    sys.exit(f"No valid app at {bundle}; run bash native/build.sh first")
if metadata.get("CFBundleIdentifier") != expected_id or any(
    metadata.get(key) != expected for key in ("CFBundleShortVersionString", "CFBundleVersion")
):
    sys.exit(f"Unexpected Atlas Mail bundle ID or version in {bundle}; expected {expected_id} / {expected}. Rebuild before packaging.")
PYBUNDLE
}
