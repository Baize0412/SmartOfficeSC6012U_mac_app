#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
driver=Sources/CUSBDriver
app=Sources/EasyScanApp
clang -std=c11 -Wall -Wextra -Werror -I "$driver" -fsanitize=address,undefined \
    "$driver/sc6012u_image.c" Tests/ImageTests.c -o "$work/image_tests"
"$work/image_tests"
for module in sc6012u_image sc6012u_usb; do
    clang -O2 -Wall -Wextra -mmacosx-version-min=13.0 -c "$driver/$module.c" -o "$work/$module.o"
done
swiftc -target arm64-apple-macos13.0 -import-objc-header "$app/Bridging-Header.h" \
    "$app/ScannerManager.swift" Tests/ExportTests.swift "$work"/*.o -framework IOKit -o "$work/export_tests"
"$work/export_tests" "$work/export.pdf"
