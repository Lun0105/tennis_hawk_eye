#!/bin/bash
# 在 iOS 模擬器執行 app，截取 README 使用的畫面。需要 Mac 與 Xcode。
# 用法：Demo/screenshots.sh [輸出資料夾]
set -euo pipefail
cd "$(dirname "$0")/.."
OUT="${1:-docs/images}"; DEMO="$PWD/Demo"; BUILD="${TMPDIR:-/tmp}/tennis-screenshots"
DEVICE="${DEVICE:-iPhone 16 Pro}"
mkdir -p "$OUT"
xcodebuild build -quiet -project TennisUmpire.xcodeproj -scheme TennisUmpire -configuration Debug \
  -destination "platform=iOS Simulator,name=$DEVICE" -derivedDataPath "$BUILD"
xcrun simctl bootstatus "$DEVICE" -b
xcrun simctl install "$DEVICE" "$BUILD/Build/Products/Debug-iphonesimulator/TennisUmpire.app"
status=0
for screen in ${SCREENS:-setup scoring calibration live out pending replay}; do
  rm -f "$DEMO/ready"
  xcrun simctl launch --terminate-running-process "$DEVICE" com.example.TennisUmpire \
    -demoScreen "$screen" -demoDirectory "$DEMO" -AppleLanguages "(zh-Hant)" -AppleLocale zh_TW ${LAUNCH_ARGS:-}
  for _ in $(seq 240); do [ -e "$DEMO/ready" ] && break; sleep 1; done
  [ -e "$DEMO/ready" ] || { echo "error: $screen 沒有在時間內準備好"; status=1; }
  xcrun simctl io "$DEVICE" screenshot --type=png "$BUILD/$screen.png"
  # 模擬器截圖固定是直向；比賽畫面為橫式，要轉回來。
  case "$screen" in setup|scoring|panels|ended) rotate=0 ;; *) rotate=270 ;; esac
  sips -r $rotate -Z 1600 -s format jpeg -s formatOptions 85 "$BUILD/$screen.png" --out "$OUT/$screen.jpg" >/dev/null
done
rm -f "$DEMO/ready"
exit $status
