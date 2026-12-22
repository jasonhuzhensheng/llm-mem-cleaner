#!/bin/zsh
# Builds a release binary and wraps it in a menu-bar-only .app bundle (no Dock icon).
set -e
cd "$(dirname "$0")"
# -Osize: this app is UI/syscall-bound, so smaller code beats aggressive inlining. dead_strip drops unused code.
VERSION=$(cat VERSION)
swift build -c release -Xswiftc -Osize -Xlinker -dead_strip
APP="build/AI内存.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"  # regenerate with: swift scripts/make-icon.swift
cp -R Resources/diskclean "$APP/Contents/Resources/"  # 磁盘清理窗口：Python 后台 + 网页界面
rm -rf "$APP/Contents/Resources/diskclean/__pycache__"
cp .build/release/LLMMemCleaner "$APP/Contents/MacOS/"
strip -x "$APP/Contents/MacOS/LLMMemCleaner"  # drop local symbols (must happen before signing)
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>AI内存</string>
  <key>CFBundleDisplayName</key><string>AI内存</string>
  <key>CFBundleIdentifier</key><string>local.llm-mem-cleaner</string>
  <key>CFBundleExecutable</key><string>LLMMemCleaner</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>NSHumanReadableCopyright</key><string>作者：Jason Hu</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>MenuHubSupported</key><true/>
  <key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict></plist>
PLIST
# 用钥匙串里固定的开发证书签名：隐私权限按签名记，ad-hoc 每次重新编译 cdhash 都变、权限就丢；没有证书才退回 ad-hoc
SIGN_ID="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk '/"Apple Development: /{print $2; exit}')}"
xattr -cr "$APP"
if [ -x "$HOME/.claude/snippets/app-identity.sh" ]; then "$HOME/.claude/snippets/app-identity.sh" "$APP"; fi   # 作者、后台进程名
codesign --force --timestamp=none --sign "${SIGN_ID:--}" "$APP"
echo "Built $APP"

# --install: copy to ~/Applications so the login item points at a stable path.
if [[ "$1" == "--install" ]]; then
  pkill -f "/MacOS/(LLMMemCleaner|AI内存)" || true
  mkdir -p ~/Applications
  # 旧版留一份备份（只留最近一份，更早的进废纸篓），装坏了换回去就行
  OLD="$HOME/Applications/AI内存.app"
  for b in "$OLD".bak-*(N) ~/Applications/LLMMemCleaner.app(N); do trash "$b"; done
  [[ -d "$OLD" ]] && mv "$OLD" "$OLD.bak-$(date +%F)"
  ditto "$APP" "$OLD"
  open -g "$HOME/Applications/AI内存.app"
  echo "Installed to ~/Applications/AI内存.app"
fi
