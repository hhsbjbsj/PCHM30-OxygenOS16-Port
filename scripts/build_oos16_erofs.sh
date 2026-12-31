#!/usr/bin/env bash
# Build a single-partition EROFS OxygenOS 16 (Android 16, SDK 36) system image for OPPO A11x (PCHM30 / SM6125)
# Donor: OnePlus 12 Global/NA OxygenOS 16.0.3.500(EX01) (CPH2583_16.0.3.500)
# Fits inside stock /dev/block/sda7 (5,473,566,720 bytes = 5.10 GiB) WITHOUT repartitioning.
# Reuses frozen Android 11 /vendor and /odm untouched.
set -Eeuo pipefail

DONOR_URL="${1:?usage: build_oos16_erofs.sh <donor_ota_url> <assets_dir> <vndk_apex> <out_dir>}"
ASSETS_DIR="$(realpath "${2:?assets_dir}")"
VNDK_APEX="$(realpath "${3:?vndk_apex}")"
OUT_DIR="$(realpath -m "${4:?out_dir}")"
mkdir -p "$OUT_DIR"

MAX_SYSTEM_BYTES=5473566720   # Exact /dev/block/sda7 size on PCHM30 (5,220 MiB)
WORK="${WORK_DIR:-/tmp/oos16-work}"
rm -rf "$WORK"
mkdir -p "$WORK/donor_imgs" "$WORK/extracted" "$WORK/merged"

echo "===== 1. DOWNLOADING DONOR OXYGENOS 16 FULL OTA ====="
echo "Donor URL: $DONOR_URL"
if [ -n "${DONOR_LOCAL_ZIP:-}" ] && [ -f "$DONOR_LOCAL_ZIP" ]; then
  echo "  Using cached local donor zip: $DONOR_LOCAL_ZIP ($(ls -lh "$DONOR_LOCAL_ZIP" | awk '{print $5}'))"
  ln -sf "$DONOR_LOCAL_ZIP" "$WORK/donor.zip"
else
  RESOLVED_URL="$DONOR_URL"
  if echo "$DONOR_URL" | grep -q "downloadCheck"; then
    LOC="$(curl -fsSI -H 'userid: oplus-ota|' -A 'okhttp/4.9.3' "$DONOR_URL" | awk 'BEGIN{IGNORECASE=1} /^location:/{sub(/^[^:]+:[[:space:]]*/, ""); sub(/\r$/, ""); print; exit}')"
    if [ -n "$LOC" ]; then
      RESOLVED_URL="$LOC"
      echo "  Resolved CDN URL: ${RESOLVED_URL:0:120}..."
    fi
  fi

  aria2c -x 16 -s 16 -k 1M --file-allocation=none --console-log-level=warn \
    --header="User-Agent: okhttp/4.9.3" \
    -d "$WORK" -o donor.zip "$RESOLVED_URL" \
    || curl -fSL --retry 3 -A "okhttp/4.9.3" -o "$WORK/donor.zip" "$RESOLVED_URL"
fi
ls -lhL "$WORK/donor.zip"

echo "===== 2. EXTRACTING PAYLOAD.BIN (SYSTEM + OPLUS MY_* PARTITIONS) ====="
unzip -o -j "$WORK/donor.zip" payload.bin -d "$WORK"
[ -L "$WORK/donor.zip" ] && rm -f "$WORK/donor.zip" || rm -f "$WORK/donor.zip"
ls -lh "$WORK/payload.bin"

WANT_PARTS="system,system_ext,product,my_product,my_stock,my_heytap,my_region,my_carrier,my_engineering,my_bigball,my_manifest,my_company,my_preload"
AVAILABLE_PARTS="$(payload-dumper-go -l "$WORK/payload.bin" 2>&1 || true)"
echo "=== Payload partitions list ==="
echo "$AVAILABLE_PARTS"

EXTRACT_LIST=""
IFS=',' read -ra CANDIDATES <<< "$WANT_PARTS"
for p in "${CANDIDATES[@]}"; do
  if echo "$AVAILABLE_PARTS" | grep -qE "(^|[[:space:]])${p}([[:space:]]|\(|$)"; then
    EXTRACT_LIST="${EXTRACT_LIST:+${EXTRACT_LIST},}${p}"
  fi
done
echo "Extracting partitions: $EXTRACT_LIST"
payload-dumper-go -p "$EXTRACT_LIST" -o "$WORK/donor_imgs" "$WORK/payload.bin"
rm -f "$WORK/payload.bin"
ls -lh "$WORK/donor_imgs"

echo "===== 3. EXTRACTING EACH PARTITION IMAGE (EROFS / EXT4) ====="
extract_img() {
  local img="$1"
  local dest="$2"
  mkdir -p "$dest"
  local ftype
  ftype="$(file -b "$img" || true)"
  echo "  Extracting $(basename "$img") [$ftype] -> $dest"
  if echo "$ftype" | grep -qi "Android sparse"; then
    simg2img "$img" "${img}.raw"
    mv -f "${img}.raw" "$img"
    ftype="$(file -b "$img" || true)"
  fi
  mkdir -p "$WORK/mnt_tmp"
  if echo "$ftype" | grep -qi "EROFS"; then
    if mount -t erofs -o ro,loop "$img" "$WORK/mnt_tmp" 2>/dev/null; then
      cp -a "$WORK/mnt_tmp/." "$dest/"
      umount "$WORK/mnt_tmp"
    else
      fsck.erofs --extract="$dest" "$img" >/dev/null
    fi
  else
    mount -o ro,loop "$img" "$WORK/mnt_tmp"
    cp -a "$WORK/mnt_tmp/." "$dest/"
    umount "$WORK/mnt_tmp"
  fi
}

extract_img "$WORK/donor_imgs/system.img" "$WORK/merged"
rm -f "$WORK/donor_imgs/system.img"

for img in "$WORK/donor_imgs"/*.img; do
  [ -f "$img" ] || continue
  name="$(basename "$img" .img)"
  extract_img "$img" "$WORK/extracted/$name"
  rm -f "$img"
done

echo "=== Pre-debloat extracted sizes ==="
du -sh "$WORK/merged" "$WORK/extracted"/* | tee "$OUT_DIR/sizes-before-debloat.txt"

echo "===== 4. MERGING PARTITIONS INTO SINGLE SAR ROOT ====="
for name in system_ext product my_product my_stock my_heytap my_region my_carrier my_engineering my_bigball my_manifest my_company my_preload; do
  src="$WORK/extracted/$name"
  [ -d "$src" ] || continue
  target="$WORK/merged/$name"
  if [ -L "$target" ]; then
    link_dest="$(readlink "$target")"
    link_dest="${link_dest#/}"
    real_target="$WORK/merged/$link_dest"
    mkdir -p "$real_target"
    cp -a "$src/." "$real_target/"
    echo "  Merged $name -> $real_target (via symlink /$name -> /$link_dest)"
  else
    mkdir -p "$target"
    cp -a "$src/." "$target/"
    echo "  Merged $name -> $target"
  fi
  rm -rf "$src"
done

mkdir -p "$WORK/merged/vendor" "$WORK/merged/odm" "$WORK/merged/my_preload" "$WORK/merged/my_company"

SYS_DIR="$WORK/merged/system"
if [ -L "$WORK/merged/system_ext" ]; then
  SYSEXT_DIR="$WORK/merged/$(readlink "$WORK/merged/system_ext" | sed 's|^/||')"
else
  SYSEXT_DIR="$WORK/merged/system_ext"
fi
if [ -L "$WORK/merged/product" ]; then
  PROD_DIR="$WORK/merged/$(readlink "$WORK/merged/product" | sed 's|^/||')"
else
  PROD_DIR="$WORK/merged/product"
fi

echo "=== Detected Android / OxygenOS 16 Donor Metadata ==="
grep -E 'ro\.build\.version\.(release|sdk|oplusrom)|ro\.build\.display\.id|regionmark|pipeline\.region' \
  "$SYS_DIR/build.prop" "$WORK/merged/my_manifest/build.prop" "$WORK/merged/my_product/build.prop" "$WORK/merged/my_region/build.prop" 2>/dev/null | head -n 40 || true

echo "=== Donor SELinux mappings ==="
ls -la "$SYS_DIR/etc/selinux/mapping/" "$SYSEXT_DIR/etc/selinux/mapping/" "$PROD_DIR/etc/selinux/mapping/" 2>/dev/null || true

echo "===== 5. DEBLOATING OXYGENOS 16 FOR PCHM30 (LIGHTWEIGHT & <= 5.10 GiB sda7) ====="
# Keep essential OxygenOS utilities in del-app while removing third-party bloat
while IFS= read -r -d '' ddir; do
  for appdir in "$ddir"/*; do
    [ -e "$appdir" ] || continue
    bname="$(basename "$appdir")"
    case "$bname" in
      *FileManager*|*MyFiles*|*Clock*|*AlarmClock*|*Calculator*|*Note*|*Weather*|*Calendar*|*PhoneManager*|*OShare*|*Compass*|*Recorder*)
        echo "  [KEEP del-app utility] $appdir"
        ;;
      *)
        echo "  [TRIM del-app] $appdir"
        rm -rf "$appdir"
        ;;
    esac
  done
done < <(find "$WORK/merged" -maxdepth 4 -type d -name "del-app" -print0 2>/dev/null || true)
find "$WORK/merged" -maxdepth 4 -type d -name "preload" -print -exec rm -rf {} + 2>/dev/null || true
rm -rf "$WORK/merged/my_preload/app"/* "$WORK/merged/my_preload/priv-app"/* "$WORK/merged/my_preload/del-app"/* 2>/dev/null || true

# Remove donor audio_policy_configuration*.xml in /my_* so audioserver loads PCHM30 /vendor/etc/audio_policy_configuration.xml
find "$WORK/merged"/my_* -maxdepth 3 -type f -name "audio_policy_configuration*.xml" -print -delete 2>/dev/null || true
rm -rf "$PROD_DIR/etc/auto-install"* "$WORK/merged/product/etc/auto-install"* 2>/dev/null || true
rm -rf "$WORK/merged"/verity_key "$SYS_DIR"/verity_key "$PROD_DIR"/verity_key 2>/dev/null || true
rm -rf "$WORK/merged"/recovery-from-boot.p "$SYS_DIR"/recovery-from-boot.p "$PROD_DIR"/recovery-from-boot.p 2>/dev/null || true

# Remove flagship-only display/game/fusionlight profiles incompatible with SM6125 LCD
rm -rf "$WORK/merged"/my_product/etc/extension/sys_game_manager_config.json \
       "$WORK/merged"/my_product/etc/extension/sys_graphic_enhancement_config.json \
       "$WORK/merged"/my_product/etc/fusionlight_profile/* 2>/dev/null || true

# Remove huge offline flagship AI/LLM/NPU/camera models (>30MB) & demo media (never touch apex/ or framework/)
for mdir in "$WORK/merged"/my_* "$PROD_DIR"; do
  [ -d "$mdir" ] || continue
  find "$mdir" -type f -size +30M \
    \( -name '*.bin' -o -name '*.gguf' -o -name '*.onnx' -o -name '*.mnn' -o -name '*.tflite' \
       -o -name '*.dlc' -o -name '*.model' -o -name '*.mp4' -o -name '*.hevc' -o -name '*.tar' -o -name '*.zip' \) \
    ! -path '*/bootanimation*' ! -path '*/apex/*' \
    -print -delete 2>/dev/null || true
done

# Trim heavy optional Google preinstalls (user can install anytime via Play Store), Google SetupWizard & OplusBootReg
# (OplusBootReg in EX01/US expects Google SetupWizard after Wi-Fi setup; removing both + auto-provisioning in
# pchm30-firstboot-oobe.sh boots clean-wiped devices straight into OxygenOS 16 Launcher desktop with full Quick Settings!)
# PRESERVE: GmsCore (GMS), Phonesky (Play Store), ConfigUpdater, LatinImeGoogle (Gboard),
#           GoogleDialer, Messages, GoogleContacts, CalendarGoogle, GoogleFiles, WebViewGoogle64, TrichromeLibrary64, Chrome64!
rm -rf "$WORK/merged/my_product/etc/aisubsystem" \
       "$WORK/merged/my_product/non_overlay/priv-app/SetupWizard" \
       "$WORK/merged/my_stock/priv-app/OplusBootReg" \
       "$WORK/merged/my_product/priv-app/HotwordEnrollment"* 2>/dev/null || true

for gpat in "YouTube" "YouTubeMusic*" "Music2" "Maps" "Meet" "Videos" "Drive" "Docs" "Sheets" "Slides" \
            "Gmail2" "Velvet" "GoogleVelvet*" "Photos" "GoogleTTS" "SpeechServicesByGoogle" "TalkBack" "SwitchAccess" \
            "AndroidAutoStub*" "Wellbeing*" "DigitalWellbeing*" "AiCore*" "PrivateComputeServices*" \
            "AndroidSystemIntelligence*" "CrossDeviceServicesStub*" "EuiccGoogle" "FamilyLinkParentalControls" \
            "GPay*" "GoogleAssistantShell" "GoogleLens" "GoogleLocationHistory" "clouddpc" \
            "DeviceHealthServices" "Turbo" "SetupWizard*" "GoogleRestore*" "AndroidMigrate*" \
            "GoogleOneTimeInitializer" "GooglePartnerSetup*" "PartnerSetup*" "PlayAutoInstallConfig*" \
            "GoogleFeedback" "SafetyHub*" "PersonalSafety*" "SOSHelper" "SearchSelector" \
            "Bard*" "Gemini*" "GoogleOne*" "PlayGames*" "Books*" "Newsstand*" "Podcasts*"; do
  find "$PROD_DIR/app" "$PROD_DIR/priv-app" "$SYSEXT_DIR/app" "$SYSEXT_DIR/priv-app" \
       "$SYS_DIR/app" "$SYS_DIR/priv-app" \
       "$WORK/merged/my_product/app" "$WORK/merged/my_product/priv-app" \
       "$WORK/merged/my_product/non_overlay/app" "$WORK/merged/my_product/non_overlay/priv-app" \
       "$WORK/merged/my_bigball/app" "$WORK/merged/my_bigball/priv-app" \
       -maxdepth 2 -type d -iname "$gpat" -print -exec rm -rf {} + 2>/dev/null || true
done

# Trim OEM/third-party bloat, flagship AI agents, OLED/IR/Car/Fold modules (keep OxygenOS core apps & Gallery!)
for pat in "*Facebook*" "*Instagram*" "*Netflix*" "*Amazon*" "*Spotify*" "*LinkedIn*" "*Booking*" "*TikTok*" "*Agoda*" "*WPS*" \
           "*KeKeMarket*" "*HeyTapMarket*" "*GameCenter*" "*GameSpace*" "*OplusGames*" "*Games*" \
           "*KeKePay*" "*Wallet*" "*FinShell*" "*Breeno*" "*SpeechAssist*" "*GlobalSearch*" \
           "*OplusStore*" "*OnePlusStore*" "*HeyTapCloud*" "*OCloud*" "*ORoaming*" \
           "*HeartRateDetect*" "*ChildrenSpace*" "*SmartDrive*" "*CarLink*" "*OplusCast*" \
           "AIUnit" "*AIGC*" "*LLM*" "*OplusAI*" "*AIMemory*" "*AISearch*" "*VoiceTranslation*" "*Translate*" \
           "Instant" "Portrait" "LinktoWindows" "AONService" "Aod" "RemoteControl" "*IRRemote*" "OCar" \
           "*Health*" "*OplusRead*" "*HeyTapRead*" "*QuickDeviceConnect*" "*OplusDocVault*" \
           "*OppoCommunity*" "*OnePlusCommunity*" "*Community*" "*OplusTravel*" "*ClonePhone*" "*ZenSpace*" "*ZenMode*" \
           "*SmartHome*" "*HeyTapHome*" "*OplusMember*" "*OplusMall*" "*LiveWallpaper*" "*WallpaperVideo*" \
           "NewCallSdk" "Pictorial" "UMS" "MSPService" "dmp" "OPSynergy" "ColorDirectService" \
           "SceneService" "AccessoryFramework" "StdSP" "AssistantScreen"; do
  find "$WORK/merged"/my_stock/app "$WORK/merged"/my_stock/priv-app \
       "$WORK/merged"/my_heytap/app "$WORK/merged"/my_heytap/priv-app \
       "$WORK/merged"/my_bigball/app "$WORK/merged"/my_bigball/priv-app \
       "$WORK/merged"/my_product/app "$WORK/merged"/my_product/priv-app \
       "$WORK/merged"/my_region/app "$WORK/merged"/my_region/priv-app \
       "$WORK/merged"/my_carrier/app "$WORK/merged"/my_carrier/priv-app \
       "$PROD_DIR/app" "$PROD_DIR/priv-app" \
       -maxdepth 2 -type d -iname "$pat" -print -exec rm -rf {} + 2>/dev/null || true
done

# Replace donor OplusCamera (requires OnePlus 12 odm libs) with verified GrapheneOS Camera
rm -rf "$WORK/merged/my_product/app/OplusCamera" "$WORK/merged/my_product/priv-app/OplusCamera" \
       "$WORK/merged/my_stock/app/OplusCamera" "$WORK/merged/my_stock/priv-app/OplusCamera" 2>/dev/null || true

echo "=== Top 25 largest app/data dirs after OxygenOS 16 debloat ==="
du -sm "$WORK/merged"/my_*/app/* "$WORK/merged"/my_*/priv-app/* "$WORK/merged"/my_*/etc/* \
       "$SYSEXT_DIR"/app/* "$SYSEXT_DIR"/priv-app/* "$PROD_DIR"/app/* "$PROD_DIR"/priv-app/* 2>/dev/null \
  | sort -nr | head -n 25 || true

# Hard gate: ensure Gboard / LatinIME or system IME was NOT removed!
if ! find "$PROD_DIR/app" "$PROD_DIR/priv-app" "$SYS_DIR/app" "$WORK/merged"/my_*/app "$WORK/merged"/my_*/priv-app \
     -maxdepth 2 -type d \( -iname '*LatinIME*' -o -iname '*Gboard*' -o -iname '*Input*' \) 2>/dev/null | grep -q .; then
  echo "[FATAL] No preinstalled keyboard (Gboard/LatinIME/Input) found after debloat!"
  exit 1
