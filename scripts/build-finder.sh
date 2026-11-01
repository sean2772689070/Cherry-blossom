#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
app="$1"
extension="$app/Contents/PlugIns/CherryFinder.appex"
mkdir -p "$extension/Contents/MacOS" "$extension/Contents/Resources"
xcrun clang -O2 -fobjc-arc -fapplication-extension -mmacosx-version-min=14.0 \
    Sources/CherryFinder/FinderExtension.m -framework AppKit -framework FinderSync \
    -Wl,-e,_NSExtensionMain -o "$extension/Contents/MacOS/CherryFinder"
python3 - "$extension/Contents/Info.plist" "$app/Contents/Info.plist" <<'PY'
import plistlib,sys
info={
 'CFBundleExecutable':'CherryFinder','CFBundleIdentifier':'local.sean.MiniCare.Finder',
 'CFBundleName':'Cherry blossom Finder','CFBundleDisplayName':'Cherry blossom Finder',
 'CFBundlePackageType':'XPC!','CFBundleInfoDictionaryVersion':'6.0','CFBundleSupportedPlatforms':['MacOSX'],'CFBundleDevelopmentRegion':'en','CFBundleVersion':'37','CFBundleShortVersionString':'0.10.0',
 'LSMinimumSystemVersion':'14.0','LSUIElement':True,
 'NSExtension':{'NSExtensionPointIdentifier':'com.apple.FinderSync','NSExtensionPrincipalClass':'CherryFinderSync','NSExtensionAttributes':{}}
}
with open(sys.argv[2],'rb') as f:host=plistlib.load(f)
info['CFBundleVersion']=host['CFBundleVersion']
info['CFBundleShortVersionString']=host['CFBundleShortVersionString']
with open(sys.argv[1],'wb') as f:plistlib.dump(info,f)
PY
cat > "$extension/Contents/Resources/CherryFinder.entitlements" <<'ENTITLEMENTS'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>com.apple.security.app-sandbox</key><true/>
<key>com.apple.security.temporary-exception.files.home-relative-path.read-only</key>
<array><string>/Library/Application Support/MiniCare/Tools/</string></array>
</dict></plist>
ENTITLEMENTS
codesign --force --entitlements "$extension/Contents/Resources/CherryFinder.entitlements" --sign "${MINICARE_SIGN_IDENTITY:-Copy Local Development}" --options runtime "$extension"
