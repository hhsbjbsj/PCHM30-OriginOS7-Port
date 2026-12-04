#!/usr/bin/env python3
"""Package boot-originos7.img + system-originos7-erofs.img into a stream-verified OrangeFox/TWRP flashable ZIP."""
import os
import sys
import time
import zipfile
import zlib

if len(sys.argv) < 4:
    print("Usage: package_orangefox_zip.py <boot.img> <system-erofs.img> <out.zip> [build-report.txt]", file=sys.stderr)
    sys.exit(2)

BOOT_IMG = sys.argv[1]
SYS_IMG = sys.argv[2]
OUT_ZIP = sys.argv[3]
REPORT_IN = sys.argv[4] if len(sys.argv) >= 5 and os.path.isfile(sys.argv[4]) else None

LABEL = "vivo OriginOS 7 (Android 17 / SDK 37 / PD2454)"
BOOT_NAME = "boot-originos7.img"
MAX_SDA7 = 5473566720
CHUNK_LIMIT = 1_000_000_000

with open(SYS_IMG, "rb") as f:
    f.seek(1024)
    magic = f.read(4).hex()
total_raw = os.path.getsize(SYS_IMG)
print(f"=== Input: {SYS_IMG} ({total_raw:,} B = {total_raw/1024/1024:.1f} MiB, magic={magic}) ===", flush=True)
assert magic == "e2e1f5e0", f"Bad EROFS magic: {magic}"
assert total_raw <= MAX_SDA7, f"Exceeds PCHM30 sda7 ({MAX_SDA7}): {total_raw}"

gz_dir = os.path.join(os.path.dirname(os.path.abspath(OUT_ZIP)), "_gz_parts_tmp")
os.makedirs(gz_dir, exist_ok=True)
for old in os.listdir(gz_dir):
    os.remove(os.path.join(gz_dir, old))

part_idx = 0
part_written = 0
gz_files = []

def open_next_part():
    global part_idx, part_written
    p = os.path.join(gz_dir, f"system.img.gz.part{part_idx:02d}")
    gz_files.append(p)
    part_idx += 1
    part_written = 0
    return open(p, "wb")

out_f = open_next_part()
comp = zlib.compressobj(level=1, method=zlib.DEFLATED, wbits=16 + zlib.MAX_WBITS)

def write_gz(data):
    global out_f, part_written
    mv = memoryview(data)
    pos = 0
    while pos < len(mv):
        room = CHUNK_LIMIT - part_written
        take = min(room, len(mv) - pos)
        out_f.write(mv[pos:pos + take])
        part_written += take
        pos += take
        if part_written >= CHUNK_LIMIT:
            out_f.close()
            out_f = open_next_part()

print("=== Compressing system EROFS -> GZIP (level=1) split parts ===", flush=True)
t0 = time.time()
read_tot = 0
last_log = t0
with open(SYS_IMG, "rb") as inp:
    while True:
        raw = inp.read(4 * 1024 * 1024)
        if not raw:
            break
        read_tot += len(raw)
        gz = comp.compress(raw)
        if gz:
            write_gz(gz)
        now = time.time()
        if now - last_log >= 10.0:
            print(f"  Compressed {read_tot/1024/1024:.1f} / {total_raw/1024/1024:.1f} MiB ({(read_tot/1024/1024)/(now-t0):.1f} MiB/s)...", flush=True)
            last_log = now
tail = comp.flush()
if tail:
    write_gz(tail)
out_f.close()
assert read_tot == total_raw

total_gz = sum(os.path.getsize(p) for p in gz_files)
print(f"  GZIP parts: {len(gz_files)}, total size: {total_gz/1024/1024:.1f} MiB ({total_gz/1024**3:.2f} GiB) in {time.time()-t0:.1f}s", flush=True)

