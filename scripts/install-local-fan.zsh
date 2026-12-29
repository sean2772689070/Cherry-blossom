#!/bin/zsh
# Register the locally signed fan service, replacing the legacy root service.
set -euo pipefail
umask 077

bundle='/Applications/Cherry blossom.app'
new_label='local.sean.MiniCare.fan'
old_label='com.sean.MiniCare.privileged'
source="${2:-$bundle/Contents/Library/CherryFan}"
old_plist="/Library/LaunchDaemons/$old_label.plist"
old_executable="/Library/PrivilegedHelperTools/$old_label"
new_plist="/Library/LaunchDaemons/$new_label.plist"
new_executable="/Library/PrivilegedHelperTools/$new_label"

identity="${1:-}"
[[ "$EUID" == 0 && "$identity" =~ '^[A-Fa-f0-9]{40}$' ]]
[[ -f "$source" && ! -L "$source" ]]
[[ ! -L "$new_plist" && ! -L "$new_executable" ]]
if [[ -e "$new_plist" || -e "$new_executable" ]]; then
  [[ -f "$new_plist" && -f "$new_executable" && "$(/usr/bin/stat -f '%u' "$new_plist")" == 0 ]]
  [[ "$(/usr/libexec/PlistBuddy -c 'Print :Label' "$new_plist")" == "$new_label" ]]
fi

backup_root='/Library/Application Support/Cherry blossom Rollback'
if [[ ! -e "$backup_root" ]]; then
  /usr/bin/install -d -o root -g wheel -m 700 "$backup_root"
fi
[[ ! -L "$backup_root" && "$(/usr/bin/stat -f '%u %Lp' "$backup_root")" == '0 700' ]]
backup="$(/usr/bin/mktemp -d "$backup_root/fan.XXXXXXXX")"
requirement="identifier \"$new_label\" and certificate leaf = H\"$identity\""
/usr/bin/install -o root -g wheel -m 755 "$source" "$backup/new-helper"
/usr/bin/codesign --verify --strict -R="$requirement" "$backup/new-helper"

cat > "$backup/new.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>$new_label</string>
<key>ProgramArguments</key><array><string>$new_executable</string></array>
<key>RunAtLoad</key><true/>
<key>KeepAlive</key><true/>
<key>ThrottleInterval</key><integer>15</integer>
<key>ProcessType</key><string>Background</string>
</dict></plist>
PLIST
/usr/bin/plutil -lint "$backup/new.plist"

old_stopped=false
new_staged=false
existing_stopped=false
committed=false
wait_unloaded() {
  local label="$1"
  for attempt in {1..30}; do
    if ! /bin/launchctl print "system/$label" >/dev/null 2>&1; then
      return 0
    fi
    /bin/sleep 0.2
  done
  return 1
}

bootstrap() {
  local label="$1" plist="$2" error
  for attempt in {1..15}; do
    if /bin/launchctl print "system/$label" >/dev/null 2>&1; then
      return 0
    fi
    if error="$(/bin/launchctl bootstrap system "$plist" 2>&1)"; then
      return 0
    fi
    /bin/sleep 0.3
  done
  print -u2 -- "$error"
  return 1
}

rollback() {
  if [[ "$committed" == false ]]; then
    if [[ "$new_staged" == true ]]; then
      /bin/launchctl bootout "system/$new_label" 2>/dev/null || true
      wait_unloaded "$new_label" || true
      [[ ! -e "$new_plist" ]] || /bin/mv "$new_plist" "$backup/failed.plist"
      [[ ! -e "$new_executable" ]] || /bin/mv "$new_executable" "$backup/failed-helper"
    fi
    [[ ! -e "$backup/previous-helper" ]] || /bin/mv "$backup/previous-helper" "$new_executable"
    [[ ! -e "$backup/previous.plist" ]] || /bin/mv "$backup/previous.plist" "$new_plist"
    if [[ "$existing_stopped" == true && -f "$new_plist" ]]; then
      bootstrap "$new_label" "$new_plist" || true
    fi
    [[ ! -e "$backup/$old_label" ]] || /bin/mv "$backup/$old_label" "$old_executable"
    [[ ! -e "$backup/$old_label.plist" ]] || /bin/mv "$backup/$old_label.plist" "$old_plist"
    if [[ "$old_stopped" == true && -f "$old_plist" ]]; then
      bootstrap "$old_label" "$old_plist" || true
    fi
  fi
}
trap rollback EXIT

if [[ -e "$old_plist" ]]; then
  [[ ! -L "$old_plist" && "$(/usr/libexec/PlistBuddy -c 'Print :Label' "$old_plist")" == "$old_label" ]]
  [[ "$(/usr/bin/stat -f '%u' "$old_plist")" == 0 ]]
  if /bin/launchctl print "system/$old_label" >/dev/null 2>&1; then
    /bin/launchctl bootout "system/$old_label"
    old_stopped=true
    wait_unloaded "$old_label"
  fi
  /bin/mv "$old_plist" "$backup/$old_label.plist"
fi
if [[ -e "$old_executable" ]]; then
  [[ ! -L "$old_executable" && "$(/usr/bin/stat -f '%u' "$old_executable")" == 0 ]]
  /bin/mv "$old_executable" "$backup/$old_label"
fi

if [[ -e "$new_plist" ]]; then
  /usr/bin/codesign --verify --strict -R="$requirement" "$new_executable"
  existing_stopped=true
  if /bin/launchctl print "system/$new_label" >/dev/null 2>&1; then
    /bin/launchctl bootout "system/$new_label"
    wait_unloaded "$new_label"
  fi
  /bin/mv "$new_plist" "$backup/previous.plist"
  /bin/mv "$new_executable" "$backup/previous-helper"
fi

new_staged=true
/usr/bin/install -o root -g wheel -m 755 "$backup/new-helper" "$new_executable"
/usr/bin/codesign --verify --strict -R="$requirement" "$new_executable"
/usr/bin/install -o root -g wheel -m 644 "$backup/new.plist" "$new_plist"
/bin/launchctl enable "system/$new_label"
bootstrap "$new_label" "$new_plist"
for attempt in {1..30}; do
  if [[ -S "/var/run/$new_label.sock" ]]; then
    if ! /bin/launchctl print "system/$new_label" | /usr/bin/grep -q 'pid ='; then
      /bin/sleep 0.3
      continue
    fi
    committed=true
    print "Installed $new_label. Rollback files · $backup"
    exit 0
  fi
  /bin/sleep 0.3
done
print -u2 'The signed service did not publish its socket. Restoring the previous service.'
exit 1
