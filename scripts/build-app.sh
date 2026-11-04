#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
export CHERRY_VERSION="${CHERRY_VERSION:-0.12.0}"
export CHERRY_BUILD_NUMBER="${CHERRY_BUILD_NUMBER:-44}"
python3 - <<'PYVERSION'
import os, re
if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", os.environ['CHERRY_VERSION']):
    raise SystemExit('CHERRY_VERSION must have the form X.Y.Z')
if not re.fullmatch(r"[0-9]+", os.environ['CHERRY_BUILD_NUMBER']):
    raise SystemExit('CHERRY_BUILD_NUMBER must be numeric')
PYVERSION
swift build -c release
codec_source="vendor/7zip/CPP/7zip/Bundles/Alone2"
make -C "$codec_source" -f ../../cmpl_mac_arm64.mak -j4
if [[ -f scripts/make-icon.swift && (! -f Assets/AppIcon.icns || scripts/make-icon.swift -nt Assets/AppIcon.icns) ]]; then
    swift scripts/make-icon.swift Assets
    iconutil -c icns Assets/AppIcon.iconset -o Assets/AppIcon.icns
fi
app="$PWD/build/Cherry blossom.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
mkdir -p "$app/Contents/Library" "$app/Contents/Resources/Licenses/7zip"
cp "$codec_source/b/m_arm64/7zz" "$app/Contents/Library/ArchiveCodec"
cp vendor/7zip/DOC/License.txt vendor/7zip/DOC/copying.txt vendor/7zip/DOC/unRarLicense.txt "$app/Contents/Resources/Licenses/7zip/"
codesign --force --sign "${MINICARE_SIGN_IDENTITY:-Copy Local Development}" --options runtime "$app/Contents/Library/ArchiveCodec"
cp .build/release/MiniCare "$app/Contents/MacOS/MiniCare"
cp .build/release/MiniCareDevelopmentCheck "$app/Contents/Library/DevelopmentUpdateCheck"
codesign --force --sign "${MINICARE_SIGN_IDENTITY:-Copy Local Development}" --options runtime "$app/Contents/Library/DevelopmentUpdateCheck"
mkdir -p "$app/Contents/Resources/Templates" "$app/Contents/Resources/Licenses"
cp vendor/tool-references/libarchive-COPYING "$app/Contents/Resources/Licenses/libarchive-COPYING"
cp Assets/Templates/* "$app/Contents/Resources/Templates/"
monitor="$app/Contents/Library/LoginItems/MiniCareMonitor.app"
mkdir -p "$monitor/Contents/MacOS"
cp .build/release/MiniCareMonitor "$monitor/Contents/MacOS/MiniCareMonitor"
cat > "$monitor/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>MiniCareMonitor</string>
<key>CFBundleDisplayName</key><string>Cherry blossom 菜单栏</string>
<key>CFBundleIdentifier</key><string>local.sean.MiniCare.monitor</string>
<key>CFBundleExecutable</key><string>MiniCareMonitor</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.12.0</string>
<key>CFBundleVersion</key><string>40</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
<key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST
helper_hash="$(/usr/bin/shasum -a 256 .build/release/MiniCareMonitor | /usr/bin/cut -c 1-12)"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier local.sean.MiniCare.monitor.b5-$helper_hash" "$monitor/Contents/Info.plist"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Cherry blossom</string>
<key>CFBundleDisplayName</key><string>Cherry blossom</string>
<key>CFBundleIdentifier</key><string>local.sean.MiniCare</string>
<key>CFBundleExecutable</key><string>MiniCare</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.12.0</string>
<key>CFBundleVersion</key><string>40</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSAppDataUsageDescription</key><string>Cherry blossom 需要读取你选择卸载的软件数据，以预览关联文件并在确认后移到废纸篓。</string>
<key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST
panel="$app/Contents/Library/MiniCarePanel.app"
mkdir -p "$panel/Contents/MacOS" "$panel/Contents/Resources"
cp .build/release/MiniCarePanel "$panel/Contents/MacOS/MiniCarePanel"
cat > "$panel/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>MiniCarePanel</string>
<key>CFBundleDisplayName</key><string>Cherry blossom 快速面板</string>
<key>CFBundleIdentifier</key><string>local.sean.MiniCare.panel</string>
<key>CFBundleExecutable</key><string>MiniCarePanel</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.12.0</string>
<key>CFBundleVersion</key><string>40</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
<key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST
# Keep version metadata consistent across the application and its components.
python3 - "$app" "$monitor" "$panel" <<'PYVERSION'
import os, plistlib, sys
from pathlib import Path
for bundle in sys.argv[1:]:
    target = Path(bundle) / 'Contents/Info.plist'
    info = plistlib.loads(target.read_bytes())
    info['CFBundleShortVersionString'] = os.environ['CHERRY_VERSION']
    info['CFBundleVersion'] = os.environ['CHERRY_BUILD_NUMBER']
    info['CherrySupportsPrivilegedHelper'] = os.environ.get('MINICARE_SIGN_IDENTITY', 'Copy Local Development') != '-'
    target.write_bytes(plistlib.dumps(info))
PYVERSION
# Every bundle owns a real icon and declares the complete filename. A new
# resource name also avoids reusing the previous icon's system cache entry.
for icon_bundle in "$app" "$panel" "$monitor"; do
    mkdir -p "$icon_bundle/Contents/Resources"
    cp Assets/AppIcon.icns "$icon_bundle/Contents/Resources/CherryBlossom.icns"
    cp Assets/AppIcon-preview.png "$icon_bundle/Contents/Resources/AppIcon-preview.png"
    /usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string CherryBlossom.icns" "$icon_bundle/Contents/Info.plist"
    rm -f "$icon_bundle/Contents/Resources/AppIcon.icns" "$icon_bundle/Contents/Resources/MiniCareMono.icns"
    touch "$icon_bundle"
done
helper="$app/Contents/Library/LaunchServices/com.sean.MiniCare.privileged"
mkdir -p "${helper:h}" "$app/Contents/Library/LaunchDaemons"
cp .build/release/MiniCarePrivilegedHelper "$helper"
python3 - "$app/Contents/Info.plist" <<'PY'
import plistlib, sys
from pathlib import Path
target = Path(sys.argv[1])
info = plistlib.loads(target.read_bytes())
# Tool URLs belong to the background agent, not the dashboard.
info['UTExportedTypeDeclarations'] = [{'UTTypeIdentifier':'local.sean.cherry.archive-volume','UTTypeDescription':'归档分卷','UTTypeConformsTo':['public.data'],'UTTypeTagSpecification':{'public.filename-extension':[f'{i:03d}' for i in range(1,100)]+[f'r{i:02d}' for i in range(100)]}}]
info['UTImportedTypeDeclarations'] = [{'UTTypeIdentifier':identifier,'UTTypeDescription':name,'UTTypeConformsTo':['public.data'],'UTTypeTagSpecification':{'public.filename-extension':extensions}} for identifier,name,extensions in [('public.lzip-archive','LZIP Archive',['lz']),('org.tukaani.lzma-archive','LZMA Archive',['lzma']),('com.facebook.zstandard-archive','Zstandard Archive',['zst']),('org.7-zip.7-zip-archive','7z Archive',['7z']),('com.rarlab.rar-archive','RAR Archive',['rar'])]]
info['CFBundleDocumentTypes'] = [{'CFBundleTypeName':'归档文件','CFBundleTypeRole':'Viewer','LSHandlerRank':'Default','LSItemContentTypes':['public.zip-archive','com.pkware.zip-archive','org.7-zip.7-zip-archive','com.rarlab.rar-archive','public.tar-archive','org.gnu.gnu-zip-archive','public.bzip2-archive','org.tukaani.xz-archive','public.lzip-archive','org.tukaani.lzma-archive','com.facebook.zstandard-archive','public.cpio-archive','com.apple.xar-archive','com.microsoft.cab','com.microsoft.cab-archive'],'CFBundleTypeExtensions':['zip','7z','tar','gz','bz2','xz','tgz','tbz','tbz2','txz','rar','cab','iso','cpio','xar','lz','lzma','zst']+[f'{i:03d}' for i in range(1,100)]+[f'r{i:02d}' for i in range(100)]}]
info['SMPrivilegedExecutables'] = {'com.sean.MiniCare.privileged': 'identifier "com.sean.MiniCare.privileged" and certificate root = H"200085BDDD2FA4AA9BA9C8E56065535DB981BC61"'}
target.write_bytes(plistlib.dumps(info))
PY
# The local unnotarized build uses Authorization Services/SMJobBless for its
# tightly scoped root helper; don't publish an ineligible SMAppService daemon.
rm -f "$app/Contents/Library/LaunchDaemons/com.sean.MiniCare.privileged.plist"
agent="$app/Contents/Library/CherryAgent.app"
mkdir -p "$agent/Contents/MacOS"
cp .build/release/CherryAgent "$agent/Contents/MacOS/CherryAgent"
python3 - "$agent/Contents/Info.plist" <<'PYAGENT'
import plistlib,sys
info={'CFBundleName':'Cherry blossom 工具','CFBundleDisplayName':'Cherry blossom 工具','CFBundleIdentifier':'local.sean.MiniCare.tools','CFBundleExecutable':'CherryAgent','CFBundlePackageType':'APPL','CFBundleShortVersionString':'0.10.0','CFBundleVersion':'37','LSUIElement':True,'LSMinimumSystemVersion':'14.0','NSPrincipalClass':'NSApplication'}
host=__import__('pathlib').Path(sys.argv[1]).parents[3]/'Info.plist'
host_info=plistlib.loads(host.read_bytes())
info['CFBundleShortVersionString']=host_info['CFBundleShortVersionString']
info['CFBundleVersion']=host_info['CFBundleVersion']
info['CFBundleURLTypes']=[{'CFBundleURLName':'Cherry background tools','CFBundleURLSchemes':['cherry-tools','cherry-blossom']}]
info['CFBundleDocumentTypes']=plistlib.loads(host.read_bytes()).get('CFBundleDocumentTypes',[])
with open(sys.argv[1],'wb') as f:plistlib.dump(info,f)
PYAGENT
mkdir -p "$agent/Contents/Resources"
cp Assets/AppIcon.icns "$agent/Contents/Resources/CherryBlossom.icns"
cp Assets/AppIcon-preview.png "$agent/Contents/Resources/AppIcon-preview.png"
/usr/libexec/PlistBuddy -c 'Add :CFBundleIconFile string CherryBlossom.icns' "$agent/Contents/Info.plist"
codesign --force --sign "${MINICARE_SIGN_IDENTITY:-Copy Local Development}" --options runtime "$agent"
zsh scripts/build-finder.sh "$app"
sign_identity="${MINICARE_SIGN_IDENTITY:-Copy Local Development}"
codesign --force --sign "$sign_identity" --options runtime --identifier com.sean.MiniCare.privileged "$helper"
codesign --force --sign "$sign_identity" --options runtime "$panel"
codesign --force --sign "$sign_identity" --options runtime "$monitor"
codesign --force --sign "$sign_identity" --options runtime "$app"
codesign --verify --deep --strict "$app"
printf '%s\n' "$app"

# Icon delivery is part of packaging validation, including the nested apps.
python3 - "$app" "$panel" "$monitor" "$agent" <<'PYICON'
import plistlib, sys
from pathlib import Path
for argument in sys.argv[1:]:
    contents = Path(argument) / 'Contents'
    info = plistlib.loads((contents / 'Info.plist').read_bytes())
    icon = contents / 'Resources' / info['CFBundleIconFile']
    assert icon.read_bytes()[:4] == b'icns', str(icon)
    assert (contents / 'Resources' / 'AppIcon-preview.png').is_file()
PYICON
