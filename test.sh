#!/bin/zsh
# Tests brightness sliders and their messages with fake screens. Optional: a folder to draw the menu into, then --popup.
set -e; cd ${0:a:h}; mkdir -p build
xcrun --show-sdk-path >/dev/null 2>&1 && xcrun swiftc --version >/dev/null 2>&1 || export DEVELOPER_DIR=/Library/Developer/CommandLineTools
xcrun swiftc -D TESTS -swift-version 5 -parse-as-library -target arm64-apple-macosx15.0 -import-objc-header Sources/Bridge.h Sources/*.swift Tests/*.swift -o build/tests
build/tests "$@"
