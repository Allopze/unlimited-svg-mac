#!/bin/bash
set -euo pipefail

xcodebuild -version
xcrun swift --version
if ! xcrun metal --version 2>/dev/null && ! metal --version 2>/dev/null; then
    echo "Install Metal Toolchain for the selected Xcode with: xcodebuild -downloadComponent MetalToolchain" >&2
    exit 1
fi
