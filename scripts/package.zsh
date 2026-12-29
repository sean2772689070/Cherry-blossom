#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"

export MACOSX_DEPLOYMENT_TARGET=14.0
version="${CHERRY_VERSION:-1.0.0}"
build_number="${CHERRY_BUILD_NUMBER:-1}"
identity="${CHERRY_SIGN_IDENTITY:--}"
team="${CHERRY_SIGN_TEAM:-}"
notary_profile="${CHERRY_NOTARY_PROFILE:-}"
local_certificate="${CHERRY_LOCAL_CERTIFICATE:-}"
signed=false
local_signed=false
extra_flags=()
signature_options=(--timestamp=none)

if [[ -n "$local_certificate" ]]; then
  [[ "$identity" == "$local_certificate" && "$local_certificate" =~ '^[A-Fa-f0-9]{40}$' && -z "$team" && -z "$notary_profile" ]] || {
    print -u2 'For local builds set CHERRY_SIGN_IDENTITY and CHERRY_LOCAL_CERTIFICATE to the same identity fingerprint'
    exit 1
  }
  export CHERRY_LOCAL_CERTIFICATE="$local_certificate"
  local_signed=true
  signed=true
  extra_flags+=(--features fan-helper)
elif [[ "$identity" != "-" ]]; then
  [[ "$team" =~ '^[A-Z0-9]{10}$' ]] || {
    print -u2 'CHERRY_SIGN_TEAM must contain the 10-character signing team ID'
    exit 1
  }
  export CHERRY_SIGN_TEAM="$team"
  signed=true
  extra_flags+=(--features fan-helper)
  signature_options=(--timestamp)
elif [[ -n "$notary_profile" || -n "$team" ]]; then
  print -u2 'Configure CHERRY_SIGN_IDENTITY for a signed or notarized build'
  exit 1
fi

[[ "$version" =~ '^[0-9]+\.[0-9]+\.[0-9]+$' && "$build_number" =~ '^[0-9]+$' ]]

[[ "$(uname -m)" == arm64 ]]
cargo +1.101.0 build --release --locked --bins "${extra_flags[@]}"

mkdir -p build
stage="$(mktemp -d "$PWD/build/.cherry-package.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
app="$stage/Cherry blossom.app"
agent="$app/Contents/Library/LoginItems/CherryMonitor.app"
panel="$app/Contents/Library/CherryPanel.app"
finder="$app/Contents/PlugIns/CherryFinder.appex"
mkdir -p "$app/Contents/"{MacOS,Resources,Library} "$agent/Contents/MacOS" "$panel/Contents/MacOS" "$finder/Contents/MacOS"
install -m 755 target/release/cherry-blossom "$app/Contents/MacOS/CherryBlossom"
install -m 755 target/release/cherry-blossom "$agent/Contents/MacOS/CherryMonitor"
install -m 755 target/release/cherry-blossom "$panel/Contents/MacOS/CherryPanel"
install -m 755 target/release/cherry-finder "$finder/Contents/MacOS/CherryFinder"
python3 scripts/package.py "$app" "$version" "$build_number" "$signed" "$local_signed"

if [[ "$signed" == true ]]; then
  install -m 755 target/release/cherry-fan "$app/Contents/Library/CherryFan"
  codesign --force --sign "$identity" --options runtime "${signature_options[@]}" --identifier local.sean.MiniCare.fan "$app/Contents/Library/CherryFan"
fi

codec_root="$PWD/vendor/7zip/CPP/7zip/Bundles/Alone2"
make -C "$codec_root" -f ../../cmpl_mac_arm64.mak -j 4 > "$stage/7zip-build.log" 2>&1 || {
  cat "$stage/7zip-build.log" >&2
  exit 1
}
install -m 755 "$codec_root/b/m_arm64/7zz" "$app/Contents/Library/7zz"
mkdir -p "$app/Contents/Resources/7zip"
cp vendor/7zip/DOC/{License.txt,copying.txt,unRarLicense.txt} "$app/Contents/Resources/7zip/"

