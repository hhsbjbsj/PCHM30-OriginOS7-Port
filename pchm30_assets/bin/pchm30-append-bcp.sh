#!/system/bin/sh
# Append android.hidl.base-V1.0-java.jar at the END of BOOTCLASSPATH in-place so:
# 1. Original 66-jar prefix is preserved -> ART loads all prebuilt .odex natively.
# 2. Frozen A11 HIDL 1.1 IRadioConfig resolves android.hidl.base.V1_0.IBase (Dual IMEI + Baseband).
# 3. android.hidl.manager-V1.0-java.jar is NOT added (prevents FingerprintUI R8 ClassCastException).
ENV_FILE="/data/system/environ/classpath"
JAR="/system/framework/android.hidl.base-V1.0-java.jar"
[ -f "$ENV_FILE" ] || exit 0
CONTENT=$(cat "$ENV_FILE")
case "$CONTENT" in
  *"$JAR"*) exit 0 ;;
esac
OUT=""
NL="
"
while IFS= read -r line || [ -n "$line" ]; do
  case "$line" in
    "export BOOTCLASSPATH "*)
      OUT="${OUT}${line}:${JAR}${NL}"
      ;;
    *)
      OUT="${OUT}${line}${NL}"
      ;;
  esac
done < "$ENV_FILE"
if [ -n "$OUT" ]; then
  printf '%s' "$OUT" > "$ENV_FILE"
fi
