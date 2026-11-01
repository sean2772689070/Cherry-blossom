#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
release_tag="${1:?Usage: zsh scripts/package-release.sh vX.Y.Z}"
if [[ ! "$release_tag" =~ '^v[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9]+([.-][A-Za-z0-9]+)*)?$' ]]; then
    print -u2 'Release tag must be vX.Y.Z or vX.Y.Z-prerelease'
    exit 1
fi
export CHERRY_VERSION="${${release_tag#v}%%-*}"
if [[ "$(uname -m)" != arm64 ]]; then
    print -u2 'Release packaging currently requires an Apple Silicon host.'
    exit 1
fi
zsh scripts/build-app.sh
app="$PWD/build/Cherry blossom.app"
codesign --verify --deep --strict "$app"
python3 - "$app" <<'PY'
import os, plistlib, subprocess, sys
from pathlib import Path
app = Path(sys.argv[1])
for relative in ['', 'Contents/Library/LoginItems/MiniCareMonitor.app', 'Contents/Library/MiniCarePanel.app', 'Contents/Library/CherryAgent.app', 'Contents/PlugIns/CherryFinder.appex']:
    bundle = app / relative
    info = plistlib.loads((bundle / 'Contents/Info.plist').read_bytes())
    assert info['CFBundleShortVersionString'] == os.environ['CHERRY_VERSION'], relative
    assert info['CFBundleVersion'] == os.environ.get('CHERRY_BUILD_NUMBER', '40'), relative
    executable = bundle / 'Contents/MacOS' / info['CFBundleExecutable']
    assert 'arm64' in subprocess.check_output(['lipo', '-archs', str(executable)], text=True), relative
assert (app / 'Contents/Resources/Licenses/7zip/License.txt').is_file()
assert (app / 'Contents/Resources/Licenses/libarchive-COPYING').is_file()
for path in app.rglob('*'):
    assert path.name not in {'.DS_Store', 'local-paths.json', 'auth-token'}, str(path)
PY
output="$PWD/build/releases"
mkdir -p "$output"
archive="$output/Cherry-blossom-${release_tag}-macOS-arm64.zip"
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$app" "$archive"
(cd "$output" && /usr/bin/shasum -a 256 "${archive:t}" > "${archive:t}.sha256")
print -r -- "$archive"
