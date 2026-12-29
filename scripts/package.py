from pathlib import Path
import plistlib
import sys

app = Path(sys.argv[1])
version = sys.argv[2]
build = sys.argv[3]
signed = sys.argv[4] == "true"
local_signed = len(sys.argv) > 5 and sys.argv[5] == "true"

def write(relative, values):
    path = app / relative
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("wb") as destination:
        plistlib.dump(values, destination)

def bundle(name, identifier, executable, package="APPL"):
    return {
        "CFBundleName": name,
        "CFBundleDisplayName": name,
        "CFBundleIdentifier": identifier,
        "CFBundleExecutable": executable,
        "CFBundlePackageType": package,
        "CFBundleVersion": build,
        "CFBundleShortVersionString": version,
        "CFBundleDevelopmentRegion": "zh_CN",
        "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleSupportedPlatforms": ["MacOSX"],
        "LSMinimumSystemVersion": "14.0",
    }

main = bundle("Cherry blossom", "local.sean.MiniCare", "CherryBlossom")
main.update({
    "CherryLocalBuild": local_signed,
    "CFBundleIconFile": "CherryBlossom.icns",
    "NSHighResolutionCapable": True,
    "NSPrincipalClass": "NSApplication",
    "CFBundleURLTypes": [{"CFBundleURLName": "Cherry blossom Finder Tools", "CFBundleURLSchemes": ["cherry-tools", "cherry-blossom"]}],
    "CFBundleDocumentTypes": [{
        "CFBundleTypeName": "Archive",
        "CFBundleTypeRole": "Viewer",
        "LSHandlerRank": "Alternate",
        "LSItemContentTypes": ["public.zip-archive", "com.pkware.zip-archive", "org.7-zip.7-zip-archive", "com.rarlab.rar-archive", "public.tar-archive"],
        "CFBundleTypeExtensions": ["zip", "7z", "rar", "tar", "tgz", "xz", "bz2", "gz", "zst", "cpio", "cab", "iso"],
    }],
})
write("Contents/Info.plist", main)

agent = bundle("Cherry blossom 菜单栏", "local.sean.MiniCare.monitor", "CherryMonitor")
agent.update({"LSUIElement": True, "NSPrincipalClass": "NSApplication", "CFBundleIconFile": "CherryBlossom.icns"})
write("Contents/Library/LoginItems/CherryMonitor.app/Contents/Info.plist", agent)

panel = bundle("Cherry blossom 快速面板", "local.sean.MiniCare.panel", "CherryPanel")
panel.update({"LSUIElement": True, "NSPrincipalClass": "NSApplication", "CFBundleIconFile": "CherryBlossom.icns"})
write("Contents/Library/CherryPanel.app/Contents/Info.plist", panel)

finder = bundle("Cherry blossom Finder", "local.sean.MiniCare.Finder", "CherryFinder", "XPC!")
finder["NSExtension"] = {
    "NSExtensionPointIdentifier": "com.apple.FinderSync",
    "NSExtensionPrincipalClass": "CherryFinderBridge",
    "NSExtensionAttributes": {},
}
write("Contents/PlugIns/CherryFinder.appex/Contents/Info.plist", finder)

if signed:
    write("Contents/Library/LaunchDaemons/local.sean.MiniCare.fan.plist", {
        "Label": "local.sean.MiniCare.fan",
        "BundleProgram": "Contents/Library/CherryFan",
        "RunAtLoad": True,
        "KeepAlive": True,
        "ProcessType": "Background",
    })