update_binary = f"""#!/sbin/sh
# OPPO A11x (PCHM30 / OP4A54) {LABEL} OrangeFox/TWRP Flashable Installer
# Single-partition EROFS inside stock sda7 (5.10 GiB) - NO GPT repartitioning required!

OUTFD="$2"
ZIPFILE="$3"

ui_print() {{
  if [ -n "$OUTFD" ] && [ -e "/proc/self/fd/$OUTFD" ]; then
    echo "ui_print $1" > "/proc/self/fd/$OUTFD"
    echo "ui_print" > "/proc/self/fd/$OUTFD"
  else
    echo "$1"
  fi
}}

abort() {{
  ui_print "[ERROR] $1"
  exit 1
}}

ui_print "============================================="
ui_print " OPPO A11x (PCHM30) {LABEL}"
ui_print " Single-Partition EROFS + Patched Boot"
ui_print "============================================="

SYS_DEV=""
BOOT_DEV=""
for p in /dev/block/by-name/system /dev/block/bootdevice/by-name/system /dev/block/sda7; do
  [ -e "$p" ] && SYS_DEV="$p" && break
done
for p in /dev/block/by-name/boot /dev/block/bootdevice/by-name/boot; do
  [ -e "$p" ] && BOOT_DEV="$p" && break
done
[ -n "$SYS_DEV" ] || abort "Cannot locate system block device!"
[ -n "$BOOT_DEV" ] || abort "Cannot locate boot block device!"
ui_print "- System block: $SYS_DEV"
ui_print "- Boot block:   $BOOT_DEV"

GZIP_CMD=""
if command -v gzip >/dev/null 2>&1; then
  GZIP_CMD="gzip -dc"
elif command -v gunzip >/dev/null 2>&1; then
  GZIP_CMD="gunzip -c"
elif command -v busybox >/dev/null 2>&1; then
  GZIP_CMD="busybox gzip -dc"
else
  abort "gzip/gunzip not found in Recovery!"
fi

umount /system_root 2>/dev/null || true
umount /system 2>/dev/null || true
umount /vendor 2>/dev/null || true

ui_print "- [1/4] Flashing {BOOT_NAME} -> boot..."
unzip -p "$ZIPFILE" images/{BOOT_NAME} | dd of="$BOOT_DEV" bs=4M conv=fsync || abort "Failed to flash boot!"
sync

ui_print "- [2/4] Streaming system EROFS image -> system (takes ~60-90s)..."
PARTS="$(unzip -l "$ZIPFILE" | awk '/images\\/system\\.img\\.gz\\.part/{{print $4}}' | sort)"
[ -n "$PARTS" ] || abort "No system.img.gz.part* found inside ZIP!"
(
  for part in $PARTS; do
    unzip -p "$ZIPFILE" "$part" || exit 1
  done
) | $GZIP_CMD | dd of="$SYS_DEV" bs=4M conv=fsync || abort "Failed to stream system EROFS image!"
sync

ui_print "- [3/4] Verifying on-device EROFS magic @ offset 1024..."
MAGIC="$(dd if="$SYS_DEV" bs=1 skip=1024 count=4 2>/dev/null | od -An -tx1 | tr -d ' \\n\\r')"
ui_print "  On-device magic: $MAGIC (expected: e2e1f5e0)"
[ "$MAGIC" = "e2e1f5e0" ] || abort "EROFS magic verification FAILED ($MAGIC)!"

ui_print "- [4/4] Cleaning package, resource & dalvik caches..."
rm -rf /data/system/package_cache/* /data/resource-cache/* /data/dalvik-cache/* 2>/dev/null || true
mount /cache 2>/dev/null || true
rm -rf /cache/* 2>/dev/null || true
sync

ui_print "============================================="
ui_print " [SUCCESS] {LABEL} Flashed!"
ui_print " - First time from another ROM: Format Data"
ui_print " - Upgrade from same version: Reboot directly"
ui_print "============================================="
exit 0
""".replace("\r\n", "\n")

updater_script = "# Dummy updater-script (real logic in update-binary)\n"
extra_report = open(REPORT_IN, "r", encoding="utf-8", errors="replace").read() if REPORT_IN else ""
build_report = extra_report + f"""target=OPPO A11x (PCHM30 / OP4A54, SM6125, frozen Android 11 vendor+odm)
version=v19-verified
selinux_mode=permissive
system_erofs_bytes={total_raw}
system_erofs_mib={total_raw/1024/1024:.1f}
erofs_magic={magic}
"""

