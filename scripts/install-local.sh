#!/bin/zsh
# Local installation: keep the existing Applications location and login startup.
set -euo pipefail
cd "${0:A:h:h}"
zsh scripts/build-app.sh
# Respect the app's existing system Applications location when upgrading the
# renamed product. The environment override is for an explicitly chosen location.
if [[ -n "${CHERRY_INSTALL_DIRECTORY:-}" ]]; then
    install_directory="$CHERRY_INSTALL_DIRECTORY"
elif [[ -d "/Applications/本机管家.app" || -d "/Applications/Cherry blossom.app" ]]; then
    install_directory="/Applications"
else
    install_directory="$HOME/Applications"
fi
installed="$install_directory/Cherry blossom.app"
staged="$install_directory/.Cherry-blossom-update.app"
backup_root="$HOME/Library/Application Support/MiniCare/Backups"
mkdir -p "${installed:h}" "$backup_root"
if [[ -e "$staged" ]]; then
    print -u2 "上次更新的暂存目录仍存在，请先检查：$staged"
    exit 1
fi
/usr/bin/ditto "$PWD/build/Cherry blossom.app" "$staged"
codesign --verify --deep --strict "$staged"
for previous_app in "$installed" "$HOME/Applications/Cherry blossom.app" "$HOME/Applications/本机管家.app" "/Applications/本机管家.app"; do
if [[ -x "$previous_app/Contents/MacOS/MiniCare" ]]; then
    # Retire the old helper before replacing its executable and its code signature.
    "$previous_app/Contents/MacOS/MiniCare" --unregister-login
    "$previous_app/Contents/MacOS/MiniCare" --quit-all
    # NSRunningApplication.terminate is asynchronous. Wait before replacing and
    # reopening so Launch Services cannot hand the new request to the old process.
    for attempt in {1..50}; do
        if ! /usr/bin/pgrep -x MiniCare >/dev/null && ! /usr/bin/pgrep -x MiniCarePanel >/dev/null; then break; fi
        sleep 0.1
    done
    # A quick-panel result sheet can defer AppKit's normal quit event. The panel
    # owns no documents or file operations, so terminate that transient process.
    if /usr/bin/pgrep -x MiniCarePanel >/dev/null; then
        /usr/bin/pkill -TERM -x MiniCarePanel || true
        sleep 0.2
    fi
    if /usr/bin/pgrep -x MiniCare >/dev/null || /usr/bin/pgrep -x MiniCarePanel >/dev/null; then
        print -u2 "界面进程仍在退出，请稍后重新安装。暂存应用保留：$staged"
        exit 1
    fi
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$previous_app" || true
    mv "$previous_app" "$backup_root/${previous_app:t:r}-$(date +%Y%m%d-%H%M%S).app"
fi
done
mv "$staged" "$installed"
touch "$installed" "$installed/Contents/Library/MiniCarePanel.app" "$installed/Contents/Library/LoginItems/MiniCareMonitor.app"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$installed"
for nested in "$installed/Contents/Library/MiniCarePanel.app" "$installed/Contents/Library/LoginItems/MiniCareMonitor.app" "$installed/Contents/Library/CherryAgent.app"; do
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$nested"
done
"$installed/Contents/MacOS/MiniCare" --register-login
open "$installed"
print "已安装：$installed"
