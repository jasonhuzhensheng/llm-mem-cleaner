#!/bin/zsh
[[ $EUID -eq 0 ]] || { echo "请用：sudo zsh uninstall.sh"; exit 1; }
U=${SUDO_USER:-$USER}
launchctl bootout system/com.jason.freezeguard 2>/dev/null
launchctl bootout gui/$(id -u $U)/com.jason.freezeguard.probe 2>/dev/null
rm -f /Library/LaunchDaemons/com.jason.freezeguard.plist /Library/LaunchAgents/com.jason.freezeguard.probe.plist /usr/local/bin/freezeguard
rm -rf "/Library/Application Support/FreezeGuard"
echo "已卸载（日志保留在 /Library/Logs/FreezeGuard）"
