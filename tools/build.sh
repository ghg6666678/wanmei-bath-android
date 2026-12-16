#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# 手工构建 APK（不依赖 Gradle / Android Studio）
#
# 需要：
#   JDK 8+（javac、keytool 在 PATH）
#   Android SDK：build-tools（aapt2/d8/zipalign/apksigner）+ platform（android.jar）
#   Python 3（把 dex 塞进 apk 时用到）
#
# 通过环境变量指定 SDK（都不设则用 $ANDROID_SDK 的标准布局）：
#   ANDROID_SDK            SDK 根目录
#   ANDROID_BUILD_TOOLS    build-tools 目录，例如 $ANDROID_SDK/build-tools/34.0.0
#   ANDROID_PLATFORM       platform 目录，1.1.3.14 起【必须是 android-36 或更高】
#   KEYSTORE_PASS          签名密码（默认 bath123，仅自用）
#   KEYSTORE_ALLOW_GEN     =1 才允许在证书缺失时生成新证书（默认报错退出，防静默换签）
#
# 为什么要求 36：MainActivity 直接调用 Notification.Builder.setShortCriticalText /
# Notification.FLAG_PROMOTED_ONGOING / NotificationManager.canPostPromotedNotifications
# 这些 API 36 公开方法（不再反射）。用旧 android.jar 编译会直接报找不到符号，
# 而不是悄悄地退化——这是有意的，能挡住「用错 SDK 还以为构建成功」。
# 注意 targetSdkVersion 仍是 34，升级的只是编译期类型检查。
set -e

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
# Windows 上的 javac/aapt2 不认 /d/xxx 这种 MSYS 路径，统一转成 D:/xxx
if command -v cygpath >/dev/null 2>&1; then
  HERE="$(cygpath -m "$HERE")"
  ROOT="$(cygpath -m "$ROOT")"
fi
OUT="$ROOT/build"

SDK="${ANDROID_SDK:-${ANDROID_HOME:-}}"
BT="${ANDROID_BUILD_TOOLS:-}"
PLAT="${ANDROID_PLATFORM:-}"

if [ -z "$BT" ] && [ -n "$SDK" ]; then
  BT="$(ls -d "$SDK"/build-tools/* 2>/dev/null | sort -V | tail -1)"
fi
if [ -z "$PLAT" ] && [ -n "$SDK" ]; then
  PLAT="$(ls -d "$SDK"/platforms/android-* 2>/dev/null | sort -V | tail -1)"
fi
if [ -z "$BT" ] || [ -z "$PLAT" ]; then
  echo "找不到 Android SDK，请设置 ANDROID_SDK（或 ANDROID_BUILD_TOOLS / ANDROID_PLATFORM）"
  exit 1
fi
PLATJAR="$PLAT/android.jar"
echo "build-tools: $BT"
echo "platform   : $PLAT"
# 编译期硬下限：低于 36 就没有上面那些 API，直接给出可操作的提示
if [ ! -f "$PLATJAR" ] || ! javap -classpath "$PLATJAR" 'android.app.Notification$Builder' 2>/dev/null | grep -q "setShortCriticalText"; then
  echo "错误：需要 API 36 (android-36) 或更高的 platform，当前：$PLAT" >&2
  echo "     请设置 ANDROID_PLATFORM=\$ANDROID_SDK/platforms/android-36" >&2
  exit 1
fi

rm -rf "$OUT"
mkdir -p "$OUT/compiled" "$OUT/classes" "$OUT/dex"

# APK 里内置一份隐私政策（离线兜底）。它是从 site/policy.json 生成的，
# 没重新生成的话，包内条文与官网/远程版本就对不上——而界面上看不出任何异常。
echo "[0/6] 隐私政策一致性"
python "$HERE/gen_policy.py" --check

echo "[1/6] 编译资源"
"$BT/aapt2.exe" compile --dir "$ROOT/res" -o "$OUT/compiled/res.zip"

