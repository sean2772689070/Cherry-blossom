#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
swift test
fixture_binary="$(mktemp -t cherry-fan-tests)"
trap 'rm -f "$fixture_binary"' EXIT
clang -std=c11 -I Sources/CNativeSensors/include Tests/FanHelperTests/main.c -framework Security -framework CoreFoundation -lm -o "$fixture_binary"
"$fixture_binary"