fi
echo "  [PASS] Preserved system input method (Gboard/IME)"

echo "===== 6. INJECTING PCHM30 ANDROID 16 + ANDROID 11 VENDOR COMPATIBILITY LAYER ====="
mkdir -p "$SYSEXT_DIR/apex" "$SYSEXT_DIR/etc/init" "$SYSEXT_DIR/bin/hw" "$SYSEXT_DIR/etc/pchm30" \
         "$SYSEXT_DIR/lib64" "$SYSEXT_DIR/etc/vintf/manifest" "$SYSEXT_DIR/etc/selinux/mapping" \
         "$PROD_DIR/etc/selinux/mapping" \
         "$SYS_DIR/etc/init" "$SYS_DIR/etc/selinux/mapping" "$SYS_DIR/etc/vintf"

# 6.1 VNDK 30 APEX (critical for Android 11 frozen vendor!)
# Patch AndroidManifest.xml minSdkVersion (37 from A17 Miku -> 30 for ColorOS 15 SDK 35),
# preserve apex_payload.img byte-for-byte with 4096-byte page alignment, and re-sign with apksigner.
echo "=== Patching com.android.vndk.v30.apex minSdkVersion (37 -> 30) & re-signing ==="
aapt dump xmltree "$VNDK_APEX" AndroidManifest.xml | grep -iE 'sdk|version|package' || true
APEX_WORK="$WORK/vndk30_repack"
rm -rf "$APEX_WORK"
mkdir -p "$APEX_WORK"

python3 - "$VNDK_APEX" "$APEX_WORK/unsigned.apex" "$APEX_WORK/orig_hashes.json" <<'PY'
import sys, struct, zipfile, hashlib, json

src_apex, dst_apex, hash_out = sys.argv[1], sys.argv[2], sys.argv[3]

def patch_axml(data: bytes) -> tuple[bytes, list[str]]:
    buf = bytearray(data)
    changes = []
    if len(buf) < 8 or struct.unpack_from("<H", buf, 0)[0] != 0x0003:
        raise SystemExit("[FATAL] AndroidManifest.xml is not valid binary AXML")
    total_size = struct.unpack_from("<I", buf, 4)[0]
    pos = 8
    res_ids = []
    while pos + 8 <= total_size:
        ctype, hdr_sz, csize = struct.unpack_from("<HHI", buf, pos)
        if csize < 8:
            break
        if ctype == 0x0180:  # RES_XML_RESOURCE_MAP_TYPE
            count = (csize - hdr_sz) // 4
            res_ids = list(struct.unpack_from(f"<{count}I", buf, pos + hdr_sz))
        elif ctype == 0x0102:  # RES_XML_START_ELEMENT_TYPE
            attr_start, attr_size, attr_count = struct.unpack_from("<HHH", buf, pos + hdr_sz + 8)
            base = pos + hdr_sz + attr_start
            for i in range(attr_count):
                off = base + i * attr_size
                name_idx = struct.unpack_from("<I", buf, off + 4)[0]
                data_type = buf[off + 15]
                data_val = struct.unpack_from("<I", buf, off + 16)[0]
                rid = res_ids[name_idx] if name_idx < len(res_ids) else 0
                if data_type == 0x10:  # TYPE_INT_DEC
                    if rid == 0x0101020c and data_val > 30:  # android:minSdkVersion
                        struct.pack_into("<I", buf, off + 16, 30)
                        changes.append(f"minSdkVersion:{data_val}->30")
                    elif rid == 0x01010270 and data_val > 30:  # android:targetSdkVersion
                        struct.pack_into("<I", buf, off + 16, 30)
                        changes.append(f"targetSdkVersion:{data_val}->30")
                    elif rid == 0x01010572 and data_val > 36:  # android:compileSdkVersion
                        struct.pack_into("<I", buf, off + 16, 36)
                        changes.append(f"compileSdkVersion:{data_val}->36")
                    elif data_val == 37:  # e.g. platformBuildVersionCode=37
                        struct.pack_into("<I", buf, off + 16, 36)
                        changes.append(f"attr(rid={hex(rid)}):37->36")
        pos += csize
    return bytes(buf), changes

orig_hashes = {}
with zipfile.ZipFile(src_apex, "r") as zin, zipfile.ZipFile(dst_apex, "w") as zout:
    for info in zin.infolist():
        if info.filename.startswith("META-INF/"):
            continue
        raw = zin.read(info.filename)
        if info.filename in ("apex_payload.img", "apex_pubkey"):
            orig_hashes[info.filename] = hashlib.sha256(raw).hexdigest()
        if info.filename == "AndroidManifest.xml":
            raw, changes = patch_axml(raw)
            print("  Patched AndroidManifest.xml:", ", ".join(changes))
            assert any(c.startswith("minSdkVersion:") for c in changes), "[FATAL] minSdkVersion not patched!"
        # Preserve compression (apex_payload.img MUST stay ZIP_STORED)
        zi = zipfile.ZipInfo(info.filename, date_time=info.date_time)
        zi.compress_type = zipfile.ZIP_STORED if info.filename in ("apex_payload.img", "apex_pubkey", "apex_manifest.pb", "apex_build_info.pb") else info.compress_type
        zi.external_attr = info.external_attr
        zout.writestr(zi, raw)

with open(hash_out, "w") as f:
    json.dump(orig_hashes, f)
PY

zipalign -f 4096 "$APEX_WORK/unsigned.apex" "$APEX_WORK/aligned.apex"
keytool -genkeypair -v \
  -keystore "$APEX_WORK/vndk30.jks" \
  -storepass android -keypass android \
  -alias vndk30 -keyalg RSA -keysize 2048 -validity 10000 \
  -dname "CN=PCHM30 OxygenOS16 Port, OU=VNDK30, O=Android, C=US" >/dev/null 2>&1

apksigner sign \
  --ks "$APEX_WORK/vndk30.jks" \
  --ks-pass pass:android --key-pass pass:android --ks-key-alias vndk30 \
  --v1-signing-enabled true --v2-signing-enabled true --v3-signing-enabled true --v4-signing-enabled false \
  --out "$SYSEXT_DIR/apex/com.android.vndk.v30.apex" \
  "$APEX_WORK/aligned.apex"
rm -f "$SYSEXT_DIR/apex/com.android.vndk.v30.apex.idsig"
[ ! -f "$SYSEXT_DIR/apex/com.android.vndk.v30.apex.idsig" ]
chmod 0644 "$SYSEXT_DIR/apex/com.android.vndk.v30.apex"

# Hard self-verification gates on final signed com.android.vndk.v30.apex
apksigner verify --verbose "$SYSEXT_DIR/apex/com.android.vndk.v30.apex"
aapt dump xmltree "$SYSEXT_DIR/apex/com.android.vndk.v30.apex" AndroidManifest.xml | grep -iE 'sdk|version|package' | tee "$APEX_WORK/manifest_after.txt"
grep -q 'minSdkVersion.*0x1e' "$APEX_WORK/manifest_after.txt"
! grep -Eq '(minSdkVersion|targetSdkVersion|compileSdkVersion).*0x25([^0-9a-fA-F]|$)' "$APEX_WORK/manifest_after.txt"
python3 - "$SYSEXT_DIR/apex/com.android.vndk.v30.apex" "$APEX_WORK/orig_hashes.json" <<'PY'
import sys, struct, zipfile, hashlib, json
apex_path, hash_path = sys.argv[1], sys.argv[2]
expected = json.load(open(hash_path))
with zipfile.ZipFile(apex_path, "r") as zf, open(apex_path, "rb") as raw_f:
    info = zf.getinfo("apex_payload.img")
    assert info.compress_type == zipfile.ZIP_STORED, f"apex_payload.img is not STORED: {info.compress_type}"
    raw_f.seek(info.header_offset)
    sig, _, _, _, _, _, _, _, _, fname_len, extra_len = struct.unpack("<IHHHHHIIIHH", raw_f.read(30))
    assert sig == 0x04034b50
    data_offset = info.header_offset + 30 + fname_len + extra_len
    print(f"  [GATE] apex_payload.img offset={data_offset} (mod 4096 = {data_offset % 4096}), size={info.file_size}")
    assert data_offset % 4096 == 0, f"apex_payload.img NOT 4096-aligned! offset={data_offset}"
    for k, h in expected.items():
        actual = hashlib.sha256(zf.read(k)).hexdigest()
        assert actual == h, f"{k} SHA256 changed!"
print("  [PASS] com.android.vndk.v30.apex patched (minSdk=30), 4KB-aligned, payload untouched, apksigner verified!")
PY
rm -rf "$APEX_WORK"

# 6.2 Complete 4-partition SELinux 30.0 mapping for Android 16 (preserve donor's 30.0.cil if valid!)
echo "=== Installing / verifying SELinux 30.0 mapping across system, system_ext, product ==="
install_cil_if_missing() {
  local src="$1"
  local dst="$2"
  if [ -s "$dst" ] && grep -Eq '^\((type|typeattribute|typeattributeset|expandtypeattribute|roletype|allow|neverallow)[[:space:]]' "$dst"; then
    echo "  Donor already ships valid $(basename "$dst") at $dst"
  elif [ -f "$src" ]; then
    mkdir -p "$(dirname "$dst")"
    cp -f "$src" "$dst"
    chmod 0644 "$dst"
    echo "  [PASS] Installed SELinux 30.0 mapping fallback: $dst"
  fi
}
install_cil_if_missing "$ASSETS_DIR/selinux/android17/system/30.0.cil" "$SYS_DIR/etc/selinux/mapping/30.0.cil"
install_cil_if_missing "$ASSETS_DIR/selinux/android17/system/30.0.compat.cil" "$SYS_DIR/etc/selinux/mapping/30.0.compat.cil"
install_cil_if_missing "$ASSETS_DIR/selinux/android17/system_ext/30.0.cil" "$SYSEXT_DIR/etc/selinux/mapping/30.0.cil"
install_cil_if_missing "$ASSETS_DIR/selinux/android17/product/30.0.cil" "$PROD_DIR/etc/selinux/mapping/30.0.cil"

# Ensure /dev/ion and /vendor/overlay SELinux contexts exist in plat_file_contexts
PLAT_FC="$SYS_DIR/etc/selinux/plat_file_contexts"
if [ -f "$PLAT_FC" ]; then
  grep -Eq '^/dev/ion[[:space:]]' "$PLAT_FC" || printf '\n/dev/ion u:object_r:ion_device:s0\n' >> "$PLAT_FC"
  grep -Fq '/vendor/overlay(/.*)?' "$PLAT_FC" || printf '/vendor/overlay(/.*)? u:object_r:vendor_overlay_file:s0\n' >> "$PLAT_FC"
  echo "  [PASS] Verified /dev/ion & /vendor/overlay labels in plat_file_contexts"
fi

# 6.3 Android 17 VINTF FCM 5 + kernel 4.14.117 + sepolicy 30.0 + vendor-ndk 30 + PCHM30 vendor HALs
echo "=== Patching Android 17 VINTF (FCM 5 + kernel 4.14 + sepolicy 30.0 + vendor-ndk 30) ==="
FCM5_DST="$SYS_DIR/etc/vintf/compatibility_matrix.5.xml"
if [ ! -f "$FCM5_DST" ]; then
  cp -f "$ASSETS_DIR/vintf/compatibility_matrix.5.xml" "$FCM5_DST"
  chmod 0644 "$FCM5_DST"
  echo "  [PASS] Installed compatibility_matrix.5.xml (FCM 5 with 4.14.117 kernel support)"
else
  if ! grep -Fq '<kernel version="4.14.117" level="5"/>' "$FCM5_DST"; then
    python3 - "$FCM5_DST" <<'PY_FCM5'
import pathlib, re, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
s, n = re.subn(
    r'(<compatibility-matrix[^>]*level="5"[^>]*>)',
    r'\1\n    <kernel version="4.14.117" level="5"/>',
    s,
    count=1,
)
assert n == 1, f"Failed to inject kernel 4.14.117 into {p}"
p.write_text(s, encoding="utf-8")
PY_FCM5
  fi
  echo "  [PASS] Donor compatibility_matrix.5.xml verified with 4.14.117 kernel entry"
fi
grep -Fq '<kernel version="4.14.117" level="5"/>' "$FCM5_DST"

# Merge PCHM30 vendor HALs + ensure sepolicy-version 30.0 in compatibility_matrix.device.xml
python3 - "$SYS_DIR/etc/vintf/compatibility_matrix.device.xml" "$ASSETS_DIR/vintf/compatibility_matrix.device.xml" <<'PY'
import sys, xml.etree.ElementTree as ET
from pathlib import Path