echo "[2/6] 链接资源与清单"
"$BT/aapt2.exe" link \
  -o "$OUT/base.apk" \
  -I "$PLATJAR" \
  --manifest "$ROOT/AndroidManifest.xml" \
  -A "$ROOT/assets" \
  --java "$OUT/gen" \
  --min-sdk-version 26 \
  --target-sdk-version 34 \
  --auto-add-overlay \
  "$OUT/compiled/res.zip" 2>&1 | grep -v "^$" || true

echo "[3/6] 编译 Java"
find "$ROOT/src" -name "*.java" > "$OUT/sources.txt"
find "$OUT/gen" -name "*.java" >> "$OUT/sources.txt" 2>/dev/null || true
javac -source 1.8 -target 1.8 -encoding UTF-8 -nowarn \
  -bootclasspath "$PLATJAR;$BT/core-lambda-stubs.jar" \
  -classpath "$PLATJAR" \
  -d "$OUT/classes" \
  @"$OUT/sources.txt"

echo "[4/6] 转 dex"
find "$OUT/classes" -name "*.class" > "$OUT/classes.txt"
"$BT/d8.bat" --lib "$PLATJAR" --min-api 26 --output "$OUT/dex" @"$OUT/classes.txt" 2>&1 | tail -5

echo "[5/6] 打包"
python - "$OUT" <<'PY'
import sys, os, zipfile, shutil
out = sys.argv[1]
src = os.path.join(out, 'base.apk')
dst = os.path.join(out, 'app-unsigned.apk')
shutil.copyfile(src, dst)
with zipfile.ZipFile(dst, 'a', zipfile.ZIP_DEFLATED) as z:
    z.write(os.path.join(out, 'dex', 'classes.dex'), 'classes.dex')
print('  packed ->', dst, os.path.getsize(dst), 'bytes')
PY

echo "[6/6] 对齐与签名"
"$BT/zipalign.exe" -f -p 4 "$OUT/app-unsigned.apk" "$OUT/app-aligned.apk"

KS="$ROOT/keystore/bath.keystore"
PASS="${KEYSTORE_PASS:-bath123}"
# 正式证书随仓库提交（.gitignore 放行 keystore/bath.keystore）。
# 2026-11-19 事故：证书原本只存在于临时构建目录里（gitignore 掉了），某次
# 直接在仓库里构建时本脚本静默 keytool -genkeypair 生成了一把新证书，
# 1.2.0 就这样被换签，全体老用户覆盖安装全部签名冲突。
# 从此：证书缺失 = 构建失败，绝不静默生成。
mkdir -p "$ROOT/keystore"
if [ ! -f "$KS" ]; then
  if [ "${KEYSTORE_ALLOW_GEN:-}" = "1" ]; then
    echo "  KEYSTORE_ALLOW_GEN=1：生成全新证书（与所有已发布版本签名冲突，仅限真正的首版）"
    keytool -genkeypair -keystore "$KS" -alias bath -keyalg RSA -keysize 2048 \
      -validity 10000 -storepass "$PASS" -keypass "$PASS" \
      -dname "CN=Bath Helper, OU=Self, O=Self, L=Beijing, ST=Beijing, C=CN" 2>&1 | tail -2
  else
    echo "错误：找不到签名证书 $KS" >&2
    echo "  证书已随仓库提交，先 git checkout 还原该文件；脚本不会再静默生成" >&2
    echo "  新证书（那会与所有已安装版本签名冲突）。确属全新首版才用 KEYSTORE_ALLOW_GEN=1。" >&2
    exit 1
  fi
fi

"$BT/apksigner.bat" sign --ks "$KS" --ks-pass "pass:$PASS" --key-pass "pass:$PASS" \
  --v1-signing-enabled true --v2-signing-enabled true --v3-signing-enabled true \
  --out "$OUT/bath.apk" "$OUT/app-aligned.apk" 2>&1 | tail -3

echo ""
echo "完成: $OUT/bath.apk"
ls -la "$OUT/bath.apk"
echo ""
echo "自检: python tools/audit_apk.py"
