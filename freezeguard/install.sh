#!/bin/zsh
# 安装 FreezeGuard（需要管理员密码）
set -e
HERE="${0:A:h}"
APPD="/Library/Application Support/FreezeGuard"
U=${SUDO_USER:-$USER}; UID_=$(id -u $U)
[[ $EUID -eq 0 ]] || { echo "请用：sudo zsh install.sh"; exit 1; }
[[ -x "$HERE/FreezeGuardProbe" ]] || swiftc -O -o "$HERE/FreezeGuardProbe" "$HERE/FreezeGuardProbe.swift"
mkdir -p "$APPD" /Library/Logs/FreezeGuard /usr/local/bin
cp "$HERE/freezeguardd.py" "$HERE/FreezeGuardProbe" "$APPD/"
[[ -f "$APPD/config.json" ]] || cp "$HERE/config.json" "$APPD/config.json"
chmod 755 "$APPD/freezeguardd.py" "$APPD/FreezeGuardProbe"; chmod 644 "$APPD/config.json"
chown -R root:wheel "$APPD"
cp "$HERE/freezeguard" /usr/local/bin/freezeguard; chmod 755 /usr/local/bin/freezeguard
chmod 755 /Library/Logs/FreezeGuard
cp "$HERE/com.jason.freezeguard.plist" /Library/LaunchDaemons/
cp "$HERE/com.jason.freezeguard.probe.plist" /Library/LaunchAgents/
chown root:wheel /Library/LaunchDaemons/com.jason.freezeguard.plist /Library/LaunchAgents/com.jason.freezeguard.probe.plist
chmod 644 /Library/LaunchDaemons/com.jason.freezeguard.plist /Library/LaunchAgents/com.jason.freezeguard.probe.plist
launchctl bootout system/com.jason.freezeguard 2>/dev/null || true
launchctl bootstrap system /Library/LaunchDaemons/com.jason.freezeguard.plist
launchctl bootout gui/$UID_/com.jason.freezeguard.probe 2>/dev/null || true
launchctl bootstrap gui/$UID_ /Library/LaunchAgents/com.jason.freezeguard.probe.plist
sleep 3
/usr/local/bin/freezeguard status
echo "\n✅ FreezeGuard 已安装，开机自动运行。"