donor_path = Path(sys.argv[1])
pchm_path = Path(sys.argv[2])

if not donor_path.exists():
    donor_path.write_bytes(pchm_path.read_bytes())
    print("  Installed PCHM30 compatibility_matrix.device.xml directly")
else:
    d_tree = ET.parse(donor_path)
    p_tree = ET.parse(pchm_path)
    d_root = d_tree.getroot()
    p_root = p_tree.getroot()
    existing = set()
    for hal in d_root.findall("hal"):
        name_el = hal.find("name")
        if name_el is not None and name_el.text:
            existing.add(name_el.text.strip())
    added = 0
    for hal in p_root.findall("hal"):
        name_el = hal.find("name")
        if name_el is not None and name_el.text and name_el.text.strip() not in existing:
            d_root.append(hal)
            existing.add(name_el.text.strip())
            added += 1
    # Ensure sepolicy-version 30.0 is present
    sepol = d_root.find("sepolicy")
    if sepol is not None:
        vers = [el.text.strip() for el in sepol.findall("sepolicy-version") if el.text]
        if "30.0" not in vers:
            el = ET.Element("sepolicy-version")
            el.text = "30.0"
            sepol.insert(1, el)
            print("  [PASS] Added <sepolicy-version>30.0</sepolicy-version> to compatibility_matrix.device.xml")
    d_tree.write(donor_path, encoding="utf-8", xml_declaration=True)
    print(f"  [PASS] Merged {added} PCHM30 HAL entries into donor compatibility_matrix.device.xml")
PY

# Ensure system_ext/etc/vintf/manifest.xml advertises <vendor-ndk><version>30</version></vendor-ndk>
SYSEXT_MANIFEST="$SYSEXT_DIR/etc/vintf/manifest.xml"
if [ -f "$SYSEXT_MANIFEST" ]; then
  python3 - "$SYSEXT_MANIFEST" <<'PY'
import sys, xml.etree.ElementTree as ET
from pathlib import Path

mp = Path(sys.argv[1])
tree = ET.parse(mp)
root = tree.getroot()
found = False
for vndk in root.findall("vendor-ndk"):
    ver = vndk.find("version")
    if ver is not None and ver.text and ver.text.strip() == "30":
        found = True
        break
if not found:
    vndk_el = ET.Element("vendor-ndk")
    ver_el = ET.SubElement(vndk_el, "version")
    ver_el.text = "30"
    root.append(vndk_el)
    tree.write(mp, encoding="utf-8", xml_declaration=True)
    print("  [PASS] Added <vendor-ndk><version>30</version></vendor-ndk> to system_ext/etc/vintf/manifest.xml")
else:
    print("  system_ext/etc/vintf/manifest.xml already declares vendor-ndk 30")
PY
fi

# 6.4 CRITICAL Android 17 on Android 11 vendor fix: /system/etc/ueventd.rc -> import /vendor/ueventd.rc!
# Android 17 ueventd only loads /system/etc/ueventd.rc and /vendor/etc/ueventd.rc; PCHM30 frozen vendor has /vendor/ueventd.rc!
echo "=== Patching /system/etc/ueventd.rc to import legacy /vendor/ueventd.rc & /odm/ueventd.rc ==="
UEVENTD_RC="$SYS_DIR/etc/ueventd.rc"
if [ ! -f "$UEVENTD_RC" ]; then
  echo "[FATAL] Missing $UEVENTD_RC!"
  exit 1
fi
for imp in "/vendor/ueventd.rc" "/odm/ueventd.rc"; do
  if ! grep -Eq "^[[:space:]]*import[[:space:]]+${imp}[[:space:]]*$" "$UEVENTD_RC"; then
    printf '\n# PCHM30 frozen Android 11 vendor legacy uevent rules\nimport %s\n' "$imp" >> "$UEVENTD_RC"
    echo "  [PASS] Added 'import $imp' to /system/etc/ueventd.rc"
  fi
done
grep -Eq '^import /vendor/ueventd\.rc$' "$UEVENTD_RC"

# 6.5 CRITICAL Android 17 on Linux 4.14 fix: strip cpuset_v2_mode from cgroups.json & disarm netbpfload reboot_on_failure
echo "=== Patching Android 17 cgroups.json (cpuset_v2_mode) & netbpfload*.rc bring-up safety ==="
for cg in "$SYS_DIR/etc/cgroups.json" "$SYSEXT_DIR/etc/cgroups.json"; do
  if [ -f "$cg" ] && grep -q "cpuset_v2_mode" "$cg"; then
    python3 - "$cg" <<'PY'
import sys, re
from pathlib import Path
p = Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
s2 = re.sub(r',?\s*"cpuset_v2_mode"\s*,?', lambda m: ',' if (m.group(0).startswith(',') and m.group(0).endswith(',')) else '', s)
s2 = s2.replace("cpuset_v2_mode,", "").replace(",cpuset_v2_mode", "").replace("cpuset_v2_mode", "")
p.write_text(s2, encoding="utf-8")
print(f"  [PASS] Stripped cpuset_v2_mode from {p}")
PY
  fi
done

for nbrc in "$SYS_DIR/etc/init"/netbpfload*.rc "$SYSEXT_DIR/etc/init"/netbpfload*.rc; do
  if [ -f "$nbrc" ] && grep -q "reboot_on_failure" "$nbrc"; then
    sed -i 's/^\([[:space:]]*reboot_on_failure\)/# [PCHM30-A17-BRINGUP] \1/g' "$nbrc"
    echo "  [PASS] Commented out reboot_on_failure in $(basename "$nbrc")"
  fi
done

# 6.6 Disable incompatible Android 16/17 AIDL GNSS client loc_sys_service (PCHM30 vendor uses HIDL gnss@2.1 / ILocHidlGnss)
#     and crashing minidumpreader (service readdump)
LOC_RC="$SYSEXT_DIR/etc/init/loc_sys_service.rc"
if [ -f "$LOC_RC" ]; then
  python3 - "$LOC_RC" <<'PY'
import sys
from pathlib import Path
p = Path(sys.argv[1])
lines = p.read_text(encoding="utf-8", errors="replace").splitlines()
out = []
in_svc = False
have_disabled = False
for l in lines:
    s = l.strip()
    if s.startswith("service loc_sys_service "):
        in_svc = True
        out.append(l)
        continue
    if in_svc and s == "disabled":
        have_disabled = True
        out.append(l)
        continue
    if in_svc and s.startswith("class "):
        out.append(l)
        if not have_disabled:
            out.append("    disabled")
            have_disabled = True
        continue
    if s == "on early-boot" or s == "start loc_sys_service":
        out.append("# [PCHM30-A17-DISABLED] " + l)
        continue
    out.append(l)
p.write_text("\n".join(out) + "\n", encoding="utf-8")
print("  [PASS] Disabled AIDL loc_sys_service in system_ext/etc/init/loc_sys_service.rc")
PY
fi

DBG_RC="$SYSEXT_DIR/etc/init/init.oplus.debug.rc"
if [ -f "$DBG_RC" ]; then
  python3 - "$DBG_RC" <<'PY'
import sys
from pathlib import Path
p = Path(sys.argv[1])
lines = p.read_text(encoding="utf-8", errors="replace").splitlines()
out = []
in_svc = False
for l in lines:
    s = l.strip()
    if s.startswith("service readdump "):
        in_svc = True
        out.append(l)
        out.append("    disabled")
        continue
    if in_svc and (not l.startswith(" ") and not l.startswith("\t") and s != ""):
        in_svc = False
    if in_svc and s == "disabled":
        continue
    if s == "start readdump":
        out.append("    # [PCHM30-DISABLED] " + s)
        continue
    out.append(l)
p.write_text("\n".join(out) + "\n", encoding="utf-8")
print("  [PASS] Disabled minidumpreader (service readdump) in init.oplus.debug.rc")
PY
fi

# 6.6b Inject 32-bit native vendor HAL compatibility layer if donor is 64-bit-only (OnePlus 12 CPH2583)
#      Keeps donor's untouched 64-bit com.android.runtime.apex intact while providing standalone 32-bit
#      /system/bin/linker, /system/lib/bootstrap/*, /system/lib/*, /system_ext/lib/*, and patching
#      /linkerconfig/ld.config.txt with :/system/${LIB}/bootstrap fallback for 32-bit frozen A11 vendor HALs
#      (android.hardware.audio.service, camera.provider@2.4-service, media.omx@1.0-service, cas@1.2-service).
if [ ! -e "$SYS_DIR/bin/linker" ] && [ -n "${ARM32_COMPAT_DIR:-}" ] && [ -d "${ARM32_COMPAT_DIR}" ]; then
  echo "=== Injecting 32-bit vendor HAL compatibility layer from ${ARM32_COMPAT_DIR} ==="
  cp -f "$ARM32_COMPAT_DIR/bin/linker" "$SYS_DIR/bin/linker"
  chmod 0755 "$SYS_DIR/bin/linker"
  chown 0:2000 "$SYS_DIR/bin/linker" 2>/dev/null || true
  ln -sf linker "$SYS_DIR/bin/linker_asan"
  mkdir -p "$SYS_DIR/lib/bootstrap" "$SYSEXT_DIR/lib" "$PROD_DIR/lib" "$SYSEXT_DIR/bin"
  cp -a "$ARM32_COMPAT_DIR/lib/." "$SYS_DIR/lib/"
  [ -d "$ARM32_COMPAT_DIR/system_ext_lib" ] && cp -a "$ARM32_COMPAT_DIR/system_ext_lib/." "$SYSEXT_DIR/lib/"
  [ -d "$ARM32_COMPAT_DIR/product_lib" ] && cp -a "$ARM32_COMPAT_DIR/product_lib/." "$PROD_DIR/lib/"
  cat > "$SYSEXT_DIR/bin/pchm30-linker32.sh" <<'EOF_L32_SH'