icon="$stage/CherryBlossom.iconset"
mkdir -p "$icon"
python3 scripts/app-icon.py "$stage/full.png" 1024
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" "$stage/full.png" --out "$icon/icon_${size}x${size}.png" >/dev/null
  double=$((size * 2))
  sips -z "$double" "$double" "$stage/full.png" --out "$icon/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$icon" -o "$app/Contents/Resources/CherryBlossom.icns"
for embedded in "$agent" "$panel"; do
  mkdir -p "$embedded/Contents/Resources"
  install -m 644 "$app/Contents/Resources/CherryBlossom.icns" "$embedded/Contents/Resources/CherryBlossom.icns"
done

cat > "$stage/finder.entitlements" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>com.apple.security.app-sandbox</key><true/>
<key>com.apple.security.temporary-exception.files.home-relative-path.read-only</key>
<array><string>/Library/Application Support/Cherry blossom/finder.json</string></array>
</dict></plist>
PLIST
codesign --force --sign "$identity" --options runtime "${signature_options[@]}" "$app/Contents/Library/7zz"
codesign --force --sign "$identity" --options runtime "${signature_options[@]}" --entitlements "$stage/finder.entitlements" "$finder"
codesign --force --sign "$identity" --options runtime "${signature_options[@]}" "$agent"
codesign --force --sign "$identity" --options runtime "${signature_options[@]}" "$panel"
codesign --force --sign "$identity" --options runtime "${signature_options[@]}" "$app"
codesign --verify --deep --strict "$app"
if [[ -n "$team" ]]; then
  actual_team="$(codesign -dv "$app" 2>&1 | awk -F= '$1 == "TeamIdentifier" {print $2}')"
  [[ "$actual_team" == "$team" ]] || {
    print -u2 'Code signature team does not match CHERRY_SIGN_TEAM'
    exit 1
  }
fi
plutil -lint "$app/Contents/Info.plist" "$finder/Contents/Info.plist" "$agent/Contents/Info.plist" "$panel/Contents/Info.plist"

binaries=("$app/Contents/MacOS/CherryBlossom" "$agent/Contents/MacOS/CherryMonitor"
          "$panel/Contents/MacOS/CherryPanel" "$finder/Contents/MacOS/CherryFinder")
[[ "$signed" != true ]] || binaries+=("$app/Contents/Library/CherryFan")
for binary in "${binaries[@]}"; do
  [[ "$(lipo -archs "$binary")" == arm64 ]]
  [[ "$(xcrun vtool -show-build "$binary" | awk '$1 == "minos" {print $2}')" == 14.0 ]]
done
[[ "$(lipo -archs "$app/Contents/Library/7zz")" == arm64 ]]

archive="Cherry-blossom-$version-macos-arm64.zip"
ditto -c -k --keepParent "$app" "$stage/$archive"
if [[ -n "$notary_profile" ]]; then
  xcrun notarytool submit "$stage/$archive" --keychain-profile "$notary_profile" --wait
  xcrun stapler staple "$app"
  xcrun stapler validate "$app"
  rm "$stage/$archive"
  ditto -c -k --keepParent "$app" "$stage/$archive"
fi
(cd "$stage" && shasum -a 256 "$archive" > "$archive.sha256")
mkdir -p build/releases
mv -f "$stage/$archive" "$stage/$archive.sha256" build/releases/
target_bundle="$PWD/build/Cherry blossom.app"
if [[ -e "$target_bundle" ]]; then
  mv "$target_bundle" "$stage/previous.app"
fi
if ! mv "$app" "$target_bundle"; then
  [[ ! -e "$stage/previous.app" ]] || mv "$stage/previous.app" "$target_bundle"
  exit 1
fi
print -r -- "$target_bundle" "$PWD/build/releases/$archive"
