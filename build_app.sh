#!/bin/bash
# 编译并启动 悬浮下单 QuickOrder（独立新 App，不触碰盯盘项目）
# 签名证书默认 "Dingpan Local Signer"（辅助功能授权可跨重编译保留）；
# 可用环境变量覆盖：QO_SIGN_IDENTITY=<证书名> / QO_BUNDLE_ID=<bundle id> / QO_ADHOC=1（显式 ad-hoc）。不打印证书内容。
set -e -o pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
APP="$DIR/悬浮下单.app"
IDENTITY="${QO_SIGN_IDENTITY:-Dingpan Local Signer}"
BUNDLE_ID="${QO_BUNDLE_ID:-com.hermes.stock.quickorder}"
EXEC="QuickOrder"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/quickorder-build.XXXXXX")"
STAGE="$WORK/悬浮下单.app"
ROLLBACK=0
cleanup() {
  if [ "$ROLLBACK" = 1 ] && [ -d "$WORK/悬浮下单.app.old" ]; then
    [ -d "$APP" ] && rm -rf "$APP"
    mv "$WORK/悬浮下单.app.old" "$APP"
    echo "⚠️ 构建/启动失败，已回滚旧 App" >&2
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT

echo "==> 组装临时 bundle：$STAGE"
mkdir -p "$STAGE/Contents/MacOS" "$STAGE/Contents/Resources"
cat > "$STAGE/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
  <key>CFBundleExecutable</key><string>$EXEC</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleName</key><string>悬浮下单</string>
  <key>CFBundleDisplayName</key><string>悬浮下单</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.1</string>
  <key>CFBundleVersion</key><string>2</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>LSApplicationCategoryType</key><string>public.app-category.finance</string>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST

echo "==> swiftc -O 编译"
swiftc -parse-as-library -O -swift-version 5 \
  -o "$STAGE/Contents/MacOS/$EXEC" \
  "$DIR/QuickOrderApp.swift" \
  "$DIR/PureLogic.swift" \
  "$DIR/OrderEngine.swift" \
  "$DIR/CurrentStock.swift" \
  "$DIR/GlobalHotkey.swift" \
  "$DIR/PureParsers.swift" \
  "$DIR/FillReader.swift" \
  "$DIR/QuoteFetcher.swift"
chmod +x "$STAGE/Contents/MacOS/$EXEC"

echo "==> 签名身份检查"
if [ "${QO_ADHOC:-0}" = "1" ]; then
  SIGN_ID="-"
  echo "⚠️ QO_ADHOC=1：显式使用 ad-hoc 签名（重编译后辅助功能授权可能需要重新授予）"
else
  if ! security find-identity -v -p codesigning 2>/dev/null | grep -Fq -- "$IDENTITY"; then
    echo "❌ 未找到本地签名证书「$IDENTITY」，拒绝 ad-hoc 回退，构建中止（旧 App 未动）。如需 ad-hoc 请显式设置 QO_ADHOC=1。" >&2
    exit 1
  fi
  SIGN_ID="$IDENTITY"
fi
codesign --force --deep --identifier "$BUNDLE_ID" -s "$SIGN_ID" "$STAGE" >/dev/null
echo "签名：$SIGN_ID"

echo "==> 验证签名与可执行"
codesign --verify --deep --strict --verbose=1 "$STAGE"
[ -x "$STAGE/Contents/MacOS/$EXEC" ] || { echo "❌ 可执行文件缺失，构建中止。" >&2; exit 1; }
file "$STAGE/Contents/MacOS/$EXEC" | grep -q 'Mach-O' || { echo "❌ 产物不是 Mach-O，构建中止。" >&2; exit 1; }
xattr -dr com.apple.quarantine "$STAGE" 2>/dev/null || true

echo "==> 停旧 App 并原子替换"
PID=$(pgrep -f "$APP/Contents/MacOS/$EXEC" | head -1 || true)
[ -n "$PID" ] && kill "$PID" || true
sleep 0.5
if [ -d "$APP" ]; then
  mv "$APP" "$WORK/悬浮下单.app.old"
  ROLLBACK=1
fi
if ! mv "$STAGE" "$APP"; then
  echo "❌ 原子替换失败，构建中止。" >&2
  exit 1
fi

echo "==> 启动新 App"
if ! open "$APP"; then
  echo "❌ App 启动失败，构建中止。" >&2
  exit 1
fi
sleep 1
NEWPID=$(pgrep -f "$APP/Contents/MacOS/$EXEC" | head -1 || true)
if [ -z "$NEWPID" ]; then
  echo "❌ App 启动后进程未存活，构建中止。" >&2
  exit 1
fi
ROLLBACK=0
echo "✅ 已编译、签名并启动 $APP（pid $NEWPID）"