#!/system/bin/sh
for f in /linkerconfig/ld.config.txt /linkerconfig/default/ld.config.txt /linkerconfig/bootstrap/ld.config.txt /linkerconfig/*/ld.config.txt; do
    [ -f "$f" ] || continue
    grep -q '/system/${LIB}/bootstrap' "$f" && continue
    sed -i \
        -e 's|/apex/com\.android\.runtime/${LIB}/bionic|/apex/com.android.runtime/${LIB}/bionic:/system/${LIB}/bootstrap|g' \
        -e 's|/apex/com\.android\.runtime/${LIB}:|/apex/com.android.runtime/${LIB}:/system/${LIB}/bootstrap:|g' \
        -e 's|/apex/com\.android\.runtime/${LIB}$|/apex/com.android.runtime/${LIB}:/system/${LIB}/bootstrap|g' \
        "$f"
done
exit 0
EOF_L32_SH
  chmod 0755 "$SYSEXT_DIR/bin/pchm30-linker32.sh"
  cat > "$SYSEXT_DIR/etc/init/pchm30-linker32.rc" <<'EOF_L32_RC'
on post-fs
    exec - root root -- /system/bin/sh /system_ext/bin/pchm30-linker32.sh

on post-fs-data
    exec - root root -- /system/bin/sh /system_ext/bin/pchm30-linker32.sh

on property:apexd.status=ready
    exec - root root -- /system/bin/sh /system_ext/bin/pchm30-linker32.sh
EOF_L32_RC
  chmod 0644 "$SYSEXT_DIR/etc/init/pchm30-linker32.rc"
  echo "  [PASS] Installed standalone 32-bit vendor HAL linker & pchm30-linker32.rc"
fi

# 6.6c First-boot auto-provisioning (sets device_provisioned=1 & user_setup_complete=1 once on clean wipe)
mkdir -p "$SYSEXT_DIR/bin" "$SYSEXT_DIR/etc/init"
cat > "$SYSEXT_DIR/bin/pchm30-firstboot-oobe.sh" <<'EOF_OOBE_SH'
#!/system/bin/sh
i=0
while [ "$i" -lt 20 ]; do
    cur="$(/system/bin/settings get global device_provisioned 2>/dev/null)"
    if [ "$cur" = "1" ]; then
        exit 0
    elif [ "$cur" = "0" ] || [ "$cur" = "null" ]; then
        /system/bin/settings put global device_provisioned 1
        /system/bin/settings put secure user_setup_complete 1
        /system/bin/settings put secure tv_user_setup_complete 1
        /system/bin/settings put global oplus_bootreg_done 1
        /system/bin/setprop persist.sys.timezone Asia/Shanghai
        exit 0
    fi
    i=$((i + 1))
    sleep 1
done
exit 0
EOF_OOBE_SH
chmod 0755 "$SYSEXT_DIR/bin/pchm30-firstboot-oobe.sh"
cat > "$SYSEXT_DIR/etc/init/pchm30-firstboot-oobe.rc" <<'EOF_OOBE_RC'
on property:sys.user.0.ce_available=true
    exec_background - root root -- /system/bin/sh /system_ext/bin/pchm30-firstboot-oobe.sh

on property:sys.boot_completed=1
    exec_background - root root -- /system/bin/sh /system_ext/bin/pchm30-firstboot-oobe.sh
EOF_OOBE_RC
chmod 0644 "$SYSEXT_DIR/etc/init/pchm30-firstboot-oobe.rc"
echo "  [PASS] Installed first-boot auto-provisioning script (pchm30-firstboot-oobe.rc)"

# 6.7 PCHM30 init scripts, rear fingerprint bridge, QCRIL audio bridge, and audio XMLs
cp -f "$ASSETS_DIR/init_sys/"*.rc "$SYS_DIR/etc/init/"
cp -f "$ASSETS_DIR/init_sysext/"*.rc "$SYSEXT_DIR/etc/init/"
cp -f "$ASSETS_DIR/bin_hw/pchm30-fingerprint-bridge" "$SYSEXT_DIR/bin/hw/"
cp -f "$ASSETS_DIR/lib64/vendor.pchm30.hardware.biometrics.fingerprint@2.1.so" "$SYSEXT_DIR/lib64/"
cp -f "$ASSETS_DIR/vintf/pchm30-fingerprint-bridge.xml" "$SYSEXT_DIR/etc/vintf/manifest/"
cp -f "$ASSETS_DIR/etc_pchm30/"* "$SYSEXT_DIR/etc/pchm30/"
chmod 0644 "$SYS_DIR/etc/init/"pchm30-*.rc "$SYSEXT_DIR/etc/init/"pchm30-*.rc "$SYSEXT_DIR/etc/pchm30/"* \
           "$SYSEXT_DIR/lib64/vendor.pchm30.hardware.biometrics.fingerprint@2.1.so" \
           "$SYSEXT_DIR/etc/vintf/manifest/pchm30-fingerprint-bridge.xml"
chmod 0755 "$SYSEXT_DIR/bin/hw/pchm30-fingerprint-bridge"
# Guard against Windows CRLF in copied init/fstab/xml assets (CRLF in fstab.qcom breaks fs_mgr mount_all!)
sed -i 's/\r$//' "$SYS_DIR/etc/init/"pchm30-*.rc "$SYSEXT_DIR/etc/init/"pchm30-*.rc \
  "$SYSEXT_DIR/etc/pchm30/fstab.qcom" "$SYSEXT_DIR/etc/pchm30/"*.xml \
  "$SYSEXT_DIR/etc/vintf/manifest/pchm30-fingerprint-bridge.xml" 2>/dev/null || true

# Strip optical/ultrasonic under-display fingerprint features so OxygenOS 16 uses PCHM30 rear capacitive fingerprint
for fp_xml in "$WORK/merged"/my_product/etc/permissions/*.xml "$WORK/merged"/my_product/etc/extension/*.xml; do
  [ -f "$fp_xml" ] || continue
  if grep -qE 'fingerprint\.(optical|ultrasonic)\.support' "$fp_xml"; then
    sed -i -E '/fingerprint\.(optical|ultrasonic)\.support/d' "$fp_xml"
    echo "  [PASS] Stripped optical/ultrasonic fingerprint feature from $(basename "$fp_xml")"
  fi
done

# Preinstall verified GrapheneOS Camera (zero GMS dependency, hardware-verified on PCHM30)
rm -rf "$PROD_DIR/app/GrapheneCamera" "$PROD_DIR/app/GoogleCamera" 2>/dev/null || true
if [ -f "$ASSETS_DIR/app/GrapheneCamera/GrapheneCamera.apk" ]; then
  mkdir -p "$PROD_DIR/app/GrapheneCamera"
  cp -f "$ASSETS_DIR/app/GrapheneCamera/GrapheneCamera.apk" "$PROD_DIR/app/GrapheneCamera/GrapheneCamera.apk"
  chmod 0755 "$PROD_DIR/app/GrapheneCamera"
  chmod 0644 "$PROD_DIR/app/GrapheneCamera/GrapheneCamera.apk"
  echo "  [PASS] Preinstalled verified GrapheneCamera.apk"
else
  echo "[FATAL] Missing $ASSETS_DIR/app/GrapheneCamera/GrapheneCamera.apk"
  exit 1
fi

# 6.8 Pattern-patch /system/bin/surfaceflinger if QTI 3.x 0x080x0000 HWC opcode writers exist (video flicker / fullscreen freeze guard)
echo "=== Checking /system/bin/surfaceflinger for QTI 3.x 0x080x0000 HWC writers ==="
python3 - "$SYS_DIR/bin/surfaceflinger" <<'PY'
import struct, sys
from pathlib import Path

sf_path = Path(sys.argv[1])
buf = bytearray(sf_path.read_bytes())
PACIASP = 0xD503233F
RET = struct.pack("<I", 0xD65F03C0)
target_opcodes = {0x800, 0x801, 0x803, 0x804}
patched_entries = set()

for off in range(0x80000, len(buf) - 4, 4):
    w = struct.unpack_from("<I", buf, off)[0]
    if (w & 0xFFE0001F) == 0x52A00001:
        imm16 = (w >> 5) & 0xFFFF
        if imm16 in target_opcodes:
            entry = None
            for back in range(4, 48, 4):
                if off - back >= 0 and struct.unpack_from("<I", buf, off - back)[0] == PACIASP:
                    entry = off - back
                    break
            if entry is not None and entry not in patched_entries:
                buf[entry:entry + 4] = RET
                patched_entries.add(entry)
                print(f"  [PASS] Patched surfaceflinger QTI opcode 0x{imm16<<16:08x} writer @ 0x{entry:x} -> ret")

if patched_entries:
    sf_path.write_bytes(buf)
    sf_path.chmod(0o755)
    print(f"  [PASS] Patched {len(patched_entries)} QTI HWC opcode writers in OxygenOS 16 surfaceflinger")
else:
    print("  [INFO] No matching movz w1,#0x80x0000 writers found in OxygenOS 16 surfaceflinger (will verify on hardware)")
PY

# 6.9 Pattern-patch /system/framework/oplus-services.jar:
#   (a) OplusBatteryServiceFeature charging notifycode (-1 -> 0)
#   (b) OplusEngineerFwService.getEngineerService waitForService -> checkService (fixes 70s WDT hang on A11 vendor!)
echo "=== Patching /system/framework/oplus-services.jar (charging fix + OplusEngineerFwService non-blocking HAL lookup) ==="
if [ -f "$SYS_DIR/framework/oplus-services.jar" ]; then
  python3 - "$SYS_DIR/framework/oplus-services.jar" <<'PY'
import hashlib, struct, sys, zipfile, zlib
from pathlib import Path

jar_path = Path(sys.argv[1])
tmp_jar = jar_path.with_suffix(".jar.tmp")

def patch_dex(dex_bytes: bytes) -> tuple[bytes, int]:
    buf = bytearray(dex_bytes)
    str_ids_size, str_ids_off = struct.unpack_from("<II", buf, 56)
    type_ids_size, type_ids_off = struct.unpack_from("<II", buf, 64)
    method_ids_size, method_ids_off = struct.unpack_from("<II", buf, 88)
    class_defs_size, class_defs_off = struct.unpack_from("<II", buf, 96)
    def uleb(pos):
        res, shift = 0, 0
        while True:
            b = buf[pos]; pos += 1
            res |= (b & 0x7F) << shift
            if not (b & 0x80): break
            shift += 7
        return res, pos
    def get_str(idx):
        soff = struct.unpack_from("<I", buf, str_ids_off + idx * 4)[0]
        _, p = uleb(soff)
        return bytes(buf[p:buf.find(b"\x00", p)]).decode("utf-8", "replace")
    def get_type(idx): return get_str(struct.unpack_from("<I", buf, type_ids_off + idx * 4)[0])
    def get_method_info(idx):
        cidx, pidx, nm = struct.unpack_from("<HHI", buf, method_ids_off + idx * 8)
        return get_type(cidx), get_str(nm), pidx

    check_mid = None
    wait_mids = set()
    for mid in range(method_ids_size):
        mc, mn, mp = get_method_info(mid)
        if mc == "Landroid/os/ServiceManager;":
            if mn == "checkService":
                check_mid = (mid, mp)
            elif mn in ("waitForService", "waitForDeclaredService"):
                wait_mids.add((mid, mp))
    valid_wait_mids = set()
    if check_mid is not None:
        for wm, wp in wait_mids:
            if wp == check_mid[1]:
                valid_wait_mids.add(wm)

    patched = 0
    for ci in range(class_defs_size):
        c_idx, _, _, _, _, _, cdata_off, _ = struct.unpack_from("<IIIIIIII", buf, class_defs_off + ci * 32)
        if not cdata_off:
            continue
        cname = get_type(c_idx)
        if cname not in (
            "Lcom/android/server/OplusBatteryServiceFeature;",
            "Lcom/android/server/engineering/OplusEngineerFwService;",
        ):
            continue
        pos = cdata_off
        sf_cnt, pos = uleb(pos); if_cnt, pos = uleb(pos); dm_cnt, pos = uleb(pos); vm_cnt, pos = uleb(pos)
        for _ in range(sf_cnt + if_cnt): _, pos = uleb(pos); _, pos = uleb(pos)
        for cnt in (dm_cnt, vm_cnt):
            mid = 0
            for _ in range(cnt):
                diff, pos = uleb(pos); mid += diff
                _, pos = uleb(pos); code_off, pos = uleb(pos)
                if not code_off:
                    continue
                _, mname, _ = get_method_info(mid)
                insns_size = struct.unpack_from("<I", buf, code_off + 12)[0]
                insns_off = code_off + 16
                if cname == "Lcom/android/server/OplusBatteryServiceFeature;" and mname in ("getPsyBatteryNotify", "getPsyOtgOnline"):
                    region = buf[insns_off:insns_off + insns_size * 2]
                    idx = region.find(bytes.fromhex("12f00f00"))
                    if idx != -1:
                        buf[insns_off + idx:insns_off + idx + 2] = bytes.fromhex("1200")
                        print(f"  [PASS] Patched OplusBatteryServiceFeature.{mname} fallback -1 -> 0 @ 0x{insns_off+idx:x}")
                        patched += 1
                elif cname == "Lcom/android/server/engineering/OplusEngineerFwService;" and mname == "getEngineerService" and check_mid is not None:
                    k = 0
                    while k + 1 < insns_size:
                        op = buf[insns_off + k * 2]
                        if op in (0x71, 0x77):
                            ref = struct.unpack_from("<H", buf, insns_off + (k + 1) * 2)[0]
                            if ref in valid_wait_mids:
                                struct.pack_into("<H", buf, insns_off + (k + 1) * 2, check_mid[0])
                                print(f"  [PASS] Patched OplusEngineerFwService.getEngineerService insn={k}: waitForService -> checkService")
                                patched += 1
                        k += 1
    if patched:
        buf[12:32] = hashlib.sha1(buf[32:]).digest()
        struct.pack_into("<I", buf, 8, zlib.adler32(buf[12:]) & 0xFFFFFFFF)
    return bytes(buf), patched

total_patched = 0
with zipfile.ZipFile(jar_path, "r") as zin, zipfile.ZipFile(tmp_jar, "w") as zout:
    for info in zin.infolist():
        raw = zin.read(info.filename)
        if info.filename.endswith(".dex") and (b"OplusBatteryServiceFeature" in raw or b"OplusEngineerFwService" in raw):
            raw, p = patch_dex(raw)
            total_patched += p
        zi = zipfile.ZipInfo(info.filename, date_time=info.date_time)
        zi.compress_type = info.compress_type
        zi.external_attr = info.external_attr
        zout.writestr(zi, raw)

print(f"  [INFO] oplus-services.jar total_patched={total_patched}")
assert total_patched >= 1, f"[FATAL] Expected >=1 patch in oplus-services.jar, got {total_patched}"
tmp_jar.replace(jar_path)
jar_path.chmod(0o644)
print(f"  [PASS] Patched oplus-services.jar ({total_patched} patches applied)")
PY
  zipalign -f 4 "$SYS_DIR/framework/oplus-services.jar" "$SYS_DIR/framework/oplus-services.jar.aligned"
  mv -f "$SYS_DIR/framework/oplus-services.jar.aligned" "$SYS_DIR/framework/oplus-services.jar"
  chmod 0644 "$SYS_DIR/framework/oplus-services.jar"
  rm -f "$SYS_DIR/framework/oplus-services.jar.fsv_meta" \
        "$SYS_DIR/framework/oat/arm64/oplus-services."* \
        "$SYS_DIR/bin/surfaceflinger.fsv_meta" 2>/dev/null || true
fi

# 6.9a2 Patch /system_ext/framework/oplus-lbs-services.jar:
#       QcomXtraThrottleController.initXtraThrottle/disableXtraThrottle calls com.qti.flp.ITestService.updateXtraThrottle
#       which throws uncaught remote NPE on OplusLocationThread -> crashes system_server ~60s after boot on A11 vendor!
LBS_JAR="$SYSEXT_DIR/framework/oplus-lbs-services.jar"
if [ -f "$LBS_JAR" ]; then
  echo "=== Patching /system_ext/framework/oplus-lbs-services.jar (QcomXtraThrottleController NPE fix) ==="
  python3 - "$LBS_JAR" <<'PY'
import hashlib, struct, sys, zipfile, zlib
from pathlib import Path

jar_path = Path(sys.argv[1])
tmp_jar = jar_path.with_suffix(".jar.tmp")

def patch_dex(dex_bytes: bytes):
    buf = bytearray(dex_bytes)
    str_ids_size, str_ids_off = struct.unpack_from("<II", buf, 56)
    type_ids_size, type_ids_off = struct.unpack_from("<II", buf, 64)
    method_ids_size, method_ids_off = struct.unpack_from("<II", buf, 88)
    class_defs_size, class_defs_off = struct.unpack_from("<II", buf, 96)
    def uleb(pos):
        res, shift = 0, 0
        while True:
            b = buf[pos]; pos += 1
            res |= (b & 0x7F) << shift
            if not (b & 0x80): break
            shift += 7
        return res, pos
    def get_str(idx):
        soff = struct.unpack_from("<I", buf, str_ids_off + idx * 4)[0]
        _, p = uleb(soff)
        return bytes(buf[p:buf.find(b"\x00", p)]).decode("utf-8", "replace")
    def get_type(idx): return get_str(struct.unpack_from("<I", buf, type_ids_off + idx * 4)[0])
    def get_method_name(idx):
        _, _, nm = struct.unpack_from("<HHI", buf, method_ids_off + idx * 8)
        return get_str(nm)

    patched = 0
    for ci in range(class_defs_size):
        c_idx, _, _, _, _, _, cdata_off, _ = struct.unpack_from("<IIIIIIII", buf, class_defs_off + ci * 32)
        if not cdata_off: continue
        cname = get_type(c_idx)
        if cname != "Lcom/android/server/location/common/debugreport/QcomXtraThrottleController;":
            continue
        pos = cdata_off
        sf_cnt, pos = uleb(pos); if_cnt, pos = uleb(pos); dm_cnt, pos = uleb(pos); vm_cnt, pos = uleb(pos)
        for _ in range(sf_cnt + if_cnt): _, pos = uleb(pos); _, pos = uleb(pos)
        for cnt in (dm_cnt, vm_cnt):
            mid = 0
            for _ in range(cnt):
                diff, pos = uleb(pos); mid += diff
                _, pos = uleb(pos); code_off, pos = uleb(pos)
                if not code_off: continue
                mname = get_method_name(mid)
                if mname in ("initXtraThrottle", "disableXtraThrottle"):
                    insns_size = struct.unpack_from("<I", buf, code_off + 12)[0]
                    insns_off = code_off + 16
                    assert insns_size >= 1
                    # Keep tries_size untouched (every insns[1..] is 1-unit nop so try_item boundaries remain valid!)
                    struct.pack_into("<H", buf, insns_off, 0x000e)
                    for k in range(1, insns_size):
                        struct.pack_into("<H", buf, insns_off + k * 2, 0x0000)
                    print(f"  [PASS] Patched {cname}.{mname} -> return-void")
                    patched += 1
    if patched:
        buf[12:32] = hashlib.sha1(buf[32:]).digest()
        struct.pack_into("<I", buf, 8, zlib.adler32(buf[12:]) & 0xFFFFFFFF)
    return bytes(buf), patched

total = 0
with zipfile.ZipFile(jar_path, "r") as zin, zipfile.ZipFile(tmp_jar, "w") as zout:
    for info in zin.infolist():
        raw = zin.read(info.filename)
        if info.filename.endswith(".dex") and b"QcomXtraThrottleController" in raw:
            raw, p = patch_dex(raw)
            total += p
        zi = zipfile.ZipInfo(info.filename, date_time=info.date_time)
        zi.compress_type = info.compress_type
        zi.external_attr = info.external_attr
        zout.writestr(zi, raw)

if total >= 1:
    tmp_jar.replace(jar_path)
    jar_path.chmod(0o644)
    print(f"  [PASS] Patched oplus-lbs-services.jar ({total} methods)")
else:
    tmp_jar.unlink(missing_ok=True)
PY
  zipalign -f 4 "$LBS_JAR" "${LBS_JAR}.aligned"
  mv -f "${LBS_JAR}.aligned" "$LBS_JAR"
  chmod 0644 "$LBS_JAR"
  rm -f "$SYSEXT_DIR/framework/oplus-lbs-services.jar.fsv_meta" \
        "$SYSEXT_DIR/framework/oat/arm64/oplus-lbs-services."* 2>/dev/null || true
fi

# 6.9b Patch OplusWifiResource.apk RRO (config_wifiChannelUtilizationOverrideEnabled=true)
# Fixes WifiChannelUtilization.refreshChannelStatsAndChannelUtilization NPE on Android 11 Wi-Fi HAL!
echo "=== Patching OplusWifiResource.apk (config_wifiChannelUtilizationOverrideEnabled -> true) ==="
WIFI_RRO="$SYSEXT_DIR/overlay/OplusWifiResource.apk"
[ -f "$WIFI_RRO" ] || WIFI_RRO="$SYSEXT_DIR/overlay/OplusWifiResourceEx.apk"
if [ -f "$WIFI_RRO" ]; then
  python3 - "$WIFI_RRO" <<'PY'
import struct, sys, zipfile
from pathlib import Path

apk_path = Path(sys.argv[1])
tmp_apk = apk_path.with_suffix(".unaligned.apk")

def patch_arsc(d: bytes) -> tuple[bytes, int]:
    ba = bytearray(d)
    def read_str_pool(buf, off):
        _, hsz, sz, scnt, _, flags, sstart, _ = struct.unpack_from("<HHIIIIII", buf, off)
        utf8 = bool(flags & (1 << 8))
        out = []
        for i in range(scnt):
            so = off + sstart + struct.unpack_from("<I", buf, off + hsz + i * 4)[0]
            if utf8:
                b = buf[so]; so += 1
                if b & 0x80: so += 1
                b2 = buf[so]; so += 1
                if b2 & 0x80: b2 = ((b2 & 0x7f) << 8) | buf[so]; so += 1
                out.append(bytes(buf[so:so + b2]).decode("utf-8", "replace"))
            else:
                l = struct.unpack_from("<H", buf, so)[0]; so += 2
                if l & 0x8000: l = ((l & 0x7fff) << 16) | struct.unpack_from("<H", buf, so)[0]; so += 2
                out.append(bytes(buf[so:so + l * 2]).decode("utf-16le", "replace"))
        return out

    patched = 0
    pos = 12
    while pos + 8 <= len(ba):
        ctype, chsz, csz = struct.unpack_from("<HHI", ba, pos)
        if ctype == 0x0200:
            ppos = pos + chsz
            type_strings = None
            key_strings = None
            while ppos + 8 <= pos + csz:
                pt, ph, ps = struct.unpack_from("<HHI", ba, ppos)
                if pt == 0x0001:
                    s = read_str_pool(ba, ppos)
                    if type_strings is None: type_strings = s
                    else: key_strings = s
                elif pt == 0x0201:
                    tid, tflags, res, ecnt, estart = struct.unpack_from("<BBHII", ba, ppos + 8)
                    is_off16 = bool(tflags & 0x02)
                    is_sparse = bool(tflags & 0x01)
                    for ei in range(ecnt):
                        if is_sparse:
                            _, eoff = struct.unpack_from("<HH", ba, ppos + ph + ei * 4)
                            eoff *= 4
                        elif is_off16:
                            eoff = struct.unpack_from("<H", ba, ppos + ph + ei * 2)[0]
                            if eoff == 0xffff: continue
                            eoff *= 4
                        else:
                            eoff = struct.unpack_from("<I", ba, ppos + ph + ei * 4)[0]
                            if eoff == 0xffffffff: continue
                        ep = ppos + estart + eoff
                        if ep + 8 > len(ba): continue
                        w0, w1 = struct.unpack_from("<HH", ba, ep)
                        if w1 & 0x0008:
                            key_idx = w0
                            vtype = (w1 >> 8) & 0xff
                            voff = ep + 4
                        else:
                            esz = w0
                            key_idx = struct.unpack_from("<I", ba, ep + 4)[0]
                            if ep + esz + 8 > len(ba): continue
                            _, _, vtype, _ = struct.unpack_from("<HBBI", ba, ep + esz)
                            voff = ep + esz + 4
                        kname = key_strings[key_idx] if key_strings and key_idx < len(key_strings) else ""
                        if kname == "config_wifiChannelUtilizationOverrideEnabled" and vtype == 0x12:
                            old_val = struct.unpack_from("<I", ba, voff)[0]
                            struct.pack_into("<I", ba, voff, 0xffffffff)
                            print(f"  [PASS] Patched {kname}: 0x{old_val:08x} -> 0xffffffff @ arsc_off=0x{voff:x}")
                            patched += 1
                ppos += ps
        pos += csz
    return bytes(ba), patched

total = 0
with zipfile.ZipFile(apk_path, "r") as zin, zipfile.ZipFile(tmp_apk, "w") as zout:
    for info in zin.infolist():
        if info.filename.startswith("META-INF/"):
            continue
        raw = zin.read(info.filename)
        if info.filename == "resources.arsc":
            raw, n = patch_arsc(raw)
            total += n
        zi = zipfile.ZipInfo(info.filename, date_time=(2009, 1, 1, 0, 0, 0))
        zi.compress_type = zipfile.ZIP_STORED if info.filename == "resources.arsc" else info.compress_type
        zi.external_attr = info.external_attr
        zout.writestr(zi, raw)

print(f"  [INFO] OplusWifiResource.apk patched_count={total}")
PY
  KEYSTORE="/tmp/pchm30_rro.keystore"
  if [ ! -f "$KEYSTORE" ]; then
    keytool -genkeypair -v -keystore "$KEYSTORE" -storepass pchm30rro -keypass pchm30rro \
      -alias pchm30rro -keyalg RSA -keysize 2048 -validity 10000 \
      -dname "CN=PCHM30, OU=ColorOS17, O=OPPO, C=CN" >/dev/null 2>&1
  fi
  zipalign -f -p 4 "${WIFI_RRO%.apk}.unaligned.apk" "${WIFI_RRO%.apk}.aligned.apk"
  apksigner sign --ks "$KEYSTORE" --ks-pass pass:pchm30rro --key-pass pass:pchm30rro \
    --ks-key-alias pchm30rro --v1-signing-enabled true --v2-signing-enabled true --v3-signing-enabled true \
    --out "$WIFI_RRO" "${WIFI_RRO%.apk}.aligned.apk"
  apksigner verify --verbose "$WIFI_RRO"
  rm -f "${WIFI_RRO%.apk}.unaligned.apk" "${WIFI_RRO%.apk}.aligned.apk" "${WIFI_RRO}.idsig" "${WIFI_RRO}.fsv_meta" "$KEYSTORE"
  chmod 0644 "$WIFI_RRO"
  echo "  [PASS] Signed & verified patched OplusWifiResource.apk!"
else
  echo "  [WARN] $WIFI_RRO not found!"
fi

# 6.9c Patch /system_ext/lib64/libupdateprof.qti.so (update_profiles -> mov w0,#0; ret)
# Fixes android.display thread 70s Watchdog deadlock & Recents freeze waiting for missing IQspmhal/default on SM6125!
echo "=== Patching /system_ext/lib64/libupdateprof.qti.so (eliminate IQspmhal waitForService WDT deadlock) ==="
UPROF_SO="$SYSEXT_DIR/lib64/libupdateprof.qti.so"
if [ -f "$UPROF_SO" ]; then
  python3 - "$UPROF_SO" <<'PY'
import struct, sys
from pathlib import Path

p = Path(sys.argv[1])
buf = bytearray(p.read_bytes())
shoff = struct.unpack_from("<Q", buf, 40)[0]
shentsz, shnum, shstrndx = struct.unpack_from("<HHH", buf, 58)
def sec(i):
    return struct.unpack_from("<IIQQQQIIQQ", buf, shoff + i * shentsz)
shstr_off = sec(shstrndx)[4]
def sname(o):
    return bytes(buf[shstr_off + o:buf.index(0, shstr_off + o)]).decode("utf-8", "replace")
secs = {sname(sec(i)[0]): sec(i) for i in range(shnum)}
dynsym, dynstr, text = secs[".dynsym"], secs[".dynstr"], secs[".text"]

patched = 0
for off in range(dynsym[4], dynsym[4] + dynsym[5], 24):
    st_name, _, _, _, st_val, _ = struct.unpack_from("<IBBHQQ", buf, off)
    nm = bytes(buf[dynstr[4] + st_name:buf.index(0, dynstr[4] + st_name)]).decode("utf-8", "replace")
    if nm == "update_profiles" and st_val >= text[3]:
        foff = st_val - text[3] + text[4]
        w0, w1 = struct.unpack_from("<II", buf, foff)
        # Follow CFI jump table (bti c; b target) if present
        if w0 == 0xd503245f and (w1 & 0xfc000000) == 0x14000000:
            imm26 = w1 & 0x03ffffff
            if imm26 & 0x02000000:
                imm26 -= 0x04000000
            target = foff + 4 + imm26 * 4
        else:
            target = foff
        first_insn = struct.unpack_from("<I", buf, target)[0]
        patch_off = target + (4 if first_insn in (0xd503245f, 0xd503241f, 0xd503249f, 0xd50324df) else 0)
        struct.pack_into("<II", buf, patch_off, 0x52800000, 0xd65f03c0)  # mov w0, #0; ret
        print(f"  [PASS] Patched libupdateprof.qti.so update_profiles @ 0x{patch_off:x} -> mov w0,#0; ret")
        patched += 1
        break

print(f"  [INFO] libupdateprof.qti.so patched={patched}")
p.write_bytes(buf)
p.chmod(0o644)
PY
  rm -f "${UPROF_SO}.fsv_meta" 2>/dev/null || true
fi

# 6.9d Patch PCHM30 FrameworksResTarget.apk (bind-mounted over /vendor/overlay/FrameworksResTarget.apk on post-fs)
# Kills Qualcomm 350px fake notch, black cutout fill mask, and OLED AOD on PCHM30 waterdrop LCD!
echo "=== Patching /system_ext/etc/pchm30/FrameworksResTarget.apk (PCHM30 waterdrop LCD cutout) ==="
FRT_APK="$SYSEXT_DIR/etc/pchm30/FrameworksResTarget.apk"
if [ -f "$FRT_APK" ]; then
  python3 - "$FRT_APK" <<'PY'
import struct, sys, zipfile
from pathlib import Path

apk_path = Path(sys.argv[1])
tmp_apk = apk_path.with_suffix(".unaligned.apk")

old_cutout = b"M 0,0 L -175, 0 L -164.9859, 50.0 C -163.0157, 55.25359834575 -153.6857, 80.0 -122.2, 80.0 L 122.2, 80.0 C 153.6857, 80.0 163.0157, 55.25359834575 164.9859, 50.0 L 175, 0 Z"
new_cutout = b"M -44,0 L -44,54 L 44,54 L 44,0 Z".ljust(len(old_cutout), b" ")
assert len(new_cutout) == len(old_cutout)

def patch_frt_arsc(d: bytes) -> tuple[bytes, int]:
    ba = bytearray(d)
    patched = 0
    idx = ba.find(old_cutout)
    assert idx != -1, "[FATAL] Cannot locate Qualcomm 350px cutout string in FrameworksResTarget.apk"
    ba[idx:idx + len(old_cutout)] = new_cutout
    print(f"  [PASS] Replaced 350px fake notch with PCHM30 waterdrop cutout @ arsc 0x{idx:x}")
    patched += 1

    def read_str_pool(buf, off):
        _, hsz, sz, scnt, _, flags, sstart, _ = struct.unpack_from("<HHIIIIII", buf, off)
        utf8 = bool(flags & (1 << 8))
        out = []
        for i in range(scnt):
            so = off + sstart + struct.unpack_from("<I", buf, off + hsz + i * 4)[0]
            if utf8:
                b = buf[so]; so += 1
                if b & 0x80: so += 1
                b2 = buf[so]; so += 1
                if b2 & 0x80: b2 = ((b2 & 0x7f) << 8) | buf[so]; so += 1
                out.append(bytes(buf[so:so + b2]).decode("utf-8", "replace"))
            else:
                l = struct.unpack_from("<H", buf, so)[0]; so += 2
                if l & 0x8000: l = ((l & 0x7fff) << 16) | struct.unpack_from("<H", buf, so)[0]; so += 2
                out.append(bytes(buf[so:so + l * 2]).decode("utf-16le", "replace"))
        return out

    pos = 12
    while pos + 8 <= len(ba):
        ctype, chsz, csz = struct.unpack_from("<HHI", ba, pos)
        if ctype == 0x0200:
            ppos = pos + chsz
            ts, ks = None, None
            while ppos + 8 <= pos + csz:
                pt, ph, ps = struct.unpack_from("<HHI", ba, ppos)
                if pt == 0x0001:
                    sp = read_str_pool(ba, ppos)
                    if ts is None: ts = sp
                    else: ks = sp
                elif pt == 0x0201:
                    tid, tflags, res, ecnt, estart = struct.unpack_from("<BBHII", ba, ppos + 8)
                    for ei in range(ecnt):
                        eoff = struct.unpack_from("<I", ba, ppos + ph + ei * 4)[0]
                        if eoff == 0xffffffff: continue
                        ep = ppos + estart + eoff
                        esz, eflags, kidx = struct.unpack_from("<HHI", ba, ep)
                        kn = ks[kidx] if ks and kidx < len(ks) else ""
                        if not (eflags & 1) and kn in ("config_fillMainBuiltInDisplayCutout", "config_dozeAlwaysOnDisplayAvailable"):
                            _, _, vtype, old_v = struct.unpack_from("<HBBI", ba, ep + esz)
                            if vtype == 0x12:
                                struct.pack_into("<I", ba, ep + esz + 4, 0x00000000)
                                print(f"  [PASS] Patched {kn}: 0x{old_v:08x} -> 0x00000000 (false)")
                                patched += 1
                ppos += ps
        pos += csz
    return bytes(ba), patched

total = 0
with zipfile.ZipFile(apk_path, "r") as zin, zipfile.ZipFile(tmp_apk, "w") as zout:
    for info in zin.infolist():
        if info.filename.startswith("META-INF/"):
            continue
        raw = zin.read(info.filename)
        if info.filename == "resources.arsc":
            raw, n = patch_frt_arsc(raw)
            total += n
        zi = zipfile.ZipInfo(info.filename, date_time=(2009, 1, 1, 0, 0, 0))
        zi.compress_type = zipfile.ZIP_STORED if info.filename == "resources.arsc" else info.compress_type
        zi.external_attr = info.external_attr
        zout.writestr(zi, raw)

assert total >= 3, f"[FATAL] Expected >=3 patches in FrameworksResTarget.apk, got {total}"
PY
  KEYSTORE="/tmp/pchm30_frt.keystore"
  keytool -genkeypair -v -keystore "$KEYSTORE" -storepass pchm30frt -keypass pchm30frt \
    -alias pchm30frt -keyalg RSA -keysize 2048 -validity 10000 \
    -dname "CN=PCHM30, OU=ColorOS17, O=OPPO, C=CN" >/dev/null 2>&1
  zipalign -f -p 4 "${FRT_APK%.apk}.unaligned.apk" "${FRT_APK%.apk}.aligned.apk"
  apksigner sign --ks "$KEYSTORE" --ks-pass pass:pchm30frt --key-pass pass:pchm30frt \
    --ks-key-alias pchm30frt --v1-signing-enabled true --v2-signing-enabled true --v3-signing-enabled true \
    --out "$FRT_APK" "${FRT_APK%.apk}.aligned.apk"
  apksigner verify --verbose "$FRT_APK"
  rm -f "${FRT_APK%.apk}.unaligned.apk" "${FRT_APK%.apk}.aligned.apk" "${FRT_APK}.idsig" "$KEYSTORE"
  chmod 0644 "$FRT_APK"
  echo "  [PASS] Signed & verified patched FrameworksResTarget.apk for PCHM30!"
fi

# 6.9e Clean OnePlus 13 OLED-only display features (fixes Invalid colorMode 303 crash + black border/AOD)
#      & switch default wallpaper from 4K OnePlus 13 Dodge*VideoWallpaper -> static official OxygenOS 16 default_wallpaper.webp!
echo "=== Adapting display_features.xml for PCHM30 LCD & setting official OxygenOS 16 static default wallpaper ==="
DISP_FEAT="$WORK/merged/my_product/etc/permissions/oplus.product.display_features.xml"
if [ -f "$DISP_FEAT" ]; then
  cat > "$DISP_FEAT" <<'EOF_DISP_FEAT'
<oplus-config>
    <!-- PCHM30 LCD display features (cleaned of OnePlus 13 OLED colormode/AOD/roundcorner/heteromorphism) -->
    <oplus-feature name="oplus.software.display.autobrightctl_animation_support"/>
    <oplus-feature name="oplus.software.display.brightness_mode_automatic"/>
    <oplus-feature name="oplus.software.display.ui_disable_fill_light_animation"/>
    <oplus-feature name="oplus.software.display.eyeprotect_with_upgrade_ui"/>
    <oplus-feature name="oplus.software.display.reduce_white_point"/>
</oplus-config>
EOF_DISP_FEAT
  chmod 0644 "$DISP_FEAT"
  echo "  [PASS] Replaced my_product/etc/permissions/oplus.product.display_features.xml with PCHM30 LCD profile"
fi

# Remove OnePlus 13 4K video live wallpaper overlay & heavy 4K video assets, point default theme map to static OxygenOS 16 wallpaper
rm -rf "$WORK/merged/my_product/overlay/com.android.wallpaper.livepicker.overlay."* \
       "$PROD_DIR/overlay/com.android.wallpaper.livepicker.overlay."* \
       "$WORK/merged/my_product/decouping_wallpaper/default/liveWallpaper" 2>/dev/null || true
WP_MAP="$WORK/merged/my_product/decouping_wallpaper/default/phone_color_default_theme_maps.xml"
if [ -f "$WP_MAP" ]; then
  cat > "$WP_MAP" <<'EOF_WP_MAP'
<?xml version="1.0" encoding="UTF-8"?>
<PhoneColors>
    <PhoneColor name="FF334661">
        <ColorDescription>蓝色</ColorDescription>
        <ColorDescriptionCN>蓝色</ColorDescriptionCN>
        <DefaultWallpaper>default_wallpaper</DefaultWallpaper>
        <DefaultWallpaperLock>default_wallpaper_lock</DefaultWallpaperLock>
    </PhoneColor>
    <PhoneColor name="FFFFFFFF">
        <ColorDescription>白色</ColorDescription>
        <ColorDescriptionCN>白色</ColorDescriptionCN>
        <DefaultWallpaper>default_wallpaper</DefaultWallpaper>
        <DefaultWallpaperLock>default_wallpaper_lock</DefaultWallpaperLock>
    </PhoneColor>
    <PhoneColor name="FF3D3D3D">
        <ColorDescription>黑色</ColorDescription>
        <ColorDescriptionCN>黑色</ColorDescriptionCN>
        <DefaultWallpaper>default_wallpaper</DefaultWallpaper>
        <DefaultWallpaperLock>default_wallpaper_lock</DefaultWallpaperLock>
    </PhoneColor>
    <DefaultWallpaper>default_wallpaper</DefaultWallpaper>
    <DefaultWallpaperLock>default_wallpaper_lock</DefaultWallpaperLock>
</PhoneColors>
EOF_WP_MAP
  chmod 0644 "$WP_MAP"
  echo "  [PASS] Configured official OxygenOS 16 static default_wallpaper.webp (removed incompatible 4K Dodge video wallpaper)"
fi

# 6.9e2 Enable OplusBootReg lightweight GuidePage flow (com.oplus.bootreg.light_os_func)
#       Fixes GuidePage.onStop() -> GuideVideoView.releaseExoPlayer() ExoPlayer release timeout
#       triggering onPlayerError() -> startVideo() -> ViewGroup.addView() IllegalStateException crash loop
#       on clean-wipe first boot on SM6125. Scoped ONLY to com.coloros.bootreg (uses Lottie instead of ExoPlayer).
echo "=== Enabling OplusBootReg lightweight GuidePage flow (fixes clean-wipe Setup Wizard crash) ==="
BOOTREG_FEAT="$WORK/merged/my_product/etc/extension/feature_com.oplus.bootreg.xml"
mkdir -p "$(dirname "$BOOTREG_FEAT")"
python3 - "$BOOTREG_FEAT" <<'PY'
import pathlib, sys, xml.etree.ElementTree as ET
p = pathlib.Path(sys.argv[1])
if p.exists():
    txt = p.read_text(encoding="utf-8")
else:
    txt = '<?xml version="1.0" encoding="utf-8"?>\n\n<extend_features>\n</extend_features>\n'
if 'com.oplus.bootreg.light_os_func' not in txt:
    assert '</extend_features>' in txt, f"Unexpected XML structure in {p}"
    txt = txt.replace(
        '</extend_features>',
        '    <app_feature name="com.oplus.bootreg.light_os_func"/>\n</extend_features>',
        1,
    )
    p.write_text(txt, encoding="utf-8", newline="\n")
# Verify well-formed XML and feature presence
root = ET.fromstring(p.read_text(encoding="utf-8"))
names = [el.attrib.get("name") for el in root.findall("app_feature")]
assert "com.oplus.bootreg.light_os_func" in names, f"Missing light_os_func in {names}"
print(f"  [PASS] {p}: features={names}")
PY
chmod 0644 "$BOOTREG_FEAT"

# 6.9e3 Exempt com.heytap.colorfulengine from HANS background freeze (prevents live/dynamic wallpaper black screen on app exit)
HANS_XML="$WORK/merged/my_stock/etc/extension/sys_hans_hardcoded_app_type_list.xml"
if [ -f "$HANS_XML" ] && ! grep -q 'com.heytap.colorfulengine' "$HANS_XML"; then
  sed -i 's|<pkg-type pkgName="com.android.wallpaper.livepicker" typeCode="1000"/>|<pkg-type pkgName="com.android.wallpaper.livepicker" typeCode="1000"/>\n    <pkg-type pkgName="com.heytap.colorfulengine" typeCode="1000"/>|' "$HANS_XML"
  echo "  [PASS] Added com.heytap.colorfulengine to HANS freeze-exempt list"
fi

# 6.9f Patch /system_ext/lib64/libavenhancements.so & /system_ext/lib/libavenhancements.so:
#      ExtendedACodec::setupOmxVpp() crashes with SIGSEGV inside LWOmxNode::freeNode() on PCHM30's Android 11
#      OMX media.codec HAL whenever any app (e.g. Bilibili) configures hardware video decoding (OMX.qcom.video.decoder.*).
#      Stubbing setupOmxVpp() -> return 0 cleanly skips incompatible QTI VPP while keeping full hardware OMX video decoding!
echo "=== Patching libavenhancements.so (64-bit & 32-bit) ExtendedACodec::setupOmxVpp (fixes hardware video decode SIGSEGV) ==="
python3 - "$SYSEXT_DIR/lib64/libavenhancements.so" "$SYSEXT_DIR/lib/libavenhancements.so" <<'PY'
import os, struct, sys

SYM = "_ZN7android14ExtendedACodec11setupOmxVppERKNS_2spINS_8AMessageEEE"

def patch_elf64(path):
    if not os.path.isfile(path):
        print(f"  [WARN] 64-bit {path} not present, skipping")
        return
    d = bytearray(open(path, "rb").read())
    e_shoff = struct.unpack_from("<Q", d, 40)[0]
    e_shentsize, e_shnum = struct.unpack_from("<HH", d, 58)
    shs = [struct.unpack_from("<IIQQQQIIQQ", d, e_shoff + i * e_shentsize) for i in range(e_shnum)]
    for sh in shs:
        if sh[1] in (2, 11):
            sym_off, sym_sz, sym_link, sym_ent = sh[4], sh[5], sh[6], sh[9]
            str_off = shs[sym_link][4]
            for off in range(sym_off, sym_off + sym_sz, sym_ent):
                st_name, st_info, st_other, st_shndx, st_val, st_size = struct.unpack_from("<IBBHQQ", d, off)
                end = d.find(b"\x00", str_off + st_name)
                name = d[str_off + st_name:end].decode("ascii", "ignore")
                if name == SYM and st_val > 0:
                    s = shs[st_shndx]
                    foff = s[4] + (st_val - s[3])
                    d[foff:foff + 8] = struct.pack("<II", 0x52800000, 0xd65f03c0)  # mov w0, #0; ret
                    open(path, "wb").write(d)
                    print(f"  [PASS] Patched 64-bit {path} {SYM} @ va=0x{st_val:x} foff=0x{foff:x} -> mov w0,#0; ret")
                    return
    print(f"  [WARN] Symbol {SYM} not found in {path}, skipping")

def patch_elf32(path):
    if not os.path.isfile(path):
        print(f"  [WARN] 32-bit {path} not present, skipping")
        return
    d = bytearray(open(path, "rb").read())
    e_shoff = struct.unpack_from("<I", d, 32)[0]
    e_shentsize, e_shnum = struct.unpack_from("<HH", d, 46)
    shs = [struct.unpack_from("<IIIIIIIIII", d, e_shoff + i * e_shentsize) for i in range(e_shnum)]
    for sh in shs:
        if sh[1] in (2, 11):
            sym_off, sym_sz, sym_link, sym_ent = sh[4], sh[5], sh[6], sh[9]
            str_off = shs[sym_link][4]
            for off in range(sym_off, sym_off + sym_sz, sym_ent):
                st_name, st_val, st_size, st_info, st_other, st_shndx = struct.unpack_from("<IIIBBH", d, off)
                end = d.find(b"\x00", str_off + st_name)
                name = d[str_off + st_name:end].decode("ascii", "ignore")
                if name == SYM and st_val > 0:
                    is_thumb = bool(st_val & 1)
                    va = st_val & ~1
                    s = shs[st_shndx]
                    foff = s[4] + (va - s[3])
                    if is_thumb:
                        d[foff:foff + 4] = struct.pack("<HH", 0x2000, 0x4770)  # movs r0, #0; bx lr
                    else:
                        d[foff:foff + 8] = struct.pack("<II", 0xe3a00000, 0xe12fff1e)  # mov r0, #0; bx lr
                    open(path, "wb").write(d)
                    print(f"  [PASS] Patched 32-bit {path} {SYM} @ va=0x{va:x} foff=0x{foff:x} thumb={is_thumb}")
                    return
    print(f"  [WARN] Symbol {SYM} not found in {path}, skipping")

patch_elf64(sys.argv[1])
patch_elf32(sys.argv[2])
PY
chmod 0644 "$SYSEXT_DIR/lib64/libavenhancements.so" 2>/dev/null || true
chmod 0644 "$SYSEXT_DIR/lib/libavenhancements.so" 2>/dev/null || true

# 6.9g Fix Wi-Fi Hotspot / Tethering auto-off on Linux 4.14 (/system/bin/netd posix_spawnattr_setflags)
# Android 17 netd passes POSIX_SPAWN_CLOEXEC_DEFAULT (0x100) | POSIX_SPAWN_USEVFORK (0x40) = 0x140 when
# spawning /system/bin/dnsmasq. Bionic ApplyAttrs() implements 0x100 via close_range(3, ~0U, CLOSE_RANGE_CLOEXEC)
# (Linux 5.11 syscall #436), which returns -ENOSYS on Linux 4.14 and makes the child _exit(127) before execve(dnsmasq).
# Strip 0x100 (0x140 -> 0x40); netd already creates its own pipes/sockets with O_CLOEXEC.
echo "=== Patching /system/bin/netd posix_spawnattr_setflags (0x140 -> 0x40, fixes Wi-Fi Hotspot on Linux 4.14) ==="
python3 - "$SYS_DIR/bin/netd" <<'PY_NETD'
import pathlib, struct, sys
p = pathlib.Path(sys.argv[1])
buf = bytearray(p.read_bytes())
hits = []
for off in range(4, len(buf) - 12, 4):
    if struct.unpack_from("<I", buf, off)[0] == 0x52802801:  # mov w1, #0x140
        prev_i = struct.unpack_from("<I", buf, off - 4)[0]
        next_i = struct.unpack_from("<I", buf, off + 4)[0]
        next2_i = struct.unpack_from("<I", buf, off + 8)[0]
        # add x0, sp, #imm  &&  bl posix_spawnattr_setflags  &&  cbz w0, ...
        if (prev_i & 0xFFC003FF) == 0x910003E0 and (next_i & 0xFC000000) == 0x94000000 and (next2_i & 0xFF00001F) == 0x34000000:
            hits.append(off)
if len(hits) == 1:
    off = hits[0]
    struct.pack_into("<I", buf, off, 0x52800801)  # mov w1, #0x40
    p.write_bytes(buf)
    print(f"  [PASS] Patched /system/bin/netd @ 0x{off:x}: mov w1, #0x140 -> mov w1, #0x40 (fixes dnsmasq/Hotspot)")
else:
    print(f"  [INFO] netd posix_spawnattr_setflags(0x140) hits={[hex(x) for x in hits]} (Android 16 netd may not use 0x140; no patch needed)")
PY_NETD
chmod 0755 "$SYS_DIR/bin/netd"

# 6.10 Deduplicate property_contexts / service_contexts / hwservice_contexts against frozen Android 11 vendor
echo "=== Deduplicating SELinux property/service/hwservice contexts against frozen PCHM30 vendor ==="
python3 - "$WORK/merged" "$ASSETS_DIR/selinux" <<'PY'
from pathlib import Path
import sys

root = Path(sys.argv[1])
vdir = Path(sys.argv[2])

def load_keys(path: Path) -> set[str]:
    keys = set()
    if not path.is_file():
        return keys
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        s = line.strip()
        if not s or s.startswith("#"):
            continue
        parts = s.split()
        if parts:
            keys.add(parts[0])
    return keys

def dedup_context_family(kind: str, vendor_file: Path, target_files: list[Path]):
    vendor_keys = load_keys(vendor_file)
    seen = set(vendor_keys)
    total_removed = 0
    print(f"  [{kind}] Loaded {len(vendor_keys)} frozen vendor keys from {vendor_file.name}")
    for tf in target_files:
        if not tf.is_file():
            continue
        lines = tf.read_text(encoding="utf-8", errors="replace").splitlines()
        out = []
        removed_here = []
        for line in lines:
            s = line.strip()
            if not s or s.startswith("#"):
                out.append(line)
                continue
            parts = s.split()
            key = parts[0]
            if key in seen:
                reason = "VENDOR" if key in vendor_keys else "DUP"
                out.append(f"# [OOS16-DEDUP-{reason}] {line}")
                removed_here.append((reason, key))
                continue
            seen.add(key)
            out.append(line)
        if removed_here:
            tf.write_text("\n".join(out) + "\n", encoding="utf-8")
            total_removed += len(removed_here)
            sample = ", ".join(f"{k}({r})" for r, k in removed_here[:12])
            more = f" ... (+{len(removed_here)-12} more)" if len(removed_here) > 12 else ""
            print(f"    {tf.relative_to(root)}: removed {len(removed_here)} collisions: {sample}{more}")
    print(f"  [{kind}] Total duplicate entries removed: {total_removed}")

def collect_context_files(suffix: str) -> list[Path]:
    ordered = [
        root / f"system/etc/selinux/plat_{suffix}",
        root / f"system/system_ext/etc/selinux/system_ext_{suffix}",
        root / f"system_ext/etc/selinux/system_ext_{suffix}",
        root / f"system/product/etc/selinux/product_{suffix}",
        root / f"product/etc/selinux/product_{suffix}",
    ]
    found = []
    seen_real = set()
    for p in ordered:
        if p.is_file():
            rp = p.resolve()
            if rp not in seen_real:
                seen_real.add(rp)
                found.append(p)
    for my_dir in sorted(root.glob("my_*")):
        if not my_dir.is_dir():
            continue
        for p in sorted(my_dir.rglob(f"*{suffix}*")):
            if p.is_file():
                rp = p.resolve()
                if rp not in seen_real:
                    seen_real.add(rp)
                    found.append(p)
    return found

dedup_context_family("property_contexts", vdir / "vendor_property_contexts", collect_context_files("property_contexts"))
dedup_context_family("service_contexts", vdir / "vendor_service_contexts", collect_context_files("service_contexts"))
dedup_context_family("hwservice_contexts", vdir / "vendor_hwservice_contexts", collect_context_files("hwservice_contexts"))
PY


echo "===== 7. APPLYING OXYGENOS 16 EX01 BUILD.PROP & MY_PRODUCT PATCHES ====="
python3 - "$WORK/merged" <<'PY'
from pathlib import Path
import re, sys

root = Path(sys.argv[1])
sys_prop = root / "system/build.prop"
my_prod_prop = root / "my_product/build.prop"
my_mani_prop = root / "my_manifest/build.prop"

remove_prefixes = (
    "ro.oplus.resolution",
    "ro.oplus.display.wm_size_resolution_switch.support",
    "ro.oplus.display.screenhole",
    "ro.oplus.display.colormode",
    "ro.display.underscreen.lightsensor",
    "ro.lcd.display.screen.underlightsensor",
    "ro.oplus.lcd.display.screen.underlightsensor",
    "ro.oplus.fusionlight",
    "ro.density.screenzoom",
    "ro.oplus.density.qhd_default",
    "ro.oplus.density.fhd_default",
    "ro.oplus.key.actionbutton",
    "ro.oplus.audio.",
    "ro.oplus.haptic",
    "ro.config.fold_disp",
    "persist.oplus.display.fold.support",
    "persist.oplus.software.alertslider.location",
    "persist.oplus.software.audio.right_volume_key",
    "persist.sys.oplus.wlan.atpc.qcom_use_iw",
    "persist.sys.pkwallet.support",
    "ro.dalvik.vm.enable_uffd_gc",
    "ro.bpf.kver_override",
    "persist.sys.fuse.passthrough.enable",
    "ro.sf.lcd_density",
    "ro.adb.secure",
    "ro.secure",
    "ro.debuggable",
    "ro.control_privapp_permissions",
    "ro.setupwizard.mode",
)

def patch_prop_file(path: Path, overrides: dict[str, str], strip_list: tuple[str, ...]):
    if not path.exists():
        return
    lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    out = []
    seen = set()
    for line in lines:
        s = line.strip()
        if s and not s.startswith("#") and "=" in s:
            k = s.split("=", 1)[0].strip()
            if any(k == p or k.startswith(p) for p in strip_list) and k not in overrides:
                continue
            if k in overrides:
                if k not in seen:
                    out.append(f"{k}={overrides[k]}")
                    seen.add(k)
                continue
        out.append(line)
    for k, v in overrides.items():
        if k not in seen:
            out.append(f"{k}={v}")
    path.write_text("\n".join(out) + "\n", encoding="utf-8")

for bp in root.rglob("build.prop"):
    patch_prop_file(
        bp,
        overrides={
            "ro.oplus.radio.global_regionlock.enabled": "false",
            "persist.sys.radio.global_regionlock.allcheck": "false",
            "ro.oplus.radio.checkservice": "false",
        },
        strip_list=remove_prefixes,
    )

# Detect donor OxygenOS regionmark & pipeline.region (preserve Global/EX/NA OxygenOS identity!)
donor_regionmark = "NA"
donor_pipeline = "NA"
donor_oplusrom = "V16.0.0"
donor_oplusrom_disp = "16.0"
for cand_name in ("my_region", "my_manifest", "my_product", "my_stock"):
    mp = root / cand_name / "build.prop"
    if not mp.is_file():
        continue
    for l in mp.read_text(encoding="utf-8", errors="replace").splitlines():
        if "=" not in l or l.strip().startswith("#"):
            continue
        k, v = [x.strip() for x in l.split("=", 1)]
        if k == "ro.vendor.oplus.regionmark" and v:
            donor_regionmark = v
        elif k == "ro.oplus.pipeline.region" and v:
            donor_pipeline = v
        elif k == "ro.build.version.oplusrom" and v:
            donor_oplusrom = v
        elif k == "ro.build.version.oplusrom.display" and v:
            donor_oplusrom_disp = v
print(f"  [INFO] Preserved OxygenOS regionmark={donor_regionmark}, pipeline={donor_pipeline}, oplusrom={donor_oplusrom} ({donor_oplusrom_disp})")

fp_str = "OPPO/PCHM30/OP4A54:16/BP2A.250605.031.A3/1603500000000:user/release-keys"

patch_prop_file(
    sys_prop,
    overrides={
        "ro.bpf.kver_override": "5.15.148",
        "ro.dalvik.vm.enable_uffd_gc": "false",
        "persist.sys.fuse.passthrough.enable": "true",
        "ro.sf.lcd_density": "280",
        "ro.oplus.density.fhd_default": "280",
        "ro.oplus.density.qhd_default": "280",
        "ro.density.screenzoom.fdh": "240,280,320",
        "ro.density.screenzoom.qdh": "240,280,320",
        "persist.sys.display.density": "280",
        "persist.sys.display.user_density": "280",
        "persist.sys.saupwk_test": "1",
        "persist.sys.saupwk_en": "0",
        "persist.sys.pkwallet.support": "false",
        "debug.sf.oplus_display_trace.enable": "0",
        "debug.sf.auto_latch_unsignaled": "1",
        "ro.product.property_source_order": "product,system_ext,system,odm,vendor",
        "ro.product.brand": "OnePlus",
        "ro.product.brand.sub": "OnePlus",
        "ro.product.manufacturer": "OnePlus",
        "ro.product.model": "PCHM30",
        "ro.product.device": "OP4A54",
        "ro.product.name": "PCHM30",
        "ro.product.system.brand": "OnePlus",
        "ro.product.system.manufacturer": "OnePlus",
        "ro.product.system.model": "PCHM30",
        "ro.product.system.device": "OP4A54",
        "ro.product.system.name": "PCHM30",
        "ro.system.build.fingerprint": fp_str,
        "ro.build.fingerprint": fp_str,
        "ro.build.version.opporom": donor_oplusrom,
        "ro.rom.version": donor_oplusrom,
        "ro.vendor.oplus.regionmark": donor_regionmark,
        "ro.oplus.pipeline.region": donor_pipeline,
        "ro.setupwizard.mode": "DISABLED",
        "ro.product.locale": "zh-CN",
        "ro.debuggable": "1",
        "ro.secure": "0",
        "ro.adb.secure": "0",
        "persist.service.adb.enable": "1",
        "persist.service.debuggable": "1",
        "persist.sys.assert.panic": "false",
        "persist.adb.notify": "0",
        "persist.sys.usb.config": "mtp,adb",
        "persist.sys.disable_rescue": "true",
        "persist.sys.oplus.anim_level": "1",
        "ro.control_privapp_permissions": "log",
        "ro.mediaserver.64b.enable": "true",
    },
    strip_list=(),
)

for se_cand in (root / "system_ext/etc/build.prop", root / "system/system_ext/etc/build.prop"):
    if se_cand.is_file():
        patch_prop_file(
            se_cand,
            overrides={
                "ro.product.system_ext.brand": "OnePlus",
                "ro.product.system_ext.manufacturer": "OnePlus",
                "ro.product.system_ext.model": "PCHM30",
                "ro.product.system_ext.device": "OP4A54",
                "ro.product.system_ext.name": "PCHM30",
                "ro.system_ext.build.fingerprint": fp_str,
            },
            strip_list=(),
        )
        break

patch_prop_file(
    my_prod_prop,
    overrides={
        "ro.sf.lcd_density": "280",
        "ro.oplus.density.fhd_default": "280",
        "ro.oplus.density.qhd_default": "280",
        "ro.density.screenzoom.fdh": "240,280,320",
        "ro.density.screenzoom.qdh": "240,280,320",
        "persist.sys.oplus.anim_level": "1",
        "persist.nfc.smartcard.recorder.enable": "false",
        "persist.nfc.vendor_debug_enabled": "false",
        "persist.nfc.snoop_log_mode": "filtered",
    },
    strip_list=(),
)

donor_display_show = "PCHM30_16.0.3.500(EX01)"
if my_mani_prop.is_file():
    for _l in my_mani_prop.read_text(encoding="utf-8", errors="replace").splitlines():
        if _l.startswith("ro.build.display.id.show="):
            _v = _l.split("=", 1)[1].strip()
            donor_display_show = re.sub(r"^[A-Za-z0-9]+_", "PCHM30_", _v) if "_" in _v else f"PCHM30_{_v}"
            break
print(f"  [INFO] Derived display version: {donor_display_show}")

patch_prop_file(
    my_mani_prop,
    overrides={
        "ro.oppo.market.name": "OPPO A11x (OxygenOS 16)",
        "ro.vendor.oplus.market.name": "OPPO A11x (OxygenOS 16)",
        "ro.product.model": "PCHM30",
        "ro.product.device": "PCHM30",
        "ro.build.display.id.show": donor_display_show,
    },
    strip_list=(),
)

prod_prop = None
for cand in (
    root / "system/product/etc/build.prop",
    root / "product/etc/build.prop",
    root / "system/product/build.prop",
    root / "product/build.prop",
):
    if cand.is_file():
        prod_prop = cand
        break
assert prod_prop is not None, "[FATAL] Could not find product build.prop!"

allow_merge_prefixes = (
    "ro.oplus.",
    "ro.oppo.",
    "ro.rom.",
    "ro.build.version.oplusrom",
    "ro.build.oplus_nv_id",
    "ro.display.brightness.",
    "persist.sys.oplus.",
)

skip_merge_prefixes = (
    "ro.oplus.display.screenhole",
    "ro.oplus.lcd.display.screen.underlightsensor",
    "ro.oplus.fusionlight",
    "ro.oplus.resolution",
    "ro.oplus.density.",
    "ro.oplus.key.actionbutton",
    "ro.oplus.audio.",
    "ro.oplus.haptic",
    "ro.oplus.radio.dual_nr",
    "ro.oplus.radio.auto_nr",
    "ro.oplus.radio.sub_slot_support_sa",
    "persist.sys.oplus.radio.default_sa",
    "ro.oplus.display.wm_size_resolution_switch",
)

existing_keys = set()
for l in prod_prop.read_text(encoding="utf-8", errors="replace").splitlines():
    s = l.strip()
    if s and not s.startswith("#") and "=" in s:
        existing_keys.add(s.split("=", 1)[0].strip())

merged_kv = {}
for my_name in ("my_product", "my_stock", "my_heytap", "my_region", "my_carrier", "my_bigball", "my_engineering", "my_manifest"):
    mp = root / my_name / "build.prop"
    if not mp.is_file():
        continue
    for l in mp.read_text(encoding="utf-8", errors="replace").splitlines():
        s = l.strip()
        if not s or s.startswith("#") or "=" not in s:
            continue
        k, v = s.split("=", 1)
        k, v = k.strip(), v.strip()
        if not k or k in existing_keys:
            continue
        if not any(k == p or k.startswith(p) for p in allow_merge_prefixes):
            continue
        if any(k == p or k.startswith(p) for p in skip_merge_prefixes):
            continue
        merged_kv[k] = v

merged_kv["ro.build.version.oplusrom"] = donor_oplusrom
merged_kv["ro.build.version.oplusrom.display"] = donor_oplusrom_disp
merged_kv["ro.build.display.id.show"] = donor_display_show
merged_kv["ro.oppo.market.name"] = "OPPO A11x (OxygenOS 16)"
merged_kv["ro.vendor.oplus.market.name"] = "OPPO A11x (OxygenOS 16)"
merged_kv["ro.oplus.radio.lte_rsrp_thresholds"] = "-126,-121,-114,-105,-44"
merged_kv["ro.display.brightness.brightness.mode"] = "1"
merged_kv["ro.sf.lcd_density"] = "280"
merged_kv["ro.oplus.density.fhd_default"] = "280"
merged_kv["ro.oplus.density.qhd_default"] = "280"
merged_kv["ro.density.screenzoom.fdh"] = "240,280,320"
merged_kv["ro.density.screenzoom.qdh"] = "240,280,320"
merged_kv["persist.sys.display.density"] = "280"
merged_kv["persist.sys.display.user_density"] = "280"
merged_kv["persist.sys.saupwk_test"] = "1"
merged_kv["persist.sys.saupwk_en"] = "0"
merged_kv["persist.sys.pkwallet.support"] = "false"
merged_kv["persist.traced.enable"] = "0"
merged_kv["persist.sys.midasd.enable"] = "0"
merged_kv["persist.oplus.display.pixelworks"] = "0"
merged_kv["persist.oplus.display.vrr"] = "0"
merged_kv["persist.oplus.display.vrr.adfr"] = "0"
merged_kv["persist.oplus.display.vrr.pdfr"] = "0"
merged_kv["sys.display.vrr.vote.support"] = "0"
merged_kv["ro.surface_flinger.enable_frame_rate_override"] = "false"
merged_kv["persist.sys.horae.enable"] = "0"
merged_kv["dalvik.vm.usap_pool_enabled"] = "true"
merged_kv["sys.usap.enable"] = "true"
merged_kv["aaudio.mmap_policy"] = "1"
merged_kv["aaudio.mmap_exclusive_policy"] = "1"
merged_kv["ro.audio.spatializer_enabled"] = "false"
merged_kv["persist.bluetooth.spatial_audio_support"] = "false"
merged_kv["persist.sys.force_sw_gles"] = "0"
merged_kv["debug.sf.hw"] = "1"
merged_kv["debug.egl.hw"] = "1"
merged_kv["persist.sys.feature.uhdr.support"] = "false"
merged_kv["persist.sys.feature.localhdr_version"] = "0"
merged_kv["persist.sys.feature.hdr_vision_app"] = "0"
merged_kv["persist.sys.feature.dolby_vision"] = "0"
merged_kv["persist.sys.feature.dolby_vision_app"] = "0"
merged_kv["persist.sys.wallpaperanimation.enable"] = "false"
merged_kv["persist.sys.oplus.nandswap"] = "false"
merged_kv["persist.sys.oplus.nandswap.condition"] = "false"
merged_kv["persist.sys.oplus.hybridswap_app_memcg"] = "false"
merged_kv["persist.sys.oplus.hybridswap_app_uid_memcg"] = "false"

prod_identity = {
    "ro.product.brand": "OnePlus",
    "ro.product.brand.sub": "OnePlus",
    "ro.product.manufacturer": "OnePlus",
    "ro.product.model": "PCHM30",
    "ro.product.device": "OP4A54",
    "ro.product.name": "PCHM30",
    "ro.product.product.brand": "OnePlus",
    "ro.product.product.manufacturer": "OnePlus",
    "ro.product.product.model": "PCHM30",
    "ro.product.product.device": "OP4A54",
    "ro.product.product.name": "PCHM30",
    "ro.product.build.fingerprint": fp_str,
    "ro.build.fingerprint": fp_str,
    "ro.build.version.opporom": donor_oplusrom,
    "ro.rom.version": donor_oplusrom,
    "ro.vendor.oplus.regionmark": donor_regionmark,
    "ro.oplus.pipeline.region": donor_pipeline,
    "ro.setupwizard.mode": "DISABLED",
    "ro.product.locale": "zh-CN",
}

forbidden = ("ro.vendor.api_level", "ro.product.first_api_level", "ro.vendor.gpu.available_frequencies", "ro.vendor.dynamic.single.sim")
for fk in forbidden:
    assert fk not in merged_kv and fk not in prod_identity, f"[FATAL] Forbidden donor property leaked: {fk}"

conflict_keys = (
    "persist.oplus.display.pixelworks",
    "persist.oplus.display.vrr",
    "persist.oplus.display.vrr.adfr",
    "persist.oplus.display.vrr.pdfr",
    "sys.display.vrr.vote.support",
    "ro.surface_flinger.enable_frame_rate_override",
    "persist.sys.horae.enable",
    "dalvik.vm.usap_pool_enabled",
    "sys.usap.enable",
    "dalvik.vm.extra-opts",
    "persist.sys.force_sw_gles",
    "debug.sf.hw",
    "debug.egl.hw",
    "aaudio.mmap_policy",
    "aaudio.mmap_exclusive_policy",
    "ro.audio.spatializer_enabled",
    "persist.bluetooth.spatial_audio_support",
    "persist.sys.feature.uhdr.support",
    "persist.sys.feature.localhdr_version",
    "persist.sys.feature.hdr_vision_app",
    "persist.sys.feature.dolby_vision",
    "persist.sys.feature.dolby_vision_app",
    "persist.sys.wallpaperanimation.enable",
    "persist.sys.oplus.nandswap",
    "persist.sys.oplus.nandswap.condition",
    "persist.sys.oplus.hybridswap_app_memcg",
    "persist.sys.oplus.hybridswap_app_uid_memcg",
)
for other_bp in root.rglob("build.prop"):
    if other_bp.is_file() and not other_bp.is_symlink() and other_bp != prod_prop:
        patch_prop_file(other_bp, overrides={}, strip_list=conflict_keys)
patch_prop_file(prod_prop, overrides={**prod_identity, **merged_kv}, strip_list=("dalvik.vm.extra-opts",))
print(f"  [PASS] Merged {len(merged_kv)} allowlisted /my_* properties + OxygenOS 16 EX01 identity into {prod_prop.relative_to(root)}")
PY

# Symlink /system/etc/firmware/tp & /lib/firmware/tp -> /odm/firmware/tp for instant NT36525B touch FW load
mkdir -p "$SYS_DIR/etc/firmware"
ln -sfn /odm/firmware/tp "$SYS_DIR/etc/firmware/tp"
if [ -L "$WORK/merged/lib" ]; then
  mkdir -p "$SYS_DIR/lib/firmware"
  ln -sfn /odm/firmware/tp "$SYS_DIR/lib/firmware/tp"
else
  mkdir -p "$WORK/merged/lib/firmware"
  ln -sfn /odm/firmware/tp "$WORK/merged/lib/firmware/tp"
fi
echo "  [PASS] Linked firmware/tp -> /odm/firmware/tp"

# Calibrate OxygenOS 16 LCD brightness table for PCHM30 panel0-backlight (max_brightness=2047)
echo "=== Calibrating OxygenOS 16 brightness tables for PCHM30 LCD (max=2047) ==="
python3 - "$SYSEXT_DIR/etc/display_brightness_config_default.xml" "$WORK/merged/my_product/vendor/etc" <<'PY'
import sys, re
from pathlib import Path

rows = []
for i in range(2048):
    if i == 0:
        hw, nits = 0, 0.0
    else:
        frac = i / 2047.0
        hw = max(1, min(4095, round((frac ** 1.35) * 4095)))
        nits = 2.0 + 498.0 * (hw / 4095.0)
    rows.append(f"        <level>{i},{hw},{nits:.3f},1.00000</level>")

new_table = '    <brightness_table max="2047" min="16">\n' + "\n".join(rows) + "\n    </brightness_table>"

targets = [Path(sys.argv[1])]
vdir = Path(sys.argv[2])
if vdir.is_dir():
    targets.extend(sorted(vdir.glob("display_brightness_config*.xml")))

for p in targets:
    if not p.is_file():
        continue
    s = p.read_text(encoding="utf-8", errors="replace")
    if "<brightness_table" not in s:
        continue
    updated, cnt = re.subn(r"\s*<brightness_table\b[^>]*>.*?</brightness_table>", "\n" + new_table, s, flags=re.S)
    if cnt >= 1:
        p.write_text(updated, encoding="utf-8")
        print(f"  [PASS] Calibrated {p.name}: max=2047, min=16, 2048 steps")
PY

# Remove donor-specific display/cutout/round-corner/FOD overlay APKs
if [ -d "$WORK/merged/my_product/overlay" ]; then
  echo "=== Checking my_product/overlay APKs ==="
  ls -la "$WORK/merged/my_product/overlay"
  find "$WORK/merged/my_product/overlay" -maxdepth 2 \( \
    -iname '*cutout*' -o -iname '*display*round*' -o -iname '*display.product*' \
    -o -iname '*SystemUIResOverlay.*' -o -iname 'SystemUIFingerprintRes_*' \
  \) -print -delete 2>/dev/null || true
fi

# Dynamically scale OxygenOS 16 bootanimation desc.txt to PCHM30 720x1600 (keep ZIP_STORED!)
if [ -d "$WORK/merged/my_product/media/bootanimation" ]; then
  echo "=== Adapting OxygenOS 16 bootanimation for 720x1600 ==="
  python3 - "$WORK/merged/my_product/media/bootanimation" "$SYS_DIR/media/bootanimation" <<'PY'
import sys, zipfile, re, shutil
from pathlib import Path

src_dir = Path(sys.argv[1])
fallback_dir = Path(sys.argv[2])
fallback_dir.mkdir(parents=True, exist_ok=True)

for name in ("bootanimation.zip", "rbootanimation.zip"):
    zp = src_dir / name
    if not zp.is_file():
        continue
    tmp = zp.with_suffix(".tmp.zip")
    with zipfile.ZipFile(zp, "r") as zin, zipfile.ZipFile(tmp, "w", compression=zipfile.ZIP_STORED) as zout:
        for info in zin.infolist():
            data = zin.read(info.filename)
            if info.filename == "desc.txt":
                txt = data.decode("utf-8", errors="replace")
                lines = txt.splitlines()
                new_lines = []
                for idx, l in enumerate(lines):
                    if idx == 0:
                        m_g = re.match(r"^g\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)(.*)$", l.strip())
                        m_std = re.match(r"^(\d+)\s+(\d+)\s+(\d+)(.*)$", l.strip())
                        if m_g:
                            dw, dh, dx, dy, fps, rest = int(m_g.group(1)), int(m_g.group(2)), int(m_g.group(3)), int(m_g.group(4)), m_g.group(5), m_g.group(6)
                            scale = 720.0 / max(dw, 1)
                            nw = 720
                            nh = max(16, round(dh * scale))
                            nx = round(dx * scale)
                            ny = round(dy * scale)
                            l = f"g {nw} {nh} {nx} {ny} {fps}{rest}"
                        elif m_std:
                            fps, rest = m_std.group(3), m_std.group(4)
                            l = f"720 1600 {fps}{rest}"
                    new_lines.append(l)
                new_txt = "\n".join(new_lines) + "\n"
                print(f"  [{name}] desc.txt updated:\n{new_txt.strip()}")
                data = new_txt.encode("utf-8")
            zi = zipfile.ZipInfo(info.filename, date_time=info.date_time)
            zi.compress_type = zipfile.ZIP_STORED
            zout.writestr(zi, data)
    shutil.move(str(tmp), str(zp))
    zp.chmod(0o644)
    shutil.copy2(str(zp), str(fallback_dir / name))
    (fallback_dir / name).chmod(0o644)
PY
fi

echo "=== Post-debloat merged tree size (uncompressed) ==="
du -sh "$WORK/merged" "$WORK/merged"/* 2>/dev/null | sort -hr | head -n 20 | tee "$OUT_DIR/sizes-after-debloat.txt"

echo "===== 8. BUILDING MERGED SELINUX FILE_CONTEXTS & PACKING EROFS ====="
FC_MERGED="$WORK/merged_file_contexts"
: > "$FC_MERGED"
for fc in \
  "$SYS_DIR/etc/selinux/plat_file_contexts" \
  "$SYSEXT_DIR/etc/selinux/system_ext_file_contexts" \
  "$PROD_DIR/etc/selinux/product_file_contexts"; do
  if [ -f "$fc" ]; then
    echo "  Adding file_contexts: $fc"
    cat "$fc" >> "$FC_MERGED"
    echo "" >> "$FC_MERGED"
  fi
done
cat >> "$FC_MERGED" <<'EOF_MY_FC'
/my_product(/.*)?                              u:object_r:system_file:s0
/my_stock(/.*)?                                u:object_r:system_file:s0
/my_heytap(/.*)?                               u:object_r:system_file:s0
/my_region(/.*)?                               u:object_r:system_file:s0
/my_carrier(/.*)?                              u:object_r:system_file:s0
/my_engineering(/.*)?                          u:object_r:system_file:s0
/my_bigball(/.*)?                              u:object_r:system_file:s0
/my_manifest(/.*)?                             u:object_r:system_file:s0
/my_company(/.*)?                              u:object_r:system_file:s0
/my_preload(/.*)?                              u:object_r:system_file:s0
EOF_MY_FC

while IFS= read -r -d '' mfc; do
  echo "  Adding my_* file_contexts: $mfc"
  cat "$mfc" >> "$FC_MERGED"
  echo "" >> "$FC_MERGED"
done < <(find "$WORK/merged"/my_* -name '*file_contexts*' -type f -print0 2>/dev/null || true)

cat >> "$FC_MERGED" <<'EOF_FC'
/dev/ion                                       u:object_r:ion_device:s0
/vendor/overlay(/.*)?                          u:object_r:vendor_overlay_file:s0
/system_ext/bin/hw/pchm30-fingerprint-bridge   u:object_r:hal_fingerprint_default_exec:s0
/system_ext/bin/pchm30-linker32\.sh            u:object_r:system_file:s0
/system_ext/bin/pchm30-firstboot-oobe\.sh      u:object_r:system_file:s0
/system_ext/lib64/vendor\.pchm30\..*\.so       u:object_r:system_lib_file:s0
/system_ext/lib(/.*)?                          u:object_r:system_lib_file:s0
/product/lib(/.*)?                             u:object_r:system_lib_file:s0
/system_ext/etc/vintf/manifest/pchm30-fingerprint-bridge\.xml u:object_r:system_file:s0
/system_ext/etc/pchm30(/.*)?                   u:object_r:system_file:s0
/system_ext/etc/pchm30/fstab\.qcom             u:object_r:vendor_configs_file:s0
/system_ext/etc/pchm30/FrameworksResTarget\.apk u:object_r:vendor_overlay_file:s0
/system_ext/apex/com\.android\.vndk\.v30\.apex u:object_r:system_file:s0
EOF_FC

# Hard gate: ensure system_ext_file_contexts & product_file_contexts were NOT silently skipped (prevents warm-reboot audioserver/AudioService watchdog loop!)
for req_fc in \
  "$SYS_DIR/etc/selinux/plat_file_contexts" \
  "$SYSEXT_DIR/etc/selinux/system_ext_file_contexts" \
  "$PROD_DIR/etc/selinux/product_file_contexts"; do
  if [ ! -s "$req_fc" ]; then
    echo "[FATAL] Missing or empty required file_contexts: $req_fc" >&2
    exit 1
  fi
done
if ! grep -q "atlasservice_exec" "$FC_MERGED" || ! grep -q "mmlistservice_exec" "$FC_MERGED"; then
  echo "[FATAL] merged_file_contexts is missing atlasservice_exec / mmlistservice_exec!" >&2
  exit 1
fi
echo "  [PASS] Verified merged_file_contexts contains plat + system_ext + product rules ($(wc -l < "$FC_MERGED") lines)"

SYS_IMG="$OUT_DIR/system-oos16-erofs.img"
pack_erofs() {
  rm -f "$SYS_IMG"
  mkfs.erofs \
    -zlz4hc,9 \
    -T 1230768000 \
    --mount-point=/ \
    --file-contexts="$FC_MERGED" \
    "$SYS_IMG" "$WORK/merged"
}
pack_erofs

echo "===== 9. VERIFYING EROFS INTEGRITY & SIZE BUDGET ====="
IMG_BYTES="$(stat -c%s "$SYS_IMG")"
IMG_MIB=$((IMG_BYTES / 1024 / 1024))
echo "system-oos16-erofs.img (pass 1): ${IMG_BYTES} bytes (${IMG_MIB} MiB) | sda7 max: ${MAX_SYSTEM_BYTES} bytes (5220 MiB)"

# Auto-fit guard: NEVER drop PhoneManager / OShare / FileManager / Clock / Calculator / FindMyPhone / BaiduInput
if [ "$IMG_BYTES" -gt "$MAX_SYSTEM_BYTES" ]; then
  echo "[WARN] Exceeded sda7 budget by $(( (IMG_BYTES - MAX_SYSTEM_BYTES) / 1024 / 1024 )) MiB; auto-trimming optional extras..."
  for trim_pat in "Chrome" "Chrome-Stub" "*Weather*" "*Note*" "*Calendar*" "OnePlusWidget*"; do
    found="$(find "$WORK/merged"/my_*/del-app "$WORK/merged"/my_*/app "$PROD_DIR/app" "$PROD_DIR/priv-app" -maxdepth 2 -type d -iname "$trim_pat" 2>/dev/null || true)"
    if [ -n "$found" ]; then
      echo "  [AUTO-TRIM] $found"
      rm -rf $found
      pack_erofs
      IMG_BYTES="$(stat -c%s "$SYS_IMG")"
      IMG_MIB=$((IMG_BYTES / 1024 / 1024))
      echo "  -> repacked size: ${IMG_MIB} MiB (max 5220 MiB)"
      [ "$IMG_BYTES" -le "$MAX_SYSTEM_BYTES" ] && break
    fi
  done
