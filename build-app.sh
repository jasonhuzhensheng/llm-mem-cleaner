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
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$APP"
echo "Built $APP"

# --install: copy to ~/Applications so the login item points at a stable path.
if [[ "$1" == "--install" ]]; then
  pkill -x LLMMemCleaner || true
  mkdir -p ~/Applications
  rm -rf ~/Applications/LLMMemCleaner.app "$HOME/Applications/AI内存.app"  # old name too
  cp -R "$APP" ~/Applications/
  open "$HOME/Applications/AI内存.app"
  echo "Installed to ~/Applications/AI内存.app"
fi
