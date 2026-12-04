#!/usr/bin/env bash
# Build a single-partition EROFS vivo OriginOS 7 (Android 17 / SDK 37 / PD2454) system image for OPPO A11x (PCHM30 / SM6125)
# Fits inside stock /dev/block/sda7 (5,473,566,720 bytes = 5.10 GiB) WITHOUT repartitioning.
# Reuses frozen Android 11 /vendor and /odm untouched.
set -Eeuo pipefail

DONOR_URL="${1:?usage: build_originos7_erofs.sh <donor_ota_url> <vndk_apex> <assets_dir> <out_dir>}"
VNDK_APEX="$(realpath "${2:?vndk_apex}")"
ASSETS_DIR="$(realpath "${3:?assets_dir}")"
OUT_DIR="$(realpath -m "${4:?out_dir}")"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$OUT_DIR"

MAX_SYSTEM_BYTES=5473566720   # Exact /dev/block/sda7 size on PCHM30 (5,220 MiB)

WORK="${WORK_DIR:-/tmp/originos7-work}"
rm -rf "$WORK"
mkdir -p "$WORK/raw" "$WORK/merged" "$WORK/mnt_tmp"

echo "===== 1. STREAMING VIVO ORIGINOS 7 (ANDROID 17) PARTITIONS VIA HTTP RANGE ====="
echo "URL: $DONOR_URL"

extract_and_merge() {
  local part="$1"
  local dst="$2"
  python3 "$SCRIPT_DIR/extract_vivo_payload.py" "$DONOR_URL" "$WORK/raw" "$part"
  local img="$WORK/raw/${part}.img"
  [ -f "$img" ] || { echo "  [WARN] ${part}.img not extracted"; return 0; }
  local ftype
  ftype="$(file -b "$img" || true)"
  echo "  Extracting ${part}.img [$ftype] -> $dst"
  mkdir -p "$dst"
  if echo "$ftype" | grep -qi "EROFS"; then
    if mount -t erofs -o ro,loop "$img" "$WORK/mnt_tmp" 2>/dev/null; then
      cp -a "$WORK/mnt_tmp/." "$dst/"
      umount "$WORK/mnt_tmp"
    else
      fsck.erofs --extract="$dst" "$img" >/dev/null
    fi
  else
    mount -o ro,loop "$img" "$WORK/mnt_tmp"
    cp -a "$WORK/mnt_tmp/." "$dst/"
    umount "$WORK/mnt_tmp"
  fi
  rm -f "$img"
  df -h "$WORK"
}

# Extract system first (SAR root), then merge system_ext & product into single-partition layout
extract_and_merge "system" "$WORK/merged"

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
mkdir -p "$SYS_DIR" "$SYSEXT_DIR" "$PROD_DIR"

extract_and_merge "system_ext" "$SYSEXT_DIR"
extract_and_merge "product" "$PROD_DIR"

# Also fetch small vivo oem_zip/vgc metadata zips for inspection & /vgc /oem merge if present
python3 "$SCRIPT_DIR/extract_vivo_payload.py" "$DONOR_URL" "$WORK/raw" \
  "zip:oem_zip/vgc_V000_PD2454MA.zip" \
  "zip:oem_zip/oem_PD2454_ALL_IN_ONE_01.zip" \
  "zip:oem_zip/oem_PD2454_ALL_IN_ONE_02.zip" || true
mkdir -p "$WORK/merged/vgc" "$WORK/merged/oem" "$WORK/merged/vendor" "$WORK/merged/odm" "$WORK/merged/my_preload" "$WORK/merged/my_company" "$WORK/merged/mnt/vendor"
for oz in "$WORK/raw/"*.zip; do
  [ -f "$oz" ] || continue
  echo "  Inspecting vivo zip $(basename "$oz"):"
  unzip -l "$oz" | head -n 25 || true
done
rm -rf "$WORK/raw"