fi

fsck.erofs "$SYS_IMG"
IMG_BYTES="$(stat -c%s "$SYS_IMG")"
IMG_MIB=$((IMG_BYTES / 1024 / 1024))
echo "system-oos16-erofs.img: ${IMG_BYTES} bytes (${IMG_MIB} MiB) | sda7 max: ${MAX_SYSTEM_BYTES} bytes (5220 MiB)"

if [ "$IMG_BYTES" -gt "$MAX_SYSTEM_BYTES" ]; then
  echo "[FATAL] system-oos16-erofs.img (${IMG_MIB} MiB) exceeds PCHM30 sda7 partition (5220 MiB)!"
  exit 1
fi

{
  echo "donor_url=$DONOR_URL"
  echo "system_erofs_bytes=$IMG_BYTES"
  echo "system_erofs_mib=$IMG_MIB"
  echo "pchm30_sda7_max_bytes=$MAX_SYSTEM_BYTES"
  echo "headroom_mib=$(( (MAX_SYSTEM_BYTES - IMG_BYTES) / 1024 / 1024 ))"
  echo "erofs_fsck=PASS"
} | tee "$OUT_DIR/build-report.txt"

echo "[PASS] system-oos16-erofs.img verified and fits cleanly inside PCHM30 sda7!"

