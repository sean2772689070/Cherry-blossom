#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
swift test "$@"
python3 scripts/test-fan-helper.py
python3 scripts/test-native-sensors.py
