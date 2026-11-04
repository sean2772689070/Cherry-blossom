#!/usr/bin/env python3
"""Compile and run the real helper's mock-SMC tests, without hardware access."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parent.parent
with tempfile.TemporaryDirectory(prefix='cherry-helper-tests-') as folder:
    binary = str(Path(folder) / 'fan-tests')
    subprocess.run(['clang', '-std=c11', '-Wall', '-Wextra', '-I', 'Sources/CNativeSensors/include',
                    'Tests/FanHelperTests/main.c', '-framework', 'Security', '-framework', 'CoreFoundation',
                    '-lm', '-o', binary], cwd=root, check=True)
    subprocess.run([binary], check=True)
