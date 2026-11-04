#!/usr/bin/env python3
"""Exercise native SMC metadata caching with a mocked read-only IOKit transport."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parent.parent
with tempfile.TemporaryDirectory(prefix='cherry-native-sensors-') as folder:
    binary = str(Path(folder) / 'native-sensor-tests')
    subprocess.run(['clang', '-std=c11', '-Wall', '-Wextra', '-Werror',
                    '-I', 'Sources/CNativeSensors/include', 'Tests/NativeSensorTests/main.c',
                    '-framework', 'IOKit', '-framework', 'CoreFoundation', '-lm', '-o', binary],
                   cwd=root, check=True)
    subprocess.run([binary], check=True)