readme = f"""OPPO A11x (PCHM30 / OP4A54) {LABEL} 橙狐 (OrangeFox) 一体化卡刷包
====================================================================
底包: vivo OriginOS 7 (Android 17 / SDK 37 / PD2454_A_17.2.11.4.W10.V000L1)
System EROFS: {total_raw:,} bytes ({total_raw/1024/1024:.1f} MiB) <= 5,473,566,720 bytes (5,220 MiB)
无需重分区，不改动底层 vendor / odm / dtbo / vbmeta / recovery！

实机已验证正常功能（v19）：
- 亮屏开机、开机引导、OriginOS 7 桌面与 60Hz LCD 水滴屏适配（54px 水滴、无大黑边、LCD 最低亮度 0.025）
- Adreno 610 原生 OpenGL ES 3.2 硬件加速与全量预编译 .odex 原生运行（高流畅、低后台功耗、零崩溃循环）
- 双卡与高通基带识别（Q_V1_P14，双 IMEI 完整在线）
- vivo 账号登录与安全验证（WebView + 字体链接完整修复）
- 后置实体指纹录入与解锁（pchm30-fingerprint-bridge + FingerprintUI 零崩溃）
- 相机正常取景与拍照（修复 IVivoCameraProvider 10 秒超时阻塞，53ms 秒开 8 路相机设备）
- 外放/耳机音频、Wi-Fi、蓝牙、23 路传感器、USB MTP/PTP/ADB 与 OTG

刷机步骤：
1. 进入 OrangeFox Recovery；
2. 直接选择本 ZIP 滑动刷入（自动刷入 boot 与 system EROFS 并校验 magic=e2e1f5e0）；
3. 首次从其他系统刷入请执行 Format Data（格式化 Data，输入 yes）；同版本覆盖升级可直接重启；
4. 重启系统即可。
"""

tmp_zip = OUT_ZIP + ".tmp"
if os.path.exists(tmp_zip):
    os.remove(tmp_zip)
print(f"=== Packing OrangeFox Flashable ZIP -> {tmp_zip} ===", flush=True)
with zipfile.ZipFile(tmp_zip, "w", compression=zipfile.ZIP_STORED, allowZip64=True) as zf:
    zf.writestr("META-INF/com/google/android/update-binary", update_binary.encode("utf-8"))
    zf.writestr("META-INF/com/google/android/updater-script", updater_script.encode("utf-8"))
    zf.writestr("README_刷机说明.txt", readme.encode("utf-8"))
    zf.writestr("build-report.txt", build_report.encode("utf-8"))
    zf.write(BOOT_IMG, f"images/{BOOT_NAME}")
    for gp in gz_files:
        zf.write(gp, f"images/{os.path.basename(gp)}")

print("=== Verifying ZIP structure & GZIP stream integrity ===", flush=True)
with zipfile.ZipFile(tmp_zip, "r") as zf:
    names = zf.namelist()
    assert f"images/{BOOT_NAME}" in names
    assert "META-INF/com/google/android/update-binary" in names
    decomp = zlib.decompressobj(16 + zlib.MAX_WBITS)
    ver_bytes = 0
    first_2k = bytearray()
    for gp in gz_files:
        with zf.open(f"images/{os.path.basename(gp)}", "r") as zm:
            while True:
                b = zm.read(4 * 1024 * 1024)
                if not b:
                    break
                dec = decomp.decompress(b)
                if len(first_2k) < 2048:
                    first_2k.extend(dec[:2048 - len(first_2k)])
                ver_bytes += len(dec)
    dec = decomp.flush()
    ver_bytes += len(dec)
    ver_magic = bytes(first_2k[1024:1028]).hex()
    assert ver_bytes == total_raw, f"Mismatch: {ver_bytes} != {total_raw}"
    assert ver_magic == "e2e1f5e0", f"Restored magic mismatch: {ver_magic}"
    print(f"  [PASS] ZIP verified! Restores exact {ver_bytes:,} B ({ver_bytes/1024/1024:.1f} MiB), magic={ver_magic}!", flush=True)

for gp in gz_files:
    os.remove(gp)
try:
    os.rmdir(gz_dir)
except OSError:
    pass

final_sz = os.path.getsize(tmp_zip)
os.replace(tmp_zip, OUT_ZIP)
print(f"[SUCCESS] Created {OUT_ZIP} ({final_sz:,} B = {final_sz/1024**3:.2f} GiB)!", flush=True)
