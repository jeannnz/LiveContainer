#!/usr/bin/env bash
set -euo pipefail

TEAM_ID="227Y32T2A3"
HOST_BUNDLE_ID="com.godot.livecontainer"
WORKER_COUNT="1"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --team)
      TEAM_ID="$2"
      shift 2
      ;;
    --bundle)
      HOST_BUNDLE_ID="$2"
      shift 2
      ;;
    --workers)
      WORKER_COUNT="$2"
      shift 2
      ;;
    *)
      echo "Unknown option: $1" >&2
      echo "Usage: $0 [--team <TEAM_ID>] [--bundle <HOST_BUNDLE_ID>] [--workers <1|2>]" >&2
      exit 1
      ;;
  esac
done

if [[ "$WORKER_COUNT" != "1" && "$WORKER_COUNT" != "2" ]]; then
  echo "Invalid --workers value: $WORKER_COUNT (expected 1 or 2)" >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
OUT_DIR="$REPO_ROOT/packages"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/wos-lc-trollstore.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT

LDID_BIN="$(command -v ldid || true)"
if [[ -z "$LDID_BIN" && -x /opt/homebrew/bin/ldid ]]; then
  LDID_BIN="/opt/homebrew/bin/ldid"
fi
if [[ -z "$LDID_BIN" ]]; then
  echo "Error: ldid not found" >&2
  exit 1
fi

LDID_LIB_DIR=""
if ! ( "$LDID_BIN" >/dev/null 2>&1 ) 2>/dev/null; then
  for candidate in /opt/homebrew/Cellar/libplist/*/lib/libplist-2.0.4.dylib /usr/local/Cellar/libplist/*/lib/libplist-2.0.4.dylib; do
    [[ -f "$candidate" ]] || continue
    cand_dir="$(dirname "$candidate")"
    if env DYLD_LIBRARY_PATH="$cand_dir" "$LDID_BIN" >/dev/null 2>&1; then
      LDID_LIB_DIR="$cand_dir"
      echo "Note: using compatible libplist from $LDID_LIB_DIR for ldid"
      break
    fi
  done
  if [[ -z "$LDID_LIB_DIR" ]]; then
    echo "Error: ldid failed to run (try 'brew reinstall ldid')" >&2
    "$LDID_BIN" || true
    exit 1
  fi
fi

run_ldid() {
  if [[ -n "$LDID_LIB_DIR" ]]; then
    env DYLD_LIBRARY_PATH="$LDID_LIB_DIR" "$LDID_BIN" "$@"
  else
    "$LDID_BIN" "$@"
  fi
}

if [[ "$TEAM_ID" == "AAAAA11111" ]]; then
  TEAM_SUFFIX=""
else
  TEAM_SUFFIX=".$TEAM_ID"
fi

APP_GROUP_ALTSTORE="group.com.rileytestut.AltStore${TEAM_SUFFIX}"
APP_GROUP_SIDESTORE="group.com.SideStore.SideStore${TEAM_SUFFIX}"

mkdir -p "$OUT_DIR" "$WORK_DIR/entitlements"

echo "=== Building Release xcarchive (team=$TEAM_ID, bundle=$HOST_BUNDLE_ID) ==="
ARCHIVE_PATH="$WORK_DIR/LiveContainer.xcarchive"
xcodebuild archive \
  -archivePath "$ARCHIVE_PATH" \
  -scheme LiveContainer \
  -project "$REPO_ROOT/LiveContainer.xcodeproj" \
  -sdk iphoneos \
  -arch arm64 \
  -configuration Release \
  DEVELOPMENT_TEAM="$TEAM_ID" \
  DEVELOPMENT_TEAM_SUFFIX="$TEAM_SUFFIX" \
  LIVECONTAINER_BUNDLE_IDENTIFIER="$HOST_BUNDLE_ID" \
  APP_GROUP_SIDESTORE="$APP_GROUP_SIDESTORE" \
  APP_GROUP_ALTSTORE="$APP_GROUP_ALTSTORE" \
  CODE_SIGN_IDENTITY="" \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGNING_ALLOWED=NO > "$WORK_DIR/xcodebuild.log" 2>&1 || {
    echo "xcodebuild failed! Tail of log:" >&2
    tail -n 80 "$WORK_DIR/xcodebuild.log" >&2
    exit 1
  }

APP_SRC="$ARCHIVE_PATH/Products/Applications/LiveContainer.app"
if [[ ! -d "$APP_SRC" ]]; then
  echo "Error: built app not found at $APP_SRC" >&2
  exit 1