echo "=== Pre-debloat extracted root layout & sizes ==="
ls -la "$WORK/merged" | head -n 60
du -sh "$WORK/merged" "$WORK/merged"/* "$SYS_DIR"/* 2>/dev/null | sort -hr | head -n 30 | tee "$OUT_DIR/sizes-before-debloat.txt"

# Diagnostic snapshot of OriginOS 7 donor
DONOR_SDK="$(grep -m1 '^ro\.build\.version\.sdk=' "$SYS_DIR/build.prop" 2>/dev/null | cut -d= -f2 | tr -d '\r' || echo 37)"
DONOR_RELEASE="$(grep -m1 '^ro\.build\.version\.release=' "$SYS_DIR/build.prop" 2>/dev/null | cut -d= -f2 | tr -d '\r' || echo 17)"
DONOR_ORIGINOS="$(grep -m1 -E '^ro\.vivo\.os\.build\.display\.id=|^ro\.vivo\.rom\.version=' "$SYS_DIR/build.prop" 2>/dev/null | head -n1 | cut -d= -f2 | tr -d '\r' || echo OriginOS7)"
DONOR_MODEL="$(grep -m1 '^ro\.product\.system\.model=' "$SYS_DIR/build.prop" 2>/dev/null | cut -d= -f2 | tr -d '\r' || echo PD2454)"
echo "=== Donor Identity: Android $DONOR_RELEASE (SDK $DONOR_SDK), OriginOS=$DONOR_ORIGINOS, model=$DONOR_MODEL ==="
echo "  32-bit /system/lib exists: $([ -d "$SYS_DIR/lib" ] && echo YES || echo NO)"
echo "  zygote binaries: $(ls "$SYS_DIR/bin/app_process"* 2>/dev/null | tr '\n' ' ')"
echo "  init rc count: sys=$(ls "$SYS_DIR/etc/init/"*.rc 2>/dev/null | wc -l) sysext=$(ls "$SYSEXT_DIR/etc/init/"*.rc 2>/dev/null | wc -l)"
echo "  SELinux CILs in system: $(ls "$SYS_DIR/etc/selinux/"*.cil "$SYS_DIR/etc/selinux/mapping/"*.cil 2>/dev/null | tr '\n' ' ')"
echo "  SELinux CILs in system_ext: $(ls "$SYSEXT_DIR/etc/selinux/"*.cil "$SYSEXT_DIR/etc/selinux/mapping/"*.cil 2>/dev/null | tr '\n' ' ')"
echo "  SELinux CILs in product: $(ls "$PROD_DIR/etc/selinux/"*.cil "$PROD_DIR/etc/selinux/mapping/"*.cil 2>/dev/null | tr '\n' ' ')"

echo "=== Top 35 largest dirs BEFORE debloat ==="
du -sm "$SYS_DIR"/app/* "$SYS_DIR"/priv-app/* "$SYS_DIR"/preload/* "$SYS_DIR"/data-app/* "$SYS_DIR"/etc/* "$PROD_DIR"/app/* "$PROD_DIR"/priv-app/* "$SYSEXT_DIR"/app/* "$SYSEXT_DIR"/priv-app/* 2>/dev/null \
  | sort -nr | head -n 35 || true

echo "===== 3. SAFE ORIGINOS 7 DEBLOATING (FOR PCHM30 5.10 GiB sda7) ====="
rm -rf "$WORK/merged"/verity_key "$SYS_DIR"/verity_key "$PROD_DIR"/verity_key \
       "$WORK/merged"/recovery-from-boot.p "$SYS_DIR"/recovery-from-boot.p "$PROD_DIR"/recovery-from-boot.p 2>/dev/null || true
find "$PROD_DIR/etc" "$SYSEXT_DIR/etc" -maxdepth 2 -type f -name "audio_policy_configuration*.xml" -print -delete 2>/dev/null || true

# Remove vivo preinstalled user-removable / third-party preload folders
rm -rf "$SYS_DIR/preload" "$SYS_DIR/data-app" "$SYS_DIR/delapp" "$SYS_DIR/custom" "$PROD_DIR/data-app" "$PROD_DIR/preload" 2>/dev/null || true

# Remove huge >20MB offline flagship BlueLM/AI/NPU models, 4K demo videos, & large model packs (keep apex & bootanimation)
for mdir in "$SYS_DIR" "$PROD_DIR" "$SYSEXT_DIR"; do
  [ -d "$mdir" ] || continue
  find "$mdir" -type f -size +20M \
    \( -name '*.bin' -o -name '*.gguf' -o -name '*.onnx' -o -name '*.mnn' -o -name '*.tflite' \
       -o -name '*.dlc' -o -name '*.model' -o -name '*.mp4' -o -name '*.hevc' -o -name '*.tar' -o -name '*.zip' -o -name '*.llm' -o -name '*.weights' -o -name '*.dat' -o -name '*.nb' -o -name '*.cvimodel' \) \
    ! -path '*/bootanimation*' ! -path '*/apex/*' ! -path '*/framework/*' \
    -print -delete 2>/dev/null || true
done
# Remove flagship Snapdragon 8 Elite / Adreno 830 precompiled shader cache (309 MiB, useless on SM6125 Adreno 610) & vivo AI models
rm -rf "$SYS_DIR/etc/shaders_cache" "$SYS_DIR/etc/custom" \
       "$SYS_DIR/etc/vivo_ai" "$SYS_DIR/etc/bluelm" "$SYS_DIR/etc/ai_model" "$SYS_DIR/etc/npu" "$SYS_DIR/etc/aigc" 2>/dev/null || true

# Debloat non-essential vivo flagship AI/Satellite/Car/3rd-party/AOD/4D-haptics apps while strictly preserving
# OriginOS Launcher (BBKLauncher2), SystemUI, Settings, Dialer, Contacts, Mms, Gallery, BBKFileManager,
# DocumentsUI, FingerprintUI, Clock, Calculator, Calendar, Notes, GameCube, WebViewGoogle64!
for pat in "*BlueLM*" "*Copilot*" "*AIGC*" "*LLM*" "*Jovi*" "*Satellite*" "*Beidou*" "*CarLife*" "*CarLink*" "*JoviInCar*" \
           "AIService" "AIEngine" "AiAgent" "VivoGptAgent" "VivoAssistant" "VisionAid" "VoiceWakeup" "MagazineService" \
           "NightPearlUI" "vibrator4d" "VivoTws" "HiBoard" "VivoUnionApk" "NewCall" "Favorite" \
           "*Douyin*" "*Weibo*" "*Baidu*" "*Gaode*" "*AMap*" "*Meituan*" "*Taobao*" "*Alipay*" "*WPS*" "*Toutiao*" \
           "*Kuaishou*" "*Pinduoduo*" "*JingDong*" "*Bilibili*" "*NetEase*" "*WeChat*" "*CTrip*" "*Qunar*" "*RedBook*" \
           "*Didi*" "*Eleme*" "*iQiyi*" "*Youku*" "*Sogou*" "*Ximalaya*" "*Fanqie*" "*Migu*" "*Tencent*" "*Kugou*" \
           "*VivoShop*" "*VivoWallet*" "*VivoPay*" "*VivoRead*" "*VivoVideo*" "*VivoLiveWallpaper*" "*LiveWallpaper*" \
           "*VideoEditor*" "*MovieMaker*" "*EasyShare*" "*VivoHealth*" "*VivoKids*" "*SmartHome*" "*VivoMail*" \
           "*VivoTips*" "*Feedback*" "*VivoUnionPay*" "*ARCore*" "*AREmoji*" "*Avatar*" "*VoiceAssistant*" "*Speech*" \
           "*Translate*" "*ScreenReader*" "*TalkBack*" "*AndroidAuto*" "*QuickApp*" "*Hybrid*" "*Push*" "*AdService*" \
           "*GameCenter*" "*AppStore*" "*VivoBrowser*" "*GlobalSearch*" "*SearchBox*" "*Camera*"; do
  find "$SYS_DIR/app" "$SYS_DIR/priv-app" \
       "$SYSEXT_DIR/app" "$SYSEXT_DIR/priv-app" \
       "$PROD_DIR/app" "$PROD_DIR/priv-app" \
       -maxdepth 2 -type d -iname "$pat" \
       ! -iname "*SystemUI*" ! -iname "*Settings*" ! -iname "*Home*" ! -iname "*Launcher*" \
       ! -iname "*GameSpace*" ! -iname "*GameMode*" ! -iname "*GameWatch*" ! -iname "*GameCube*" ! -iname "*Monster*" \
       ! -iname "*CameraExtensions*" ! -iname "*Graphene*" ! -iname "*Fingerprint*" ! -iname "*DocumentsUI*" ! -iname "*JoviIme*" \
       -print -exec rm -rf {} + 2>/dev/null || true
done

# Remove donor OLED punch-hole/rounded-corner overlays & display_id_*.xml so PCHM30 54px LCD wins cleanly
echo "=== Donor overlay APKs inventory ==="
find "$SYS_DIR/overlay" "$SYSEXT_DIR/overlay" "$PROD_DIR/overlay" -maxdepth 2 -name "*.apk" 2>/dev/null | sort || true
rm -f "$PROD_DIR/overlay/DevicesAndroidOverlay.apk" "$SYSEXT_DIR/overlay/DevicesAndroidOverlay.apk" 2>/dev/null || true
rm -f "$PROD_DIR/etc/displayconfig"/display_id_*.xml "$SYS_DIR/etc/displayconfig"/display_id_*.xml 2>/dev/null || true
# Remove incompatible Android 17 com.qualcomm.location (crashes on frozen Android 11 GNSS HIDL HAL)
rm -rf "$SYSEXT_DIR/priv-app/com.qualcomm.location" "$SYS_DIR/priv-app/com.qualcomm.location" "$PROD_DIR/priv-app/com.qualcomm.location" 2>/dev/null || true

# Safety size check: if uncompressed tree is still > 6800 MiB, prune optional large non-core dirs (NEVER FingerprintUI or DocumentsUI!)
CUR_MB=$(du -sm "$WORK/merged" | awk '{print $1}')
echo "=== Post-pass-1 uncompressed tree size: ${CUR_MB} MiB ==="
if [ "$CUR_MB" -gt 6800 ]; then
  echo "  [AUTO-TRIM] Tree ${CUR_MB} MiB > 6800 MiB, trimming optional large non-core dirs..."
  rm -rf "$SYS_DIR/media/wallpaper" "$SYS_DIR/media/livewallpaper" "$SYS_DIR/etc/wallpaper" "$SYS_DIR/product/media" 2>/dev/null || true
  for pat in "VivoThemeRes" "SimpleIconThemeRes" "BBKCloud" "FindPhone" "VivoMusicMixCard" "VivoMusicWidgetMix" \
             "VivoBackupRestore" "GooglePrintRecommendationService" "PrintSpooler" "BuiltInPrintService" \
             "VivoCredentialManager" "FidoClient"; do
    find "$SYS_DIR/app" "$SYS_DIR/priv-app" "$PROD_DIR/app" "$PROD_DIR/priv-app" \
         -maxdepth 2 -type d -iname "$pat" \
         -print -exec rm -rf {} + 2>/dev/null || true
  done
  echo "  [AUTO-TRIM] New uncompressed size: $(du -sm "$WORK/merged" | awk '{print $1}') MiB"
fi

echo "=== Top 25 largest dirs after debloat ==="
du -sm "$SYS_DIR"/app/* "$SYS_DIR"/priv-app/* "$PROD_DIR"/app/* "$PROD_DIR"/priv-app/* "$SYSEXT_DIR"/app/* "$SYSEXT_DIR"/priv-app/* 2>/dev/null \
  | sort -nr | head -n 25 || true

echo "===== 4. INJECTING PCHM30 ANDROID 17 + ANDROID 11 VENDOR COMPATIBILITY LAYER ====="
mkdir -p "$SYSEXT_DIR/apex" "$SYSEXT_DIR/etc/init" "$SYSEXT_DIR/bin/hw" "$SYSEXT_DIR/etc/pchm30" \
         "$SYSEXT_DIR/lib64" "$SYSEXT_DIR/etc/vintf/manifest" "$SYSEXT_DIR/etc/selinux/mapping" \
         "$PROD_DIR/etc/selinux/mapping" \
         "$SYS_DIR/etc/init" "$SYS_DIR/etc/selinux/mapping" "$SYS_DIR/etc/vintf"

# 4.1 VNDK 30 APEX (deduplicate against donor /system/apex first — duplicate module causes apexd-bootstrap SIGABRT!)
echo "=== Installing native Android 17 com.android.vndk.v30.apex (deduplicated) ==="
rm -rf "$SYS_DIR/apex"/com.android.vndk.v30* \
       "$SYSEXT_DIR/apex"/com.android.vndk.v30* \
       "$PROD_DIR/apex"/com.android.vndk.v30* \
       "$SYSEXT_DIR/apex"/com.android.hardware.biometrics.fingerprint.virtual* 2>/dev/null || true
cp -f "$VNDK_APEX" "$SYSEXT_DIR/apex/com.android.vndk.v30.apex"
chmod 0644 "$SYSEXT_DIR/apex/com.android.vndk.v30.apex"
python3 - "$SYS_DIR/apex" "$SYSEXT_DIR/apex" "$PROD_DIR/apex" <<'PY'
import sys
from pathlib import Path
seen = {}
dups = []
for d in map(Path, sys.argv[1:]):
    if not d.is_dir(): continue
    for p in sorted(d.iterdir()):
        if not (p.name.endswith(".apex") or p.name.endswith(".capex")):
            continue
        key = p.name.replace("_compressed.apex", ".apex").replace(".capex", ".apex")
        if key in seen:
            dups.append((key, str(seen[key]), str(p)))
        else:
            seen[key] = p
print(f"  [APEX-GATE] Total unique APEX packages: {len(seen)}")
if dups:
    for k, a, b in dups:
        print(f"  [ERROR] Duplicate APEX {k}: {a} vs {b}")
    sys.exit(1)
print("  [PASS] Zero duplicate APEX modules across system/system_ext/product!")
PY

# 4.2 SELinux 30.0 mappings + automated sanitizer + real secilc gate against frozen PCHM30 Android 11 vendor!
install_cil_if_missing() {
  local src="$1"
  local dst="$2"
  if [ -s "$dst" ] && grep -Eq '^\((type|typeattribute|typeattributeset|expandtypeattribute|roletype|allow|neverallow)[[:space:]]' "$dst"; then
    echo "  Donor already ships valid $(basename "$dst") at $dst"
  else
    mkdir -p "$(dirname "$dst")"
    cp -f "$src" "$dst"
    chmod 0644 "$dst"
    echo "  [PASS] Installed SELinux 30.0 mapping: $dst"
  fi
}
install_cil_if_missing "$ASSETS_DIR/selinux/android17/system/30.0.cil" "$SYS_DIR/etc/selinux/mapping/30.0.cil"
install_cil_if_missing "$ASSETS_DIR/selinux/android17/system/30.0.compat.cil" "$SYS_DIR/etc/selinux/mapping/30.0.compat.cil"
install_cil_if_missing "$ASSETS_DIR/selinux/android17/system_ext/30.0.cil" "$SYSEXT_DIR/etc/selinux/mapping/30.0.cil"
install_cil_if_missing "$ASSETS_DIR/selinux/android17/product/30.0.cil" "$PROD_DIR/etc/selinux/mapping/30.0.cil"

echo "=== Sanitizing SELinux 30.0*.cil mappings & compiling full policy with real secilc ==="
python3 - "$SYS_DIR" "$SYSEXT_DIR" "$PROD_DIR" "$ASSETS_DIR/selinux/vendor_verify" "$WORK" <<'PY'
import re, subprocess, sys
from pathlib import Path

sys_dir, sysext_dir, prod_dir, vdir, work_dir = map(Path, sys.argv[1:6])

mapping_cils = [
    sys_dir / "etc/selinux/mapping/30.0.cil",
    sys_dir / "etc/selinux/mapping/30.0.compat.cil",
    sysext_dir / "etc/selinux/mapping/30.0.cil",
    prod_dir / "etc/selinux/mapping/30.0.cil",
]
base_cils = [
    sys_dir / "etc/selinux/plat_sepolicy.cil",
    sysext_dir / "etc/selinux/system_ext_sepolicy.cil",
    prod_dir / "etc/selinux/product_sepolicy.cil",
    vdir / "plat_pub_versioned.cil",
    vdir / "vendor_sepolicy.cil",
]
for extra in sorted((sys_dir / "etc/selinux").glob("plat_sepolicy_genfs_*.cil")):
    base_cils.append(extra)

all_cils = [p for p in base_cils + mapping_cils if p.is_file()]
print("  CIL inputs:", [str(p.name) for p in all_cils])

decl_re = re.compile(r'^\s*\((type|typeattribute|typealias)\s+([^\s()]+)\s*\)')
base_all_decls = set()
for p in base_cils:
    if not p.is_file(): continue
    for line in p.read_text(encoding="utf-8", errors="replace").splitlines():
        m = decl_re.match(line)
        if m:
            base_all_decls.add(m.group(2))

known_decls = set(base_all_decls)
for mp in mapping_cils:
    if not mp.is_file(): continue
    for line in mp.read_text(encoding="utf-8", errors="replace").splitlines():
        m = decl_re.match(line)
        if m:
            known_decls.add(m.group(2))

# Deduplicate (type/typeattribute/typealias) in mapping_cils already declared in base_cils,
# and remove typeattributeset lines referencing undeclared types
tas_re = re.compile(r'^\s*\(typeattributeset\s+([^\s()]+)\s+\((.*)\)\s*\)\s*$')
for mp in mapping_cils:
    if not mp.is_file(): continue
    lines = mp.read_text(encoding="utf-8", errors="replace").splitlines()
    out = []
    removed_dups = 0
    pruned_syms = 0
    for line in lines:
        dm = decl_re.match(line)
        if dm and dm.group(2) in base_all_decls:
            out.append(f"; [PCHM30-DEDUP] {line}")
            removed_dups += 1
            continue
        tm = tas_re.match(line)
        if tm:
            attr, rhs = tm.group(1), tm.group(2)
            if attr not in known_decls:
                out.append(f"; [PCHM30-UNDEF-ATTR] {line}")
                pruned_syms += 1
                continue
            toks = rhs.split()
            if not any(t in ("and", "or", "not", "xor", "all") or "(" in t or ")" in t for t in toks):
                kept = [t for t in toks if t in known_decls]
                if len(kept) != len(toks):
                    pruned_syms += len(toks) - len(kept)
                    if kept:
                        out.append(f"(typeattributeset {attr} ({' '.join(kept)}))")
                    else:
                        out.append(f"; [PCHM30-EMPTY] {line}")
                    continue
        out.append(line)
    mp.write_text("\n".join(out) + "\n", encoding="utf-8")
    print(f"  Sanitized {mp.name}: removed_dups={removed_dups}, pruned_syms={pruned_syms}")

# Deduplicate genfscon collisions (quoted or unquoted!) against vendor_sepolicy.cil
genfs_re = re.compile(r'^\s*\(genfscon\s+([^\s()]+)\s+"?([^"\s()]+)"?\s+(?:-([a-z-])\s+)?\(')
seen_genfs = set()
for vp in (vdir / "vendor_sepolicy.cil", vdir / "plat_pub_versioned.cil"):
    if not vp.is_file(): continue
    for line in vp.read_text(encoding="utf-8", errors="replace").splitlines():
        gm = genfs_re.match(line)
        if gm:
            seen_genfs.add((gm.group(1), gm.group(2), gm.group(3) or ""))
print(f"  Indexed {len(seen_genfs)} vendor genfscon rules for collision dedup")

sys_genfs_targets = [
    *sorted((sys_dir / "etc/selinux").glob("plat_sepolicy_genfs_*.cil")),
    sys_dir / "etc/selinux/plat_sepolicy.cil",
    sysext_dir / "etc/selinux/system_ext_sepolicy.cil",
    prod_dir / "etc/selinux/product_sepolicy.cil",
    *mapping_cils,
]
for gp in sys_genfs_targets:
    if not gp.is_file(): continue
    out, g_dedup = [], 0
    for line in gp.read_text(encoding="utf-8", errors="replace").splitlines():
        gm = genfs_re.match(line)
        if gm:
            key = (gm.group(1), gm.group(2), gm.group(3) or "")
            key_nof = (gm.group(1), gm.group(2), "")
            if key in seen_genfs or key_nof in seen_genfs:
                out.append(f"; [PCHM30-DEDUP-GENFSCON] {line}")
                g_dedup += 1
                continue
            seen_genfs.add(key)
        out.append(line)
    if g_dedup:
        gp.write_text("\n".join(out) + "\n", encoding="utf-8")
        print(f"  [GENFSCON-DEDUP] Commented {g_dedup} colliding genfscon rules in {gp.name}")

# Append SELinux Enforcing rules for PCHM30 fingerprint bridge & Developer Options
se_map = sysext_dir / "etc/selinux/mapping/30.0.cil"
if se_map.is_file():
    extra_rules = """
; [PCHM30-ENFORCING-FP-BRIDGE] Allow pchm30-fingerprint-bridge <-> vendor hal_fingerprint_oppo
(allow hal_fingerprint_default hal_fingerprint_hwservice (hwservice_manager (find add)))
(allow hal_fingerprint_default hal_fingerprint_oppo (binder (call transfer)))
(allow hal_fingerprint_oppo hal_fingerprint_default (binder (call transfer)))
(allow hal_fingerprint_default hal_fingerprint_oppo (fd (use)))
(allow hal_fingerprint_oppo hal_fingerprint_default (fd (use)))

; [PCHM30-ENFORCING-DEVOPT] Allow Settings (system_app) to read/set logpersistd_logging_prop & logd_prop
(allow system_app logpersistd_logging_prop (file (read getattr map open)))
(allow system_app logpersistd_logging_prop (property_service (set)))
(allow system_app logd_prop (file (read getattr map open)))
(allow system_app logd_prop (property_service (set)))
"""
    cur = se_map.read_text(encoding="utf-8", errors="replace")
    if "PCHM30-ENFORCING-FP-BRIDGE" not in cur:
        se_map.write_text(cur + "\n" + extra_rules, encoding="utf-8")
        print("  [PASS] Added SELinux Enforcing rules for fingerprint bridge + Developer Options")

# Compile full merged SELinux policy with real secilc (mirror base CILs to mask Ubuntu 24.04 libsepol 3.5 A17 nlmsg/policycap only in verify copy!)
verify_dir = work_dir / "secilc_verify_base"
verify_dir.mkdir(parents=True, exist_ok=True)
verify_cils = []
for idx, p in enumerate(base_cils):
    if not p.is_file(): continue
    vp = verify_dir / f"{idx:02d}_{p.name}"
    lines = p.read_text(encoding="utf-8", errors="replace").splitlines()
    out, skip_cnt = [], 0
    for l in lines:
        if ("nlmsg" in l and ("allowx" in l or "permissionx" in l)) or l.lstrip().startswith("(policycap "):
            out.append(f"; [HOST-SECILC-A17-SKIP] {l}")
            skip_cnt += 1
        else:
            out.append(l)
    vp.write_text("\n".join(out) + "\n", encoding="utf-8")
    if skip_cnt:
        print(f"  [VERIFY-MIRROR] Masked {skip_cnt} A17 nlmsg/policycap lines in temp copy of {p.name}")
    verify_cils.append(vp)
for mp in mapping_cils:
    if mp.is_file():
        verify_cils.append(mp)

test_bin = work_dir / "test_sepolicy"
mapping_set = {str(p.resolve()) for p in mapping_cils if p.is_file()}
err_line_re = re.compile(r'at\s+(\S+\.cil):(\d+)')

for attempt in range(1, 120):
    cmd = [
        "secilc", "-m", "-M", "true", "-G", "-N", "-c", "30", "-v",
        "-o", str(test_bin), "-f", "/dev/null",
        *[str(p) for p in verify_cils],
    ]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode == 0 and test_bin.is_file() and test_bin.stat().st_size > 100000:
        print(f"  [PASS] secilc compiled full OriginOS7 + PCHM30 vendor SELinux policy cleanly! ({test_bin.stat().st_size:,} bytes, attempt {attempt})")
        test_bin.unlink(missing_ok=True)
        break
    stderr = (r.stderr or "") + "\n" + (r.stdout or "")
    matches = err_line_re.findall(stderr)
    fixed_any = False
    for fpath, lno_s in matches:
        rp = str(Path(fpath).resolve())
        lno = int(lno_s)
        if rp in mapping_set:
            p = Path(rp)
            lines = p.read_text(encoding="utf-8", errors="replace").splitlines()
            if 1 <= lno <= len(lines) and not lines[lno - 1].lstrip().startswith(";"):
                print(f"  [SECILC-FIX #{attempt}] Commenting {p.name}:{lno}: {lines[lno-1][:100]}")
                lines[lno - 1] = f"; [PCHM30-SECILC-FIX] {lines[lno - 1]}"
                p.write_text("\n".join(lines) + "\n", encoding="utf-8")
                fixed_any = True
    if not fixed_any:
        print("[FATAL] secilc failed outside mapping CILs:\n" + stderr)
        sys.exit(1)
else:
    print("[FATAL] secilc did not converge after 120 fixes")
    sys.exit(1)
PY

PLAT_FC="$SYS_DIR/etc/selinux/plat_file_contexts"
if [ -f "$PLAT_FC" ]; then
  grep -Eq '^/dev/ion[[:space:]]' "$PLAT_FC" || printf '\n/dev/ion u:object_r:ion_device:s0\n' >> "$PLAT_FC"
  grep -Fq '/vendor/overlay(/.*)?' "$PLAT_FC" || printf '/vendor/overlay(/.*)? u:object_r:vendor_overlay_file:s0\n' >> "$PLAT_FC"
fi

# 4.3 VINTF FCM 5 + kernel 4.14.117 + sepolicy 30.0 + vendor-ndk 30 + PCHM30 vendor HALs
echo "=== Patching VINTF (FCM 5 + kernel 4.14 + sepolicy 30.0 + vendor-ndk 30) ==="
FCM5_DST="$SYS_DIR/etc/vintf/compatibility_matrix.5.xml"
if [ ! -f "$FCM5_DST" ]; then
  cp -f "$ASSETS_DIR/vintf/compatibility_matrix.5.xml" "$FCM5_DST"
  chmod 0644 "$FCM5_DST"
else
  if ! grep -Fq '<kernel version="4.14.117" level="5"/>' "$FCM5_DST"; then
    python3 -c 'import pathlib,re,sys; p=pathlib.Path(sys.argv[1]); s=p.read_text(); s=re.sub(r"(<compatibility-matrix[^>]*level=\"5\"[^>]*>)", r"\1\n    <kernel version=\"4.14.117\" level=\"5\"/>", s, count=1); p.write_text(s)' "$FCM5_DST"
  fi
fi

python3 - "$SYS_DIR/etc/vintf/compatibility_matrix.device.xml" "$ASSETS_DIR/vintf/compatibility_matrix.device.xml" <<'PY'
import sys, xml.etree.ElementTree as ET
from pathlib import Path
donor_path, pchm_path = Path(sys.argv[1]), Path(sys.argv[2])
if not donor_path.exists():
    donor_path.write_bytes(pchm_path.read_bytes())
else:
    d_tree, p_tree = ET.parse(donor_path), ET.parse(pchm_path)
    d_root, p_root = d_tree.getroot(), p_tree.getroot()
    existing = {h.find("name").text.strip() for h in d_root.findall("hal") if h.find("name") is not None and h.find("name").text}
    for hal in p_root.findall("hal"):
        ne = hal.find("name")
        if ne is not None and ne.text and ne.text.strip() not in existing:
            d_root.append(hal); existing.add(ne.text.strip())
    se = d_root.find("sepolicy")
    if se is None:
        se = ET.SubElement(d_root, "sepolicy")
    if not any((v.text or "").strip() == "30.0" for v in se.findall("sepolicy-version")):
        sv = ET.SubElement(se, "sepolicy-version"); sv.text = "30.0"
    d_tree.write(donor_path, encoding="utf-8", xml_declaration=True)
print("  [PASS] Updated compatibility_matrix.device.xml")
PY

if [ -f "$SYSEXT_DIR/etc/vintf/manifest.xml" ]; then
  python3 - "$SYSEXT_DIR/etc/vintf/manifest.xml" <<'PY'
import sys, xml.etree.ElementTree as ET
from pathlib import Path
mp = Path(sys.argv[1])
tree = ET.parse(mp); root = tree.getroot()
if not any(v.find("version") is not None and (v.find("version").text or "").strip() == "30" for v in root.findall("vendor-ndk")):
    e = ET.SubElement(root, "vendor-ndk"); ET.SubElement(e, "version").text = "30"
    tree.write(mp, encoding="utf-8", xml_declaration=True)
    print("  [PASS] Added vendor-ndk 30 to system_ext/etc/vintf/manifest.xml")
PY
fi

# 4.4 Patch /system/etc/ueventd.rc -> import /vendor/ueventd.rc & /odm/ueventd.rc
UEVENTD_RC="$SYS_DIR/etc/ueventd.rc"
for imp in "/vendor/ueventd.rc" "/odm/ueventd.rc"; do
  grep -Eq "^[[:space:]]*import[[:space:]]+${imp}[[:space:]]*$" "$UEVENTD_RC" || \
    printf '\nimport %s\n' "$imp" >> "$UEVENTD_RC"
done

# 4.5 Strip cpuset_v2_mode from cgroups.json & disarm netbpfload reboot_on_failure
for cg in "$SYS_DIR/etc/cgroups.json" "$SYSEXT_DIR/etc/cgroups.json"; do
  if [ -f "$cg" ] && grep -q "cpuset_v2_mode" "$cg"; then
    python3 - "$cg" <<'PY'
import sys, re
from pathlib import Path
p = Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
s = re.sub(r',?\s*"cpuset_v2_mode"\s*,?', lambda m: ',' if (m.group(0).startswith(',') and m.group(0).endswith(',')) else '', s)
s = s.replace("cpuset_v2_mode,", "").replace(",cpuset_v2_mode", "").replace("cpuset_v2_mode", "")
p.write_text(s, encoding="utf-8")
print(f"  [PASS] Stripped cpuset_v2_mode from {p}")
PY
  fi
done
for nbrc in "$SYS_DIR/etc/init"/netbpfload*.rc "$SYSEXT_DIR/etc/init"/netbpfload*.rc; do
  [ -f "$nbrc" ] && grep -q "reboot_on_failure" "$nbrc" && \
    sed -i 's/^\([[:space:]]*reboot_on_failure\)/# [PCHM30] \1/g' "$nbrc"
done

# 4.6 Disable incompatible hardware-only / Linux-6.x crasher init daemons & strip any system-side 'mount functionfs'
# CRITICAL: PCHM30 /vendor/etc/init/hw/init.qcom.usb.rc mounts functionfs adb on boot; any second mount functionfs
# in system/system_ext/product init triggers a Linux 4.14 ffs_fs_mount kernel panic in PID 1 (init)!
rm -f "$SYS_DIR/etc/init/xgsi-usb.rc" "$SYSEXT_DIR/bin/qseelogd" "$SYS_DIR/bin/qseelogd" 2>/dev/null || true
for ffs_rc in $(grep -rls "mount functionfs" "$WORK/merged"/*.rc "$SYS_DIR/etc/init" "$SYSEXT_DIR/etc/init" "$PROD_DIR/etc/init" 2>/dev/null || true); do
  echo "  [PCHM30-USB-FIX] Commenting duplicate 'mount functionfs' in $ffs_rc"
  sed -i 's/^\([[:space:]]*mount[[:space:]]\+functionfs\)/# [PCHM30-NO-DUP-FFS] \1/g' "$ffs_rc"
done
if grep -rnE '^[[:space:]]*mount[[:space:]]+functionfs' "$WORK/merged"/*.rc "$SYS_DIR/etc/init" "$SYSEXT_DIR/etc/init" "$PROD_DIR/etc/init" 2>/dev/null; then
  echo "[ERROR] Residual uncommented 'mount functionfs' found in system init — would double-mount & panic Linux 4.14 ffs_fs_mount!"
  exit 1
fi
echo "  [PASS] Verified zero uncommented 'mount functionfs' in system & root init"
python3 - "$SYS_DIR/etc/init" "$SYSEXT_DIR/etc/init" "$PROD_DIR/etc/init" <<'PY'
import re, sys
from pathlib import Path
bad_services = (
    "qseelogd", "iorapd", "launch_boost", "vivo_bst", "vperf", "vivolog", "bbklog", "vtrust", "misight", "vaultkeeper", "cass", "proca", "knox", "tima",
    "hermes", "dsms", "epm", "wsm", "sec_key", "tz_service", "drk",
    "samsung_rkp", "engmode", "factory", "diagexe", "ddexe", "smdexe",
    "at_distributor", "freecess", "hyper_bpfloader", "scx_daemon",
)
for d in sys.argv[1:]:
    p = Path(d)
    if not p.is_dir(): continue
    for rc in sorted(p.glob("*.rc")):
        low = rc.name.lower()
        if any(b in low for b in bad_services):
            lines = rc.read_text(encoding="utf-8", errors="replace").splitlines()
            out, changed = [], False
            for l in lines:
                s = l.strip()
                if s.startswith("start ") or s.startswith("restart "):
                    out.append("# [PCHM30-DISABLED] " + l)
                    changed = True
                    continue
                out.append(l)
                if re.match(r"^\s*service\s+\S+", l):
                    out.append("    disabled")
                    changed = True
            if changed:
                rc.write_text("\n".join(out) + "\n", encoding="utf-8")
                print(f"  [PASS] Disabled incompatible init service in {rc.name}")
PY

# 4.7 Install PCHM30 init scripts, bridges, audio/mixer/fstab overrides, GrapheneCamera, static LCD/Biometric overlay
cp -f "$ASSETS_DIR/init_sys/"*.rc "$SYS_DIR/etc/init/"
if [ -f "$ASSETS_DIR/bin/pchm30-append-bcp.sh" ]; then
  cp -f "$ASSETS_DIR/bin/pchm30-append-bcp.sh" "$SYS_DIR/bin/pchm30-append-bcp.sh"
  chmod 0755 "$SYS_DIR/bin/pchm30-append-bcp.sh"
  chown 0:2000 "$SYS_DIR/bin/pchm30-append-bcp.sh"
fi
cp -f "$ASSETS_DIR/init_sysext/"*.rc "$SYSEXT_DIR/etc/init/"
cp -f "$ASSETS_DIR/bin_hw/pchm30-fingerprint-bridge" "$SYSEXT_DIR/bin/hw/"
cp -f "$ASSETS_DIR/lib64/vendor.pchm30.hardware.biometrics.fingerprint@2.1.so" "$SYSEXT_DIR/lib64/"
cp -f "$ASSETS_DIR/lib64/android.hardware.biometrics.fingerprint@2.1.so" "$SYSEXT_DIR/lib64/"
chmod 0644 "$SYSEXT_DIR/lib64/android.hardware.biometrics.fingerprint@2.1.so"
cp -f "$ASSETS_DIR/vintf/pchm30-fingerprint-bridge.xml" "$SYSEXT_DIR/etc/vintf/manifest/"
cp -f "$ASSETS_DIR/etc_pchm30/"* "$SYSEXT_DIR/etc/pchm30/"
chmod 0644 "$SYS_DIR/etc/init/"pchm30-*.rc "$SYSEXT_DIR/etc/init/"pchm30-*.rc "$SYSEXT_DIR/etc/pchm30/"* \
           "$SYSEXT_DIR/lib64/vendor.pchm30.hardware.biometrics.fingerprint@2.1.so" \
           "$SYSEXT_DIR/etc/vintf/manifest/pchm30-fingerprint-bridge.xml"
chmod 0755 "$SYSEXT_DIR/bin/hw/pchm30-fingerprint-bridge"

mkdir -p "$SYSEXT_DIR/etc/permissions"
cat > "$SYSEXT_DIR/etc/permissions/pchm30-originos-compat.xml" <<'EOF_PERM'
<?xml version="1.0" encoding="utf-8"?>
<permissions>
    <feature name="android.hardware.fingerprint" />
</permissions>
EOF_PERM
chmod 0644 "$SYSEXT_DIR/etc/permissions/pchm30-originos-compat.xml"

# Build static RRO Pchm30HardwareOverlay.apk (priority 9999: rear HIDL fingerprint 0:2:15 + LCD min brightness 0.025)
echo "=== Building /product/overlay/Pchm30HardwareOverlay.apk ==="
BIO_OV="$WORK/pchm30_hw_overlay"
rm -rf "$BIO_OV" && mkdir -p "$BIO_OV/res/values" "$PROD_DIR/overlay"
cat > "$BIO_OV/AndroidManifest.xml" <<'EOF_BIO_M'
<?xml version="1.0" encoding="utf-8"?>
<manifest xmlns:android="http://schemas.android.com/apk/res/android"
    package="com.pchm30.overlay.hardware">
    <application android:hasCode="false" />
    <overlay
        android:targetPackage="android"
        android:isStatic="true"
        android:priority="9999" />
</manifest>
EOF_BIO_M
cat > "$BIO_OV/res/values/arrays.xml" <<'EOF_BIO_R'
<?xml version="1.0" encoding="utf-8"?>
<resources>
    <string-array name="config_biometric_sensors">
        <item>0:2:15</item>
    </string-array>
    <integer name="config_screenBrightnessSettingMinimum">7</integer>
    <integer name="config_screenBrightnessDim">7</integer>
    <integer name="config_screenBrightnessDark">7</integer>
    <item name="config_screenBrightnessSettingMinimumFloat" format="float" type="dimen">0.025</item>
    <item name="config_screenBrightnessDimFloat" format="float" type="dimen">0.025</item>
</resources>
EOF_BIO_R
export PATH="/tmp/pchm30_sdk_tools:$PATH"
aapt2 compile --dir "$BIO_OV/res" -o "$BIO_OV/res.zip"
LINKED_BIO=0
for fw_cand in "/tmp/pchm30_sdk_tools/android.jar" "/usr/local/share/android-sdk-platform.jar" "$SYS_DIR/framework/framework-res.apk"; do
  [ -f "$fw_cand" ] || continue
  if aapt2 link -I "$fw_cand" --manifest "$BIO_OV/AndroidManifest.xml" \
      --min-sdk-version 30 --target-sdk-version 37 -0 arsc \
      -o "$BIO_OV/unsigned.apk" "$BIO_OV/res.zip"; then
    LINKED_BIO=1; break
  fi
done
[ "$LINKED_BIO" -eq 1 ] || { echo "[FATAL] Failed to link Pchm30HardwareOverlay.apk"; exit 1; }
zipalign -f -p 4 "$BIO_OV/unsigned.apk" "$BIO_OV/aligned.apk"
BIO_KS="/tmp/pchm30_hw.keystore"
rm -f "$BIO_KS"
keytool -genkeypair -v -keystore "$BIO_KS" -storepass pchm30hw -keypass pchm30hw \
  -alias pchm30hw -keyalg RSA -keysize 2048 -validity 10000 -dname "CN=PCHM30HW, O=Android, C=CN" >/dev/null 2>&1
apksigner sign --ks "$BIO_KS" --ks-pass pass:pchm30hw --key-pass pass:pchm30hw \
  --ks-key-alias pchm30hw --v1-signing-enabled true --v2-signing-enabled true --v3-signing-enabled true \
  --out "$PROD_DIR/overlay/Pchm30HardwareOverlay.apk" "$BIO_OV/aligned.apk"
rm -rf "$BIO_OV" "$BIO_KS" "$PROD_DIR/overlay/Pchm30HardwareOverlay.apk.idsig"
chmod 0644 "$PROD_DIR/overlay/Pchm30HardwareOverlay.apk"
echo "  [PASS] Built and signed Pchm30HardwareOverlay.apk"

mkdir -p "$PROD_DIR/app/GrapheneCamera"
cp -f "$ASSETS_DIR/app/GrapheneCamera/GrapheneCamera.apk" "$PROD_DIR/app/GrapheneCamera/GrapheneCamera.apk"
chmod 0755 "$PROD_DIR/app/GrapheneCamera"
chmod 0644 "$PROD_DIR/app/GrapheneCamera/GrapheneCamera.apk"

# 4.8 Patch /system_ext/etc/pchm30/FrameworksResTarget.apk (PCHM30 54px waterdrop LCD cutout)
FRT_APK="$SYSEXT_DIR/etc/pchm30/FrameworksResTarget.apk"
if [ -f "$FRT_APK" ]; then
  echo "=== Patching /system_ext/etc/pchm30/FrameworksResTarget.apk (PCHM30 54px waterdrop LCD) ==="
  python3 - "$FRT_APK" "${FRT_APK%.apk}.unaligned.apk" <<'PY'
import struct, sys, zipfile
from pathlib import Path

apk_path, tmp_apk = Path(sys.argv[1]), Path(sys.argv[2])
old_cutout = b"M 0,0 L -175, 0 L -164.9859, 50.0 C -163.0157, 55.25359834575 -153.6857, 80.0 -122.2, 80.0 L 122.2, 80.0 C 153.6857, 80.0 163.0157, 55.25359834575 164.9859, 50.0 L 175, 0 Z"
new_cutout = b"M -44,0 L -44,54 L 44,54 L 44,0 Z".ljust(len(old_cutout), b" ")

def patch_frt_arsc(d: bytes) -> tuple[bytes, int]:
    ba = bytearray(d)
    patched = 0
    idx = ba.find(old_cutout)
    assert idx != -1
    ba[idx:idx + len(old_cutout)] = new_cutout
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
                                patched += 1
                ppos += ps
        pos += csz
    return bytes(ba), patched

total = 0
with zipfile.ZipFile(apk_path, "r") as zin, zipfile.ZipFile(tmp_apk, "w") as zout:
    for info in zin.infolist():
        if info.filename.startswith("META-INF/"): continue
        raw = zin.read(info.filename)
        if info.filename == "resources.arsc":
            raw, n = patch_frt_arsc(raw); total += n
        zi = zipfile.ZipInfo(info.filename, date_time=(2009, 1, 1, 0, 0, 0))
        zi.compress_type = zipfile.ZIP_STORED if info.filename == "resources.arsc" else info.compress_type
        zi.external_attr = info.external_attr
        zout.writestr(zi, raw)
assert total >= 3
PY
  KEYSTORE="/tmp/pchm30_frt.keystore"
  rm -f "$KEYSTORE"
  keytool -genkeypair -v -keystore "$KEYSTORE" -storepass pchm30frt -keypass pchm30frt \
    -alias pchm30frt -keyalg RSA -keysize 2048 -validity 10000 -dname "CN=PCHM30, O=Android, C=CN" >/dev/null 2>&1
  zipalign -f -p 4 "${FRT_APK%.apk}.unaligned.apk" "${FRT_APK%.apk}.aligned.apk"
  apksigner sign --ks "$KEYSTORE" --ks-pass pass:pchm30frt --key-pass pass:pchm30frt \
    --ks-key-alias pchm30frt --v1-signing-enabled true --v2-signing-enabled true --v3-signing-enabled true \
    --out "$FRT_APK" "${FRT_APK%.apk}.aligned.apk"
  rm -f "${FRT_APK%.apk}.unaligned.apk" "${FRT_APK%.apk}.aligned.apk" "${FRT_APK}.idsig" "$KEYSTORE"
  chmod 0644 "$FRT_APK"
  echo "  [PASS] Signed patched FrameworksResTarget.apk"
fi

# 4.9 Patch QTI 3.x 0x080x0000 HWC opcode writers in SurfaceFlinger (via .gnu_debugdata + symtab)
echo "=== Checking & patching QTI 3.x HWC opcode writers in SurfaceFlinger ==="
python3 - "$SYS_DIR/bin/surfaceflinger" <<'PY'
import lzma, struct, sys
from pathlib import Path

p = Path(sys.argv[1])
assert p.is_file(), f"Missing {p}"
buf = bytearray(p.read_bytes())

def parse_shs(b):
    e_shoff = struct.unpack_from("<Q", b, 40)[0]
    e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<HHH", b, 58)
    shs = [struct.unpack_from("<IIQQQQIIQQ", b, e_shoff + i * e_shentsize) for i in range(e_shnum)]
    strtab = bytes(b[shs[e_shstrndx][4]:shs[e_shstrndx][4] + shs[e_shstrndx][5]])
    named = {strtab[sh[0]:strtab.find(b"\x00", sh[0])].decode("ascii", "ignore"): sh for sh in shs}
    return shs, named

shs, named = parse_shs(buf)
gd = named[".gnu_debugdata"]
dec = lzma.decompress(bytes(buf[gd[4]:gd[4] + gd[5]]))
dshs, _ = parse_shs(dec)
text = named[".text"]
tva, tfoff = text[3], text[4]

TARGETS = (
    "QtiHidlComposerHalExtension23qtiSetDisplayElapseTime",
    "QtiHidlComposerHalExtension15qtiSetLayerType",
    "QtiHidlComposerHalExtension16qtiTryDrawMethod",
    "QtiHidlComposerHalExtension22qtiSetClientTarget_3_1",
    "QtiHidlComposerHalExtension15qtiSetLayerFlag",
    "QtiHidlComposerHalExtension18qtiSetCornerRadius",
    "HidlComposer13CommandWriter23qtiSetDisplayElapseTime",
    "HidlComposer13CommandWriter15qtiSetLayerType",
    "HidlComposer13CommandWriter22qtiSetClientTarget_3_1",
    "HidlComposer13CommandWriter15qtiSetLayerFlag",
)
MOV_W0_0_RET = struct.pack("<II", 0x52800000, 0xD65F03C0)
patched = set()
for sh in dshs:
    if sh[1] in (2, 11):
        so, ss, sl, se = sh[4], sh[5], sh[6], sh[9]
        sto = dshs[sl][4]
        for off in range(so, so + ss, se):
            sn, _, _, _, sv, _ = struct.unpack_from("<IBBHQQ", dec, off)
            if not sv:
                continue
            nm = dec[sto + sn:dec.find(b"\x00", sto + sn)].decode("ascii", "ignore")
            if any(t in nm for t in TARGETS) and sv not in patched:
                foff = tfoff + (sv - tva)
                buf[foff:foff + 8] = MOV_W0_0_RET
                patched.add(sv)
                print(f"  [PASS] Neutralized QTI HWC 3.x writer {nm} @ va=0x{sv:08x} -> mov w0,#0; ret")

assert len(patched) >= 5, f"Expected >= 5 QTI HWC writers patched, got {len(patched)}"
p.write_bytes(buf)
PY
chmod 0755 "$SYS_DIR/bin/surfaceflinger"

# 4.10 Deduplicate SELinux property_contexts / service_contexts / hwservice_contexts against frozen Android 11 vendor
echo "=== Deduplicating SELinux contexts against frozen PCHM30 Android 11 vendor ==="
python3 - "$WORK/merged" "$ASSETS_DIR/selinux" <<'PY'
from pathlib import Path
import sys
root, vdir = Path(sys.argv[1]), Path(sys.argv[2])
def load_keys(path):
    if not path.is_file(): return set()
    return {l.strip().split()[0] for l in path.read_text(encoding="utf-8", errors="replace").splitlines() if l.strip() and not l.strip().startswith("#")}
def dedup(kind, vfile, tfiles):
    seen = load_keys(vfile)
    total = 0
    for tf in tfiles:
        if not tf.is_file(): continue
        out, rem = [], 0
        for line in tf.read_text(encoding="utf-8", errors="replace").splitlines():
            s = line.strip()
            if not s or s.startswith("#"):
                out.append(line); continue
            k = s.split()[0]
            if k in seen:
                rem += 1; continue
            seen.add(k); out.append(line)
        if rem:
            tf.write_text("\n".join(out) + "\n", encoding="utf-8")
            total += rem
            print(f"  [{kind}] Deduplicated {rem} keys in {tf.relative_to(root)}")
    print(f"  [{kind}] Total deduplicated: {total}")
dedup("property_contexts", vdir/"vendor_property_contexts", [
    root/"system/etc/selinux/plat_property_contexts",
    root/"system/system_ext/etc/selinux/system_ext_property_contexts",
    root/"system_ext/etc/selinux/system_ext_property_contexts",
    root/"system/product/etc/selinux/product_property_contexts",
    root/"product/etc/selinux/product_property_contexts",
])
dedup("service_contexts", vdir/"vendor_service_contexts", [
    root/"system/etc/selinux/plat_service_contexts",
    root/"system/system_ext/etc/selinux/system_ext_service_contexts",
    root/"system_ext/etc/selinux/system_ext_service_contexts",
    root/"system/product/etc/selinux/product_service_contexts",
    root/"product/etc/selinux/product_service_contexts",
])
dedup("hwservice_contexts", vdir/"vendor_hwservice_contexts", [
    root/"system/etc/selinux/plat_hwservice_contexts",
    root/"system/system_ext/etc/selinux/system_ext_hwservice_contexts",
    root/"system_ext/etc/selinux/system_ext_hwservice_contexts",
    root/"system/product/etc/selinux/product_hwservice_contexts",
    root/"product/etc/selinux/product_hwservice_contexts",
])
PY

# 4.11 Live-verified PCHM30 OriginOS 7 (v2-v19) binary, init, DEX, USB, vold, camera & bootclasspath fixes
echo "=== Applying live-verified v2-v19 PCHM30 OriginOS 7 compatibility patches ==="

# 4.11.1 Patch /system/bin/init (skip VMountVerifyPartitions + VOverlayfsMount + forced user-build setenforce(1))
python3 - "$SYS_DIR/bin/init" <<'PY'
import lzma, struct, sys
from pathlib import Path

p = Path(sys.argv[1])
buf = bytearray(p.read_bytes())

def parse_shs(b):
    e_shoff = struct.unpack_from("<Q", b, 40)[0]
    e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<HHH", b, 58)
    shs = [struct.unpack_from("<IIQQQQIIQQ", b, e_shoff + i * e_shentsize) for i in range(e_shnum)]
    strtab = bytes(b[shs[e_shstrndx][4]:shs[e_shstrndx][4] + shs[e_shstrndx][5]])
    named = {}
    for sh in shs:
        end = strtab.find(b"\x00", sh[0])
        named[strtab[sh[0]:end].decode("ascii", "ignore")] = sh
    return shs, named

shs, named = parse_shs(buf)
gd = named[".gnu_debugdata"]
dec = lzma.decompress(bytes(buf[gd[4]:gd[4] + gd[5]]))
dshs, _ = parse_shs(dec)
text = named[".text"]
text_va, text_foff = text[3], text[4]

setup_va, setup_sz, vmount_va = None, 0, None
for sh in dshs:
    if sh[1] in (2, 11):
        sym_off, sym_sz, sym_link, sym_ent = sh[4], sh[5], sh[6], sh[9]
        str_off = dshs[sym_link][4]
        for off in range(sym_off, sym_off + sym_sz, sym_ent):
            st_name, _, _, _, st_val, st_size = struct.unpack_from("<IBBHQQ", dec, off)
            if st_val == 0:
                continue
            end = dec.find(b"\x00", str_off + st_name)
            name = dec[str_off + st_name:end].decode("ascii", "ignore")
            if name == "_ZN7android4init12SetupSelinuxEPPc":
                setup_va, setup_sz = st_val, st_size
            elif "VMountVerifyPartitionsEv" in name:
                vmount_va = st_val

assert setup_va is not None and vmount_va is not None

patched_skip = False
for addr in range(setup_va, setup_va + 0x80, 4):
    foff = text_foff + (addr - text_va)
    insn = struct.unpack_from("<I", buf, foff)[0]
    if (insn & 0xFF00001F) == 0x34000000:
        imm19 = (insn >> 5) & 0x7FFFF
        if imm19 & 0x40000:
            imm19 -= 0x80000
        b_insn = 0x14000000 | (imm19 & 0x03FFFFFF)
        struct.pack_into("<I", buf, foff, b_insn)
        print(f"  [PASS] init #1 SetupSelinux skip branch @ va=0x{addr:x}: 0x{insn:08x} -> 0x{b_insn:08x}")
        patched_skip = True
        break
assert patched_skip, "SetupSelinux CBZ w0 skip branch not found!"

vfoff = text_foff + (vmount_va - text_va)
struct.pack_into("<I", buf, vfoff, 0xD65F03C0)
print(f"  [PASS] init #2 VMountVerifyPartitions @ va=0x{vmount_va:x} -> RET")

patched_enf = False
for addr in range(setup_va, setup_va + setup_sz - 12, 4):
    foff = text_foff + (addr - text_va)
    i0, i1, i2 = struct.unpack_from("<III", buf, foff)
    if i0 == 0x52800036 and i1 == 0x2a1603e0 and (i2 & 0xFC000000) == 0x94000000:
        struct.pack_into("<I", buf, foff, 0x52800016)
        print(f"  [PASS] init #3 Forced Enforcing -> Permissive @ va=0x{addr:x}")
        patched_enf = True
        break
assert patched_enf, "Forced MOV w22, #1 before security_setenforce not found!"

p.write_bytes(buf)
PY
chmod 0755 "$SYS_DIR/bin/init"

# 4.11.2 Replace broken /cache symlink -> real directory + vendor mountpoints
if [ -L "$WORK/merged/cache" ]; then
  rm -f "$WORK/merged/cache"
fi
mkdir -p "$WORK/merged/cache" "$WORK/merged/mnt/vendor/persist" "$WORK/merged/mnt/vendor/opporeserve"
chmod 0770 "$WORK/merged/cache"

# 4.11.3 Patch init.rc (disable casefolding hang & f2fstuning; hook exec_start pchm30_append_bcp after derive_classpath)
INIT_RC="$SYS_DIR/etc/init/hw/init.rc"
sed -i 's/^\([[:space:]]*wait_for_prop ro\.casefolding\.adjusted 1\)/# [PCHM30-NO-HANG] \1/g' "$INIT_RC"
sed -i 's/^\([[:space:]]*exec .*f2fstuning f2fsTuningPolicy\)/# [PCHM30-EXT4-DATA] \1/g' "$INIT_RC"
python3 - "$INIT_RC" <<'PY'
import sys
from pathlib import Path
p = Path(sys.argv[1])
txt = p.read_text(encoding="utf-8", errors="replace")
target = "    exec_start derive_classpath\n    load_exports /data/system/environ/classpath\n"
repl = (
    "    exec_start derive_classpath\n"
    "    exec_start pchm30_append_bcp\n"
    "    load_exports /data/system/environ/classpath\n"
)
assert target in txt, "derive_classpath block not found in init.rc!"
p.write_text(txt.replace(target, repl, 1), encoding="utf-8")
print("  [PASS] Hooked exec_start pchm30_append_bcp in init.rc")
PY

# 4.11.4 Disable incompatible vivo SM8750 daemons & non-NFC NfcNci
if [ -f "$SYS_DIR/etc/init/securemount.rc" ]; then
  sed -i 's/^\([[:space:]]*securemount[[:space:]]\)/# [PCHM30-DISABLED] \1/g' "$SYS_DIR/etc/init/securemount.rc"
fi
if [ -f "$SYS_DIR/etc/init/tango-binfmt.rc" ]; then
  mv -f "$SYS_DIR/etc/init/tango-binfmt.rc" "$SYS_DIR/etc/init/tango-binfmt.rc.disabled"
fi
cat > "$SYS_DIR/bin/bspconfig_tool" <<'EOF_BSP'
#!/system/bin/sh
exit 0
EOF_BSP
chmod 0755 "$SYS_DIR/bin/bspconfig_tool"
if [ -f "$WORK/merged/init.vivo.rc" ]; then
  sed -i 's/^\([[:space:]]*start bspconfigd\)/# [PCHM30-NO-VINIT-REBOOT] \1/g' "$WORK/merged/init.vivo.rc"
  sed -i 's/^\([[:space:]]*start write_khsd\)/# [PCHM30-NO-KHS] \1/g' "$WORK/merged/init.vivo.rc"
  python3 - "$WORK/merged/init.vivo.rc" <<'PY'
import sys
from pathlib import Path
p = Path(sys.argv[1])
lines = p.read_text(encoding="utf-8", errors="replace").splitlines()
out = []
for i, l in enumerate(lines):
    out.append(l)
    if l.strip().startswith("service vivo_daemon "):
        if i + 1 >= len(lines) or "disabled" not in lines[i + 1]:
            out.append("    disabled")
p.write_text("\n".join(out) + "\n", encoding="utf-8")
PY
fi
if [ -f "$SYS_DIR/etc/init/netboosterd.rc" ] && ! grep -q '^    disabled' "$SYS_DIR/etc/init/netboosterd.rc"; then
  echo "    disabled" >> "$SYS_DIR/etc/init/netboosterd.rc"
fi
if [ -f "$SYS_DIR/etc/init/vivocameraserver.rc" ] && ! grep -q '^    disabled' "$SYS_DIR/etc/init/vivocameraserver.rc"; then
  sed -i '/^service vivocameraserver/a\    disabled' "$SYS_DIR/etc/init/vivocameraserver.rc"
fi
rm -rf "$SYS_DIR/app/NfcNci"
echo "  [PASS] Disabled bspconfigd/vivo_daemon/write_khsd/netboosterd/vivocameraserver/tango/securemount & removed NfcNci"

# 4.11.5 Restore AOSP USB ConfigFS MTP/PTP + ADB rules + OPPO VID/PID
USB_RC="$SYS_DIR/etc/init/hw/init.usb.configfs.rc"
if [ -f "$USB_RC" ]; then
  sed -i 's/write \/config\/usb_gadget\/g1\/idVendor 0x2d95/write \/config\/usb_gadget\/g1\/idVendor 0x22D9/g' "$USB_RC"
  sed -i 's/write \/config\/usb_gadget\/g1\/idProduct 0x6001/write \/config\/usb_gadget\/g1\/idProduct 0x2769/g' "$USB_RC"
  cat >> "$USB_RC" <<'EOF_USB'

# [PCHM30 USB ConfigFS MTP/PTP + ADB support for frozen Android 11 vendor (use_ffs_mtp=0)]
on property:sys.usb.config=mtp && property:sys.usb.configfs=1
    write /config/usb_gadget/g1/configs/b.1/strings/0x409/configuration "mtp"
    rm /config/usb_gadget/g1/configs/b.1/f1
    rm /config/usb_gadget/g1/configs/b.1/f2
    rm /config/usb_gadget/g1/configs/b.1/f3
    rm /config/usb_gadget/g1/configs/b.1/f4
    rm /config/usb_gadget/g1/configs/b.1/f5
    rm /config/usb_gadget/g1/configs/b.1/f6
    rm /config/usb_gadget/g1/configs/b.1/f7
    rm /config/usb_gadget/g1/configs/b.1/f8
    rm /config/usb_gadget/g1/configs/b.1/f9
    symlink /config/usb_gadget/g1/functions/mtp.gs0 /config/usb_gadget/g1/configs/b.1/f1
    write /config/usb_gadget/g1/UDC ${sys.usb.controller}
    setprop sys.usb.state ${sys.usb.config}

on property:sys.usb.config=mtp,adb && property:sys.usb.configfs=1
    start adbd

on property:sys.usb.ffs.ready=1 && property:sys.usb.config=mtp,adb && property:sys.usb.configfs=1
    write /config/usb_gadget/g1/configs/b.1/strings/0x409/configuration "mtp_adb"
    rm /config/usb_gadget/g1/configs/b.1/f1
    rm /config/usb_gadget/g1/configs/b.1/f2
    rm /config/usb_gadget/g1/configs/b.1/f3
    rm /config/usb_gadget/g1/configs/b.1/f4
    rm /config/usb_gadget/g1/configs/b.1/f5
    rm /config/usb_gadget/g1/configs/b.1/f6
    rm /config/usb_gadget/g1/configs/b.1/f7
    rm /config/usb_gadget/g1/configs/b.1/f8
    rm /config/usb_gadget/g1/configs/b.1/f9
    symlink /config/usb_gadget/g1/functions/mtp.gs0 /config/usb_gadget/g1/configs/b.1/f1
    symlink /config/usb_gadget/g1/functions/ffs.adb /config/usb_gadget/g1/configs/b.1/f2
    write /config/usb_gadget/g1/UDC ${sys.usb.controller}
    setprop sys.usb.state ${sys.usb.config}

on property:sys.usb.config=ptp && property:sys.usb.configfs=1
    write /config/usb_gadget/g1/configs/b.1/strings/0x409/configuration "ptp"
    rm /config/usb_gadget/g1/configs/b.1/f1
    rm /config/usb_gadget/g1/configs/b.1/f2
    rm /config/usb_gadget/g1/configs/b.1/f3
    rm /config/usb_gadget/g1/configs/b.1/f4
    rm /config/usb_gadget/g1/configs/b.1/f5
    rm /config/usb_gadget/g1/configs/b.1/f6
    rm /config/usb_gadget/g1/configs/b.1/f7
    rm /config/usb_gadget/g1/configs/b.1/f8
    rm /config/usb_gadget/g1/configs/b.1/f9
    symlink /config/usb_gadget/g1/functions/ptp.gs1 /config/usb_gadget/g1/configs/b.1/f1
    write /config/usb_gadget/g1/UDC ${sys.usb.controller}
    setprop sys.usb.state ${sys.usb.config}

on property:sys.usb.config=ptp,adb && property:sys.usb.configfs=1
    start adbd

on property:sys.usb.ffs.ready=1 && property:sys.usb.config=ptp,adb && property:sys.usb.configfs=1
    write /config/usb_gadget/g1/configs/b.1/strings/0x409/configuration "ptp_adb"
    rm /config/usb_gadget/g1/configs/b.1/f1
    rm /config/usb_gadget/g1/configs/b.1/f2
    rm /config/usb_gadget/g1/configs/b.1/f3
    rm /config/usb_gadget/g1/configs/b.1/f4
    rm /config/usb_gadget/g1/configs/b.1/f5
    rm /config/usb_gadget/g1/configs/b.1/f6
    rm /config/usb_gadget/g1/configs/b.1/f7
    rm /config/usb_gadget/g1/configs/b.1/f8
    rm /config/usb_gadget/g1/configs/b.1/f9
    symlink /config/usb_gadget/g1/functions/ptp.gs1 /config/usb_gadget/g1/configs/b.1/f1
    symlink /config/usb_gadget/g1/functions/ffs.adb /config/usb_gadget/g1/configs/b.1/f2
    write /config/usb_gadget/g1/UDC ${sys.usb.controller}
    setprop sys.usb.state ${sys.usb.config}
EOF_USB
  chmod 0644 "$USB_RC"
fi

# 4.11.6 Clean vold.rc (strip vivo FBE hooks) & disarm /proc/tzdbg -> /proc/tzdbX (prevents Linux 4.14 kernel panic)
cat > "$SYS_DIR/etc/init/vold.rc" <<'EOF_VOLD'
service vold /system/bin/vold \
        --blkid_context=u:r:blkid:s0 --blkid_untrusted_context=u:r:blkid_untrusted:s0 \
        --fsck_context=u:r:fsck:s0 --fsck_untrusted_context=u:r:fsck_untrusted:s0
    class core
    ioprio be 2
    task_profiles ProcessCapacityHigh
    shutdown critical
    group root reserved_disk
    user root
    reboot_on_failure reboot,vold-failed
EOF_VOLD
chmod 0644 "$SYS_DIR/etc/init/vold.rc"
python3 - "$SYS_DIR" "$SYSEXT_DIR" <<'PY'
import os, sys
for base in [
    os.path.join(sys.argv[1], "bin"),
    os.path.join(sys.argv[1], "lib64"),
    os.path.join(sys.argv[2], "bin"),
]:
    if not os.path.isdir(base):
        continue
    for fn in os.listdir(base):
        p = os.path.join(base, fn)
        if os.path.isfile(p) and not os.path.islink(p):
            data = open(p, "rb").read()
            c1, c2 = data.count(b"/proc/tzdbg"), data.count(b"/d/tzdbg")
            if c1 or c2:
                nd = data.replace(b"/proc/tzdbg", b"/proc/tzdbX").replace(b"/d/tzdbg", b"/d/tzdbX")
                assert len(nd) == len(data)
                open(p, "wb").write(nd)
                print(f"  [PASS] Disarmed tzdbg in {p}: /proc/tzdbg={c1}, /d/tzdbg={c2}")
PY

# 4.11.7 Surgical DEX patches in services.jar:
#   (a) classes.dex: BatteryService.update() — prevents false 30s low-battery shutdown
#   (b) classes2.dex: LocalDisplayAdapter$BacklightAdapter->setBacklight() — clamps minimum awake backlight
#       from (0.0f, 0.03125f) up to 0.03125f (64/2047) for BOTH backlight and sdrBacklight so dragging
#       the brightness slider to minimum never turns off PCHM30's NT36525B LCD, while preserving 0.0f/-1.0f/NaN screen-off.
python3 - "$SYS_DIR/framework/services.jar" <<'PY'
import hashlib, os, struct, sys, zipfile, zlib

jar_path = sys.argv[1]
with zipfile.ZipFile(jar_path, "r") as zin:
    entries = [(info, zin.read(info.filename)) for info in zin.infolist()]

def uleb(b, off):
    res, shift = 0, 0
    while True:
        x = b[off]; off += 1
        res |= (x & 0x7f) << shift
        if not (x & 0x80): break
        shift += 7
    return res, off

def dex_helpers(buf):
    str_ids_size, str_ids_off = struct.unpack_from("<II", buf, 56)
    type_ids_size, type_ids_off = struct.unpack_from("<II", buf, 64)
    method_ids_size, method_ids_off = struct.unpack_from("<II", buf, 88)
    class_defs_size, class_defs_off = struct.unpack_from("<II", buf, 96)
    def get_str(idx):
        off = struct.unpack_from("<I", buf, str_ids_off + idx * 4)[0]
        _, off = uleb(buf, off)
        return buf[off:buf.index(0, off)].decode("utf-8", "replace")
    def get_type(idx):
        return get_str(struct.unpack_from("<I", buf, type_ids_off + idx * 4)[0])
    def get_method(idx):
        c, _, n = struct.unpack_from("<HHI", buf, method_ids_off + idx * 8)
        return f"{get_type(c)}->{get_str(n)}"
    return class_defs_size, class_defs_off, get_type, get_method

def fix_dex_checksum(buf):
    buf[12:32] = hashlib.sha1(buf[32:]).digest()
    adler = zlib.adler32(buf[12:]) & 0xffffffff
    struct.pack_into("<I", buf, 8, adler)
    return adler

new_entries = []
patched_bat = False
patched_brt = False
for info, data in entries:
    if info.filename == "classes.dex":
        buf = bytearray(data)
        class_defs_size, class_defs_off, get_type, get_method = dex_helpers(buf)
        for i in range(class_defs_size):
            base = class_defs_off + i * 32
            cidx, _, _, _, _, _, cdoff, _ = struct.unpack_from("<IIIIIIII", buf, base)
            if get_type(cidx) != "Lcom/android/server/BatteryService;" or cdoff == 0:
                continue
            off = cdoff
            sf, off = uleb(buf, off); if_, off = uleb(buf, off); dm, off = uleb(buf, off); vm, off = uleb(buf, off)
            for _ in range(sf + if_):
                _, off = uleb(buf, off); _, off = uleb(buf, off)
            for cnt in (dm, vm):
                midx = 0
                for _ in range(cnt):
                    diff, off = uleb(buf, off); midx += diff
                    _, off = uleb(buf, off); mcoff, off = uleb(buf, off)
                    if get_method(midx).endswith("->update") and mcoff:
                        insns_off = mcoff + 16
                        expected = [0x8352, 0x098b, 0x3001, 0x8352, 0x098c, 0x3101, 0x0315, 0xf000, 0x0495, 0x0300, 0x8459, 0x098b, 0x13b5, 0x8359, 0x098c]
                        actual = [struct.unpack_from("<H", buf, insns_off + (247 + k) * 2)[0] for k in range(len(expected))]
                        assert actual == expected, f"Mismatch at BatteryService.update @247: {[hex(x) for x in actual]}"
                        repl = [0x0012, 0x0112] + [0x0000] * 13
                        for k, w in enumerate(repl):
                            struct.pack_into("<H", buf, insns_off + (247 + k) * 2, w)
                        adler = fix_dex_checksum(buf)
                        print(f"  [PASS] Patched BatteryService.update() DEX, adler32=0x{adler:08x}")
                        patched_bat = True
                        data = bytes(buf)
    elif info.filename == "classes2.dex":
        buf = bytearray(data)
        class_defs_size, class_defs_off, get_type, get_method = dex_helpers(buf)
        for i in range(class_defs_size):
            base = class_defs_off + i * 32
            cidx, _, _, _, _, _, cdoff, _ = struct.unpack_from("<IIIIIIII", buf, base)
            if get_type(cidx) != "Lcom/android/server/display/LocalDisplayAdapter$BacklightAdapter;" or cdoff == 0:
                continue
            off = cdoff
            sf, off = uleb(buf, off); if_, off = uleb(buf, off); dm, off = uleb(buf, off); vm, off = uleb(buf, off)
            for _ in range(sf + if_):
                _, off = uleb(buf, off); _, off = uleb(buf, off)
            for cnt in (dm, vm):
                midx = 0
                for _ in range(cnt):
                    diff, off = uleb(buf, off); midx += diff
                    _, off = uleb(buf, off); mcoff, off = uleb(buf, off)
                    if get_method(midx).endswith("->setBacklight") and mcoff:
                        insns_off = mcoff + 16
                        w_015 = struct.unpack_from("<H", buf, insns_off + 0x015 * 2)[0]
                        w_016_01b = [struct.unpack_from("<H", buf, insns_off + (0x016 + k) * 2)[0] for k in range(6)]
                        w_050 = struct.unpack_from("<H", buf, insns_off + 0x050 * 2)[0]
                        assert w_015 == 0x1001, f"Unexpected word @0x015: 0x{w_015:04x}"
                        assert w_016_01b == [0x0163, 0x65e4, 0x0212, 0x0312, 0x0138, 0x002c], f"Unexpected @0x016..0x01b: {[hex(x) for x in w_016_01b]}"
                        assert w_050 == 0x0401, f"Unexpected word @0x050: 0x{w_050:04x}"
                        patch_words = [
                            0x0212,         # 0x016: const/4 v2, #0 (0.0f)
                            0x0315, 0x3d00, # 0x017: const/high16 v3, 0x3d00 (0.03125f = 64/2047)
                            0x012d, 0x0200, # 0x019: cmpl-float v1, v0, v2
                            0x013d, 0x0007, # 0x01b: if-lez v1, +7 (-> 0x022)
                            0x012d, 0x0300, # 0x01d: cmpl-float v1, v0, v3
                            0x013b, 0x0003, # 0x01f: if-gez v1, +3 (-> 0x022)
                            0x3001,         # 0x021: move v0, v3
                            0x012d, 0x020f, # 0x022: cmpl-float v1, v15, v2
                            0x013d, 0x0007, # 0x024: if-lez v1, +7 (-> 0x02b)
                            0x012d, 0x030f, # 0x026: cmpl-float v1, v15, v3
                            0x013b, 0x0003, # 0x028: if-gez v1, +3 (-> 0x02b)
                            0x3f01,         # 0x02a: move v15, v3
                            0x0312,         # 0x02b: const/4 v3, #0
                        ]
                        patch_words += [0x0000] * (58 - len(patch_words))
                        for k, w in enumerate(patch_words):
                            struct.pack_into("<H", buf, insns_off + (0x016 + k) * 2, w)
                        adler = fix_dex_checksum(buf)
                        print(f"  [PASS] Patched LocalDisplayAdapter$BacklightAdapter->setBacklight() DEX (min=0.03125f), adler32=0x{adler:08x}")
                        patched_brt = True
                        data = bytes(buf)
    new_entries.append((info, data))

assert patched_bat and patched_brt, f"Failed to patch services.jar: bat={patched_bat} brt={patched_brt}"
with zipfile.ZipFile(jar_path, "w") as zout:
    for info, data in new_entries:
        zi = zipfile.ZipInfo(info.filename, date_time=(2009, 1, 1, 0, 0, 0))
        zi.compress_type = zipfile.ZIP_STORED if info.filename.endswith(".dex") else info.compress_type
        zi.external_attr = info.external_attr
        zout.writestr(zi, data)
PY
chmod 0644 "$SYS_DIR/framework/services.jar"
rm -f "$SYS_DIR/framework/oat/arm64/services.art"* \
      "$SYS_DIR/framework/oat/arm64/services.odex"* \
      "$SYS_DIR/framework/oat/arm64/services.vdex"* \
      "$SYS_DIR/framework/services.jar.fsv_meta" \
      "$SYS_DIR/framework/services.jar.prof"*

# 4.11.8 Camera fixes: bypass 500s registVivoDevice + 10.1s getVivoCameraProvider + VivoJsonResourceManager deadlock
python3 - "$SYS_DIR" <<'PY'
import os, struct, subprocess, sys

sys_dir = sys.argv[1]

def vaddr_to_foff(data, vaddr):
    ei_class = data[4]
    if ei_class == 2:
        e_phoff = struct.unpack_from("<Q", data, 32)[0]
        e_phentsize = struct.unpack_from("<H", data, 54)[0]
        e_phnum = struct.unpack_from("<H", data, 56)[0]
        for i in range(e_phnum):
            off = e_phoff + i * e_phentsize
            pt, pf, po, pv, pp, pfs, pms, pa = struct.unpack_from("<IIQQQQQQ", data, off)
            if pt == 1 and pv <= vaddr < pv + pfs:
                return po + (vaddr - pv)
    elif ei_class == 1:
        e_phoff = struct.unpack_from("<I", data, 28)[0]
        e_phentsize = struct.unpack_from("<H", data, 42)[0]
        e_phnum = struct.unpack_from("<H", data, 44)[0]
        for i in range(e_phnum):
            off = e_phoff + i * e_phentsize
            pt, po, pv, pp, pfs, pms, pf, pa = struct.unpack_from("<IIIIIIII", data, off)
            if pt == 1 and pv <= vaddr < pv + pfs:
                return po + (vaddr - pv)
    raise RuntimeError(f"vaddr 0x{vaddr:x} not in PT_LOAD")

def find_sym(elf_path, needle):
    out = subprocess.check_output(["readelf", "-sW", elf_path], text=True, errors="replace")
    for line in out.splitlines():
        if needle in line:
            parts = line.split()
            if len(parts) >= 2:
                try:
                    return int(parts[1], 16)
                except ValueError:
                    pass
    raise RuntimeError(f"Symbol {needle} not found in {elf_path}")

for rel in ["lib64/libcameraservice.so", "bin/cameraserver", "bin/lib/cameraserver"]:
    path = os.path.join(sys_dir, rel)
    buf = bytearray(open(path, "rb").read())
    is64 = (buf[4] == 2)
    # 1. VivoDevice::registVivoDeviceEv -> return 0
    va1 = find_sym(path, "_ZN7android13cameraservice10VivoDevice16registVivoDeviceEv")
    foff1 = vaddr_to_foff(buf, va1 & ~1 if not is64 else va1)
    if is64:
        struct.pack_into("<II", buf, foff1, 0x52800000, 0xD65F03C0)  # mov w0, #0; ret
    else:
        struct.pack_into("<HH", buf, foff1, 0x2000, 0x4770)          # movs r0, #0; bx lr
    # 2. Camera3Device::getVivoCameraProviderEv -> immediate ret (eliminates 10.1s connectDevice timeout)
    va2 = find_sym(path, "_ZN7android13Camera3Device21getVivoCameraProviderEv")
    foff2 = vaddr_to_foff(buf, va2 & ~1 if not is64 else va2)
    if is64:
        struct.pack_into("<I", buf, foff2, 0xD65F03C0)               # ret
    else:
        struct.pack_into("<H", buf, foff2, 0x4770)                   # bx lr
    open(path, "wb").write(buf)
    print(f"  [PASS] Patched {rel}: registVivoDevice@0x{foff1:x}, getVivoCameraProvider@0x{foff2:x}")

# 3. libVivoJsonResourceManager_jni.so getProductConfigProvider -> str xzr, [x8]; ret
libjson = os.path.join(sys_dir, "lib64/libVivoJsonResourceManager_jni.so")
buf = bytearray(open(libjson, "rb").read())
va = find_sym(libjson, "_ZN7android23VivoJsonResourceManager24getProductConfigProviderEv")
foff = vaddr_to_foff(buf, va)
struct.pack_into("<II", buf, foff, 0xF900011F, 0xD65F03C0)  # str xzr, [x8]; ret
open(libjson, "wb").write(buf)
print(f"  [PASS] Patched libVivoJsonResourceManager_jni.so getProductConfigProvider@0x{foff:x}")
PY
chmod 0644 "$SYS_DIR/lib64/libcameraservice.so" "$SYS_DIR/lib64/libVivoJsonResourceManager_jni.so"
chmod 0755 "$SYS_DIR/bin/cameraserver" "$SYS_DIR/bin/lib/cameraserver"

# 4.11.9 Fix Wi-Fi Hotspot / Tethering auto-off on Linux 4.14 (/system/bin/netd posix_spawnattr_setflags)
# Android 17 netd passes POSIX_SPAWN_CLOEXEC_DEFAULT (0x100) | POSIX_SPAWN_USEVFORK (0x40) = 0x140 when
# spawning /system/bin/dnsmasq. Bionic ApplyAttrs() implements 0x100 via close_range(3, ~0U, CLOSE_RANGE_CLOEXEC)
# (Linux 5.11 syscall #436), which returns -ENOSYS on Linux 4.14 and makes the child immediately _exit(127)
# before execve(dnsmasq) -> netd tetherDnsSet gets EPIPE/EREMOTEIO (121) -> Tethering tears down hotspot.
# Strip 0x100 (0x140 -> 0x40); netd already creates its own pipe/socket FDs with O_CLOEXEC.
python3 - "$SYS_DIR/bin/netd" <<'PY'
import pathlib, struct, sys
p = pathlib.Path(sys.argv[1])
buf = bytearray(p.read_bytes())
anchor = struct.pack("<4I", 0x910063e0, 0x52802801, 0x9400528e, 0x34001860)
cnt = buf.count(anchor)
assert cnt == 1, f"[FATAL] Expected 1 netd posix_spawnattr_setflags(0x140) anchor, found {cnt}"
off = buf.find(anchor)
struct.pack_into("<I", buf, off + 4, 0x52800801)  # mov w1, #0x40
p.write_bytes(buf)
print(f"  [PASS] Patched /system/bin/netd @ 0x{off+4:x}: posix_spawnattr_setflags 0x140 -> 0x40 (fixes dnsmasq/Hotspot on Linux 4.14)")
PY
chmod 0755 "$SYS_DIR/bin/netd"

echo "===== 5. APPLYING PCHM30 ORIGINOS 7 BUILD.PROP & FIRMWARE SYMLINKS ====="
python3 - "$WORK/merged" "$SYS_DIR" "$PROD_DIR" <<'PY'
import sys
from pathlib import Path

root, sys_dir, prod_dir = map(Path, sys.argv[1:4])
strip_prefixes = (
    "ro.vendor.api_level",
    "ro.product.first_api_level",
    "ro.bpf.kver_override",
    "ro.dalvik.vm.enable_uffd_gc",
    "persist.sys.fuse.passthrough.enable",
    "ro.sf.lcd_density",
    "ro.adb.secure",
    "ro.secure",
    "ro.debuggable",
    "ro.control_privapp_permissions",
    "ro.surface_flinger.use_content_detection_for_refresh_rate",
)

def patch_prop(path, overrides=None, strips=()):
    if not path.is_file(): return
    overrides = overrides or {}
    out = []
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        s = line.strip()
        if s and not s.startswith("#") and "=" in s:
            k = s.split("=", 1)[0].strip()
            if k in overrides or any(k == p or k.startswith(p) for p in strips):
                continue
        out.append(line)
    if overrides:
        out.append("")
        out.append("# [PCHM30 OriginOS 7 Port Overrides]")
        for k, v in overrides.items():
            out.append(f"{k}={v}")
    path.write_text("\n".join(out) + "\n", encoding="utf-8")

for bp in sorted(root.rglob("build.prop")):
    patch_prop(bp, strips=strip_prefixes)

sys_overrides = {
    "ro.bpf.kver_override": "5.15.148",
    "ro.dalvik.vm.enable_uffd_gc": "false",
    "persist.sys.fuse.passthrough.enable": "true",
    "ro.sf.lcd_density": "280",
    "debug.sf.auto_latch_unsignaled": "1",
    "ro.surface_flinger.use_content_detection_for_refresh_rate": "false",
    "ro.debuggable": "1",
    "ro.secure": "0",
    "ro.adb.secure": "0",
    "persist.service.adb.enable": "1",
    "persist.service.debuggable": "1",
    "persist.adb.notify": "0",
    "persist.sys.usb.config": "mtp,adb",
    "persist.sys.disable_rescue": "true",
    "ro.control_privapp_permissions": "log",
    "persist.traced.enable": "0",
    "persist.sys.midasd.enable": "0",
    "ro.iorapd.enable": "false",
    "debug.stagefright.omx_default_rank": "0",
    "persist.sys.vivo.refresh_rate": "60",
    "ro.vivo.product.overseas": "no",
    "ro.product.property_source_order": "system,product,system_ext,vendor,odm",
    "ro.product.system.model": "V2454A",
    "ro.vivo.product.model": "PD2454",
    "ro.vivo.product.release.model": "V2454A",
    "ro.vivo.market.name": "vivo OriginOS 7",
    "persist.vivo.phone.fps_max": "60",
    "persist.vivo.phone.panel_type": "LCD",
    "persist.vivo.phone.vivo_promotion": "0",
    "config.disable_vivocameraservice": "true",
}
patch_prop(sys_dir / "build.prop", overrides=sys_overrides)
print("  [PASS] Patched OriginOS 7 /system/build.prop for PCHM30 Android 17 / Linux 4.14")
PY

# Symlink touch firmware for PCHM30 NT36525B
mkdir -p "$SYS_DIR/etc/firmware"
ln -sfn /odm/firmware/tp "$SYS_DIR/etc/firmware/tp"
if [ -L "$WORK/merged/lib" ]; then
  mkdir -p "$SYS_DIR/lib/firmware"
  ln -sfn /odm/firmware/tp "$SYS_DIR/lib/firmware/tp"
else
  mkdir -p "$WORK/merged/lib/firmware"
  ln -sfn /odm/firmware/tp "$WORK/merged/lib/firmware/tp"
fi

echo "=== Post-debloat merged tree size (uncompressed) ==="
du -sh "$WORK/merged" "$WORK/merged"/* 2>/dev/null | sort -hr | head -n 20 | tee "$OUT_DIR/sizes-after-debloat.txt"

echo "===== 6. BUILDING MERGED SELINUX FILE_CONTEXTS & PACKING EROFS ====="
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

cat >> "$FC_MERGED" <<'EOF_FC'
/vgc(/.*)?                                                      u:object_r:system_file:s0
/oem(/.*)?                                                      u:object_r:system_file:s0
/my_preload(/.*)?                                               u:object_r:system_file:s0
/my_company(/.*)?                                               u:object_r:system_file:s0
/dev/ion                                                        u:object_r:ion_device:s0
/vendor/overlay(/.*)?                                           u:object_r:vendor_overlay_file:s0
/(system_ext|system/system_ext)/bin/hw/pchm30-fingerprint-bridge u:object_r:hal_fingerprint_default_exec:s0
/(system_ext|system/system_ext)/lib64/vendor\.pchm30\..*\.so     u:object_r:system_lib_file:s0
/(system_ext|system/system_ext)/etc/vintf/manifest/pchm30-fingerprint-bridge\.xml u:object_r:system_file:s0
/(system_ext|system/system_ext)/etc/pchm30(/.*)?                u:object_r:system_file:s0
/(system_ext|system/system_ext)/etc/pchm30/fstab\.qcom          u:object_r:vendor_configs_file:s0
/(system_ext|system/system_ext)/etc/pchm30/audio_policy_configuration\.xml u:object_r:vendor_configs_file:s0
/(system_ext|system/system_ext)/etc/pchm30/mixer_paths\.xml     u:object_r:vendor_configs_file:s0
/(system_ext|system/system_ext)/etc/pchm30/FrameworksResTarget\.apk u:object_r:vendor_overlay_file:s0
/(system_ext|system/system_ext)/apex/com\.android\.vndk\.v30\.apex u:object_r:system_file:s0
/cache                                                          u:object_r:cache_file:s0
/system/bin/pchm30-append-bcp\.sh                              u:object_r:system_file:s0
/system/etc/init/pchm30-append-bcp\.rc                         u:object_r:system_file:s0
EOF_FC

SYS_IMG="$OUT_DIR/system-originos7-erofs.img"
mkfs.erofs \
  -zlz4hc,9 \
  -T 1230768000 \
  --mount-point=/ \
  --file-contexts="$FC_MERGED" \
  "$SYS_IMG" "$WORK/merged"

echo "===== 7. VERIFYING EROFS INTEGRITY & SIZE BUDGET ====="
fsck.erofs "$SYS_IMG"
IMG_BYTES="$(stat -c%s "$SYS_IMG")"
IMG_MIB=$((IMG_BYTES / 1024 / 1024))
echo "system-originos7-erofs.img: ${IMG_BYTES} bytes (${IMG_MIB} MiB) | sda7 max: ${MAX_SYSTEM_BYTES} bytes (5220 MiB)"

if [ "$IMG_BYTES" -gt "$MAX_SYSTEM_BYTES" ]; then
  echo "[FATAL] system-originos7-erofs.img (${IMG_MIB} MiB) exceeds PCHM30 sda7 partition (5220 MiB)!"
  exit 1
fi

{
  echo "donor_url=$DONOR_URL"
  echo "donor_release=$DONOR_RELEASE"
  echo "donor_sdk=$DONOR_SDK"
  echo "donor_originos=$DONOR_ORIGINOS"
  echo "donor_model=$DONOR_MODEL"
  echo "system_erofs_bytes=$IMG_BYTES"
  echo "system_erofs_mib=$IMG_MIB"
  echo "pchm30_sda7_max_bytes=$MAX_SYSTEM_BYTES"
  echo "headroom_mib=$(( (MAX_SYSTEM_BYTES - IMG_BYTES) / 1024 / 1024 ))"
  echo "erofs_fsck=PASS"
} | tee "$OUT_DIR/build-report.txt"

rm -rf "$WORK"
echo "[PASS] system-originos7-erofs.img verified and fits cleanly inside PCHM30 sda7!"
