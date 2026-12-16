#!/bin/bash
# MotoPeek iOS 一键打包 IPA（请在 Mac 上双击运行）
# 默认产出【未签名 IPA】（与常见的 *-unsigned.ipa 同类），无需任何账号，一定能出文件。
# 若填了 Apple Team ID，会额外产出一个可真机安装的签名版 IPA。
set -euo pipefail
cd "$(dirname "$0")"

echo "============================================"
echo " MotoPeek iOS 一键打包 IPA"
echo "============================================"

if [[ "$(uname)" != "Darwin" ]]; then
  echo "此脚本只能在 macOS 上运行（当前不是 Mac）。"
  echo "请把整个 MotoPeek 文件夹拷到 Mac 上再运行；或直接用云端 GitHub Actions（见 .github/workflows/build-ipa.yml）。"
  exit 1
fi
if ! command -v xcodebuild >/dev/null 2>&1; then
  echo "未找到 xcodebuild，请先安装 Xcode，或执行： xcode-select --install"
  exit 1
fi

WORKSPACE="MotoPeek.xcworkspace"
SCHEME="MotoPeek"
DERIVED="$(pwd)/.build-ios"
OUT="$(pwd)/IPA输出"
mkdir -p "$OUT"

echo "▶ 安装高德 SDK 依赖（CocoaPods）…"
if ! command -v pod >/dev/null 2>&1; then
  echo "未找到 CocoaPods，请先安装： sudo gem install cocoapods"
  exit 1
fi
# 用锁定的高德版本（已验证可编译），不要 --repo-update 拉到不兼容的新版
pod install

echo "▶ 编译未签名 App…"
xcodebuild -workspace "$WORKSPACE" -scheme "$SCHEME" -configuration Release \
  -destination 'generic/platform=iOS' \
  -derivedDataPath "$DERIVED" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO DEVELOPMENT_TEAM= \
  build

APP="$DERIVED/Build/Products/Release-iphoneos/MotoPeek.app"
if [[ ! -d "$APP" ]]; then
  echo "编译失败：未找到 $APP"; exit 1
fi

VERSION=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Info.plist" 2>/dev/null || echo "1.0")
BUILD=$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$APP/Info.plist" 2>/dev/null || echo "1")

echo "▶ 打包未签名 IPA…"
STAGE="$(mktemp -d /tmp/MotoPeekPayload.XXXXXX)"
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/Payload"
ditto "$APP" "$STAGE/Payload/MotoPeek.app"
find "$STAGE" -name _CodeSignature -type d -prune -exec rm -rf {} +
find "$STAGE" -name embedded.mobileprovision -delete
UNSIGNED="$OUT/MotoPeek-$VERSION-build$BUILD-unsigned.ipa"
rm -f "$UNSIGNED"
(cd "$STAGE" && /usr/bin/zip -qry "$UNSIGNED" Payload)

echo "✅ 未签名 IPA 已生成：$UNSIGNED"
echo "   sha256: $(shasum -a 256 "$UNSIGNED" | awk '{print $1}')"

# ---- 可选：签名版（真机可直接安装）----
if [[ -z "${TEAM_ID:-}" ]]; then
  read -r -p "输入 Apple Team ID 生成可安装的签名版（个人免费 Apple ID 即可，7 天有效；直接回车跳过）: " TEAM_ID || true
fi
if [[ -n "${TEAM_ID:-}" ]]; then
  echo "▶ 尝试生成签名版（Team: $TEAM_ID）…"
  set +e
  xcodebuild -workspace "$WORKSPACE" -scheme "$SCHEME" -configuration Release \
    -destination 'generic/platform=iOS' \
    -derivedDataPath "$DERIVED" \
    -archivePath "$DERIVED/MotoPeek.xcarchive" \
    CODE_SIGNING_ALLOWED=YES DEVELOPMENT_TEAM="$TEAM_ID" \
    -allowProvisioningUpdates archive >"$OUT/archive.log" 2>&1
  ARCHIVE_OK=$?
  set -e
  if [[ $ARCHIVE_OK -eq 0 ]]; then
    cat > "$DERIVED/ExportOptions.plist" <<EOF_PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>development</string>
  <key>teamID</key><string>${TEAM_ID}</string>
  <key>signingStyle</key><string>automatic</string>
  <key>stripSwiftSymbols</key><true/>
</dict></plist>
EOF_PLIST
    xcodebuild -exportArchive -archivePath "$DERIVED/MotoPeek.xcarchive" \
      -exportOptionsPlist "$DERIVED/ExportOptions.plist" -exportPath "$OUT" \
      >"$OUT/export.log" 2>&1 || true
  fi
  SIGNED=$(find "$OUT" -maxdepth 1 -name "MotoPeek*.ipa" ! -name "*-unsigned.ipa" | head -n1)
  if [[ -n "$SIGNED" ]]; then
    echo "✅ 签名版 IPA：$SIGNED（详见 $OUT/archive.log / export.log）"
  else
    echo "签名版生成失败（看 $OUT/archive.log），但未签名版已成功产出，可用爱思助手等自签安装。"
  fi
fi

echo "============================================"
echo "安装未签名 IPA：爱思助手 / 兔兔助手『安装 IPA』，或 AltStore / Sideloadly 自签。"
echo "============================================"