fi

sign_embedded_frameworks() {
  local app_dir="$1"
  if [[ -d "$app_dir/Frameworks" ]]; then
    for fw in "$app_dir/Frameworks"/*.framework; do
      [[ -d "$fw" ]] || continue
      local fw_name
      fw_name="$(basename "$fw" .framework)"
      local exe_name="$fw_name"
      if [[ -f "$fw/Info.plist" ]]; then
        exe_name="$(plutil -extract CFBundleExecutable raw "$fw/Info.plist" 2>/dev/null || echo "$fw_name")"
      fi
      run_ldid -S "$fw/$exe_name"
    done
    for dylib in "$app_dir/Frameworks"/*.dylib; do
      [[ -f "$dylib" ]] || continue
      run_ldid -S "$dylib"
    done
  fi
}

python3 - <<'PY' "$REPO_ROOT" "$WORK_DIR/entitlements" "$TEAM_ID" "$HOST_BUNDLE_ID" "$APP_GROUP_ALTSTORE" "$APP_GROUP_SIDESTORE"
import os, plistlib, sys

repo_root, ent_dir, team_id, host_bundle, grp_alt, grp_side = sys.argv[1:7]

repls = {
    "$(DEVELOPMENT_TEAM)": team_id,
    "$(PRODUCT_BUNDLE_IDENTIFIER)": host_bundle,
    "$(AppIdentifierPrefix)": f"{team_id}.",
    "$(APP_GROUP_ALTSTORE)": grp_alt,
    "$(APP_GROUP_SIDESTORE)": grp_side,
}

def subst(obj):
    if isinstance(obj, str):
        for k, v in repls.items():
            obj = obj.replace(k, v)
        return obj
    if isinstance(obj, list):
        return [subst(x) for x in obj]
    if isinstance(obj, dict):
        return {k: subst(v) for k, v in obj.items()}
    return obj

host_priv_keys = {
    "platform-application": True,
    "com.apple.private.security.no-sandbox": True,
    "com.apple.private.persona-mgmt": True,
    "com.apple.multitasking.termination": True,
    "com.apple.springboard.launchapplications": True,
    "com.apple.frontboard.launchapplications": True,
    "com.apple.springboard.opensensitiveurl": True,
    "com.apple.private.assertions.unlimitedassertion": True,
    "com.apple.multitasking.unlimitedassertions": True,
    "com.apple.multitasking.systemappassertions": True,
}

specs = [
    ("entitlements.xml", "Host.plist", None, True),
    ("LiveProcess/LiveProcess.entitlements", "LiveProcess.plist", f"{team_id}.{host_bundle}.LiveProcess", False),
    ("LaunchAppExtension/LaunchAppExtension.entitlements", "LaunchAppExtension.plist", f"{team_id}.{host_bundle}.LaunchAppExtension", False),
    ("ShareExtension/ShareExtension.entitlements", "ShareExtension.plist", f"{team_id}.{host_bundle}.ShareExtension", False),
]

for rel, out_name, ext_app_id, is_host in specs:
    with open(os.path.join(repo_root, rel), "rb") as f:
        data = subst(plistlib.load(f))
    if is_host:
        data["application-identifier"] = f"{team_id}.{host_bundle}"
        data["com.apple.developer.team-identifier"] = team_id
        data.update(host_priv_keys)
    elif ext_app_id:
        data["application-identifier"] = ext_app_id
        data["com.apple.developer.team-identifier"] = team_id
    out_path = os.path.join(ent_dir, out_name)
    with open(out_path, "wb") as f:
        plistlib.dump(data, f, fmt=plistlib.FMT_XML, sort_keys=True)
    raw = open(out_path, "r", encoding="utf-8").read()
    assert "$(" not in raw, f"Unexpanded placeholder in {out_path}"

jit_helper_ent = {
    "platform-application": True,
    "com.apple.private.security.no-sandbox": True,
    "com.apple.private.security.no-container": True,
    "com.apple.private.persona-mgmt": True,
}
with open(os.path.join(ent_dir, "JitHelper.plist"), "wb") as f:
    plistlib.dump(jit_helper_ent, f, fmt=plistlib.FMT_XML, sort_keys=True)

# Shared Worker template (application-identifier patched per worker index below)
with open(os.path.join(repo_root, "entitlements.xml"), "rb") as f:
    host_data = subst(plistlib.load(f))

for idx in (2, 3):
    w_bundle = f"{host_bundle}.worker{idx}"
    w_ent = {
        "application-identifier": f"{team_id}.{w_bundle}",
        "com.apple.developer.team-identifier": team_id,
        "com.apple.developer.kernel.increased-memory-limit": True,
        "com.apple.security.application-groups": [grp_alt, grp_side],
        "get-task-allow": True,
        "keychain-access-groups": host_data["keychain-access-groups"],
    }
    out_path = os.path.join(ent_dir, f"Worker{idx}.plist")
    with open(out_path, "wb") as f:
        plistlib.dump(w_ent, f, fmt=plistlib.FMT_XML, sort_keys=True)
    raw = open(out_path, "r", encoding="utf-8").read()
    assert "$(" not in raw, f"Unexpanded placeholder in {out_path}"
PY

for p in "$WORK_DIR/entitlements"/*.plist; do
  plutil -lint "$p" > /dev/null
done

# 1. Build Host .tipa
echo "=== Packaging Host .tipa ==="
HOST_STAGE="$WORK_DIR/stage-host"
mkdir -p "$HOST_STAGE/Payload"
cp -R "$APP_SRC" "$HOST_STAGE/Payload/LiveContainer.app"
HOST_APP="$HOST_STAGE/Payload/LiveContainer.app"
rm -rf "$HOST_APP/Frameworks/SideStoreSupport.framework"
find "$HOST_APP" -type d -name "_CodeSignature" -exec rm -rf {} +
find "$HOST_APP" -type f -name "embedded.mobileprovision" -delete

IOS_SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
xcrun --sdk iphoneos clang -arch arm64 -isysroot "$IOS_SDK" -miphoneos-version-min=15.0 -O2 -Wall -Werror -o "$HOST_APP/wos-jit-helper" "$REPO_ROOT/scripts/wos_jit_helper.c"
chmod 0755 "$HOST_APP/wos-jit-helper"
run_ldid -S"$WORK_DIR/entitlements/JitHelper.plist" "$HOST_APP/wos-jit-helper"
JIT_HELPER_ENT_XML="$WORK_DIR/jit_helper_ent_verify.xml"
run_ldid -e "$HOST_APP/wos-jit-helper" > "$JIT_HELPER_ENT_XML"
python3 - <<'PY' "$JIT_HELPER_ENT_XML"
import plistlib, sys
with open(sys.argv[1], "rb") as f:
    ent = plistlib.load(f)
for key in (
    "platform-application",
    "com.apple.private.security.no-sandbox",
    "com.apple.private.security.no-container",
    "com.apple.private.persona-mgmt",
):
    assert ent.get(key) is True, f"Missing JitHelper entitlement: {key}"
PY
echo "JitHelper verified: wos-jit-helper"

sign_embedded_frameworks "$HOST_APP"
for appex in "$HOST_APP/PlugIns"/*.appex; do
  [[ -d "$appex" ]] || continue
  ext_name="$(basename "$appex" .appex)"
  ext_exe="$(plutil -extract CFBundleExecutable raw "$appex/Info.plist")"
  run_ldid -S"$WORK_DIR/entitlements/${ext_name}.plist" "$appex/$ext_exe"
done
HOST_EXE="$(plutil -extract CFBundleExecutable raw "$HOST_APP/Info.plist")"
run_ldid -S"$WORK_DIR/entitlements/Host.plist" "$HOST_APP/$HOST_EXE"

HOST_TIPA="$OUT_DIR/WOS-LC-Host-${TEAM_ID}.tipa"
rm -f "$HOST_TIPA"
(cd "$HOST_STAGE" && zip -qry "$HOST_TIPA" Payload -x "._*" -x ".DS_Store" -x "__MACOSX")

# Verify Host
HOST_ENT_XML="$WORK_DIR/host_ent_verify.xml"
run_ldid -e "$HOST_APP/$HOST_EXE" > "$HOST_ENT_XML"
HOST_UUID_FILE="$WORK_DIR/host_uuid.txt"
python3 - <<'PY' "$HOST_APP/$HOST_EXE" "$HOST_APP/Info.plist" "$HOST_ENT_XML" "$TEAM_ID" "$HOST_BUNDLE_ID" "$APP_GROUP_ALTSTORE" "$APP_GROUP_SIDESTORE" "$HOST_UUID_FILE"
import plistlib, struct, sys

bin_path, info_path, ent_path, team_id, host_bundle, grp_alt, grp_side, out_uuid_path = sys.argv[1:9]

with open(info_path, "rb") as f:
    info = plistlib.load(f)
assert info["CFBundleIdentifier"] == host_bundle, info["CFBundleIdentifier"]
assert info["CFBundleURLTypes"][0]["CFBundleURLSchemes"][0] == "livecontainer"

raw = open(ent_path, "r", encoding="utf-8").read()
assert "$(" not in raw, "Unexpanded placeholder in Host entitlements"
with open(ent_path, "rb") as f:
    ent = plistlib.load(f)
assert ent["application-identifier"] == f"{team_id}.{host_bundle}"
assert ent["com.apple.developer.team-identifier"] == team_id
assert set(ent["com.apple.security.application-groups"]) == {grp_alt, grp_side}
expected_kag = [f"{team_id}.com.kdt.livecontainer.shared"] + [f"{team_id}.com.kdt.livecontainer.shared.{i}" for i in range(1, 128)]
assert ent["keychain-access-groups"] == expected_kag, f"Host keychain count={len(ent['keychain-access-groups'])}"
for key in (
    "platform-application",
    "com.apple.private.security.no-sandbox",
    "com.apple.private.persona-mgmt",
    "com.apple.multitasking.termination",
    "com.apple.springboard.launchapplications",
    "com.apple.frontboard.launchapplications",
    "com.apple.springboard.opensensitiveurl",
    "com.apple.private.assertions.unlimitedassertion",
    "com.apple.multitasking.unlimitedassertions",
    "com.apple.multitasking.systemappassertions",
):
    assert ent.get(key) is True, f"Missing host entitlement: {key}"
assert "com.apple.private.security.no-container" not in ent, "Host must not have no-container"

with open(bin_path, "rb") as f:
    buf = f.read()
magic, _, _, _, ncmds, _, _, _ = struct.unpack_from("<IIIIIIII", buf, 0)
assert magic == 0xFEEDFACF, f"Unexpected Mach-O magic {hex(magic)}"
off = 32
found = ""
for _ in range(ncmds):
    cmd, cmdsize = struct.unpack_from("<II", buf, off)
    if cmd == 0x1B:
        found = buf[off + 8:off + 24].hex()
        break
    off += cmdsize
assert found, "LC_UUID not found in Host binary"
with open(out_uuid_path, "w", encoding="utf-8") as f:
    f.write(found)
PY
HOST_UUID="$(cat "$HOST_UUID_FILE")"
echo "Host verified: bundle=$HOST_BUNDLE_ID team=$TEAM_ID groups=128 uuid=$HOST_UUID"

# 2. Build Worker .tipa(s)
build_worker() {
  local idx="$1"
  local w_bundle="${HOST_BUNDLE_ID}.worker${idx}"
  local w_scheme="livecontainer${idx}"
  local w_exe="LiveContainerWorker${idx}"
  local w_stage="$WORK_DIR/stage-worker${idx}"
  echo "=== Packaging Worker${idx} .tipa ($w_bundle) ==="
  mkdir -p "$w_stage/Payload"
  cp -R "$APP_SRC" "$w_stage/Payload/LiveContainerWorker${idx}.app"
  local w_app="$w_stage/Payload/LiveContainerWorker${idx}.app"

  rm -rf "$w_app/PlugIns"
  rm -rf "$w_app/Frameworks/SideStoreSupport.framework"
  find "$w_app" -type d -name "_CodeSignature" -exec rm -rf {} +
  find "$w_app" -type f -name "embedded.mobileprovision" -delete

  local old_exe
  old_exe="$(plutil -extract CFBundleExecutable raw "$w_app/Info.plist")"
  mv "$w_app/$old_exe" "$w_app/$w_exe"

  # Update Info.plist and randomize LC_UUID so iOS never confuses Worker with Host.
  local w_uuid_file="$WORK_DIR/worker${idx}_uuid.txt"
  python3 - <<'PY' "$w_app/Info.plist" "$w_app/$w_exe" "$w_bundle" "$w_scheme" "$w_exe" "$idx" "$HOST_UUID" "$w_uuid_file"
import plistlib, struct, sys, uuid

info_path, bin_path, w_bundle, w_scheme, w_exe, idx, host_uuid, out_uuid_path = sys.argv[1:9]

with open(info_path, "rb") as f:
    info = plistlib.load(f)
info["CFBundleIdentifier"] = w_bundle
info["CFBundleDisplayName"] = f"WOS Worker {idx}"
info["CFBundleName"] = f"WOS Worker {idx}"
info["CFBundleExecutable"] = w_exe
info["LCWorkerRole"] = True
url_types = info.get("CFBundleURLTypes", [])
if url_types:
    first = dict(url_types[0])
    first["CFBundleURLName"] = f"{w_bundle}.urlscheme"
    first["CFBundleURLSchemes"] = [w_scheme]
    info["CFBundleURLTypes"] = [first]
info.pop("UTExportedTypeDeclarations", None)
with open(info_path, "wb") as f:
    plistlib.dump(info, f, fmt=plistlib.FMT_XML)

with open(bin_path, "rb") as f:
    buf = bytearray(f.read())
magic, _, _, _, ncmds, _, _, _ = struct.unpack_from("<IIIIIIII", buf, 0)
assert magic == 0xFEEDFACF, f"Unexpected Mach-O magic {hex(magic)}"
off = 32
new_uuid = uuid.uuid4()
while new_uuid.hex == host_uuid:
    new_uuid = uuid.uuid4()
patched = False
for _ in range(ncmds):
    cmd, cmdsize = struct.unpack_from("<II", buf, off)
    if cmd == 0x1B:
        buf[off + 8:off + 24] = new_uuid.bytes
        patched = True
        break
    off += cmdsize
assert patched, "LC_UUID not found in Worker binary"
with open(bin_path, "wb") as f:
    f.write(buf)
with open(out_uuid_path, "w", encoding="utf-8") as f:
    f.write(new_uuid.hex)
PY
  local w_uuid
  w_uuid="$(cat "$w_uuid_file")"

  sign_embedded_frameworks "$w_app"
  run_ldid -S"$WORK_DIR/entitlements/Worker${idx}.plist" "$w_app/$w_exe"

  local w_tipa="$OUT_DIR/WOS-LC-Worker${idx}-${TEAM_ID}.tipa"
  rm -f "$w_tipa"
  (cd "$w_stage" && zip -qry "$w_tipa" Payload -x "._*" -x ".DS_Store" -x "__MACOSX")

  local w_ent_xml="$WORK_DIR/worker${idx}_ent_verify.xml"
  run_ldid -e "$w_app/$w_exe" > "$w_ent_xml"
  python3 - <<'PY' "$w_app/Info.plist" "$w_ent_xml" "$TEAM_ID" "$w_bundle" "$w_scheme" "$APP_GROUP_ALTSTORE" "$APP_GROUP_SIDESTORE" "$HOST_UUID" "$w_uuid"
import plistlib, sys

info_path, ent_path, team_id, w_bundle, w_scheme, grp_alt, grp_side, host_uuid, w_uuid = sys.argv[1:10]
assert w_uuid != host_uuid, "Worker UUID matches Host UUID!"

with open(info_path, "rb") as f:
    info = plistlib.load(f)
assert info["CFBundleIdentifier"] == w_bundle
assert info["LCWorkerRole"] is True
assert info["CFBundleURLTypes"][0]["CFBundleURLSchemes"][0] == w_scheme

raw = open(ent_path, "r", encoding="utf-8").read()
assert "$(" not in raw, "Unexpanded placeholder in Worker entitlements"
with open(ent_path, "rb") as f:
    ent = plistlib.load(f)
assert ent["application-identifier"] == f"{team_id}.{w_bundle}"
assert ent["com.apple.developer.team-identifier"] == team_id
assert "com.apple.private.security.no-sandbox" not in ent
assert "com.apple.private.security.no-container" not in ent
assert set(ent["com.apple.security.application-groups"]) == {grp_alt, grp_side}
expected_kag = [f"{team_id}.com.kdt.livecontainer.shared"] + [f"{team_id}.com.kdt.livecontainer.shared.{i}" for i in range(1, 128)]
assert ent["keychain-access-groups"] == expected_kag, f"Worker keychain count={len(ent['keychain-access-groups'])}"
PY
  echo "Worker${idx} verified: bundle=$w_bundle scheme=$w_scheme team=$TEAM_ID groups=128 uuid=$w_uuid"
}

build_worker 2
if [[ "$WORKER_COUNT" == "2" ]]; then
  build_worker 3
fi

echo "=== Done ==="
ls -lh "$OUT_DIR"/WOS-LC-*-"${TEAM_ID}".tipa
