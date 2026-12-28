#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
PARENT_DIR="$(dirname "$ROOT_DIR")"
APP_BUNDLE="$PARENT_DIR/EasyScan.app"
BUILD_DIR="$ROOT_DIR/build"

rm -rf "$BUILD_DIR" "$APP_BUNDLE"
mkdir -p "$BUILD_DIR" "$ROOT_DIR/bin"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

echo "[1/5] 编译底层 IOKit USB-SCSI 驱动 (arm64)..."
clang -O2 -Wall -Wextra -arch arm64 -mmacosx-version-min=13.0 -c \
    "$ROOT_DIR/Sources/CUSBDriver/sc6012u_usb.c" \
    -o "$BUILD_DIR/sc6012u_usb.o"
clang -O2 -Wall -Wextra -arch arm64 -mmacosx-version-min=13.0 -c \
    "$ROOT_DIR/Sources/CUSBDriver/sc6012u_image.c" \
    -o "$BUILD_DIR/sc6012u_image.o"

echo "[2/5] 编译命令行工具 sc6012u-cli..."
clang -O2 -Wall -Wextra -arch arm64 -mmacosx-version-min=13.0 \
    "$BUILD_DIR/sc6012u_usb.o" \
    "$BUILD_DIR/sc6012u_image.o" \
    "$ROOT_DIR/Sources/CLI/main.c" \
    -framework IOKit -framework CoreFoundation \
    -o "$ROOT_DIR/bin/sc6012u-cli"

cp "$ROOT_DIR/bin/sc6012u-cli" "$APP_BUNDLE/Contents/MacOS/sc6012u-cli"

echo "[3/5] 编译原生 SwiftUI 应用 EasyScan..."
swiftc -O -target arm64-apple-macos13.0 \
    -import-objc-header "$ROOT_DIR/Sources/EasyScanApp/Bridging-Header.h" \
    "$ROOT_DIR/Sources/EasyScanApp/BorderRemover.swift" \
    "$ROOT_DIR/Sources/EasyScanApp/ImageEnhancer.swift" \
    "$ROOT_DIR/Sources/EasyScanApp/ScannerManager.swift" \
    "$ROOT_DIR/Sources/EasyScanApp/ContentView.swift" \
    "$ROOT_DIR/Sources/EasyScanApp/EasyScanApp.swift" \
    "$BUILD_DIR/sc6012u_usb.o" \
    "$BUILD_DIR/sc6012u_image.o" \
    -framework SwiftUI \
    -framework AppKit \
    -framework CoreImage \
    -framework CoreText \
    -framework PDFKit \
    -framework Vision \
    -framework UniformTypeIdentifiers \
    -framework IOKit \
    -framework CoreFoundation \
    -o "$APP_BUNDLE/Contents/MacOS/EasyScan"

echo "[4/5] 生成应用图标与 Info.plist..."
cat > "$APP_BUNDLE/Contents/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>EasyScan (SC6012U)</string>
    <key>CFBundleExecutable</key>
    <string>EasyScan</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.plustek.macport.easyscan.sc6012u</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>EasyScan</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.1.0</string>
    <key>CFBundleVersion</key>
    <string>16</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
</dict>
</plist>
EOF

# Generate clean vector-rendered app icon via Swift + iconutil
ICONSET="$BUILD_DIR/AppIcon.iconset"
mkdir -p "$ICONSET"
swift - "$ICONSET" << 'SWIFT_ICON'
import AppKit
let outDir = CommandLine.arguments[1]
let sizes: [(Int, String)] = [
    (16, "icon_16x16.png"), (32, "icon_16x16@2x.png"),
    (32, "icon_32x32.png"), (64, "icon_32x32@2x.png"),
    (128, "icon_128x128.png"), (256, "icon_128x128@2x.png"),
    (256, "icon_256x256.png"), (512, "icon_256x256@2x.png"),
    (512, "icon_512x512.png"), (1024, "icon_512x512@2x.png")
]
for (px, name) in sizes {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let r = NSRect(x: 0, y: 0, width: px, height: px)
    let path = NSBezierPath(roundedRect: r.insetBy(dx: CGFloat(px)*0.06, dy: CGFloat(px)*0.06),
                            xRadius: CGFloat(px)*0.22, yRadius: CGFloat(px)*0.22)
    let grad = NSGradient(starting: NSColor(calibratedRed: 0.08, green: 0.42, blue: 0.85, alpha: 1),
                          ending: NSColor(calibratedRed: 0.03, green: 0.22, blue: 0.56, alpha: 1))!
    grad.draw(in: path, angle: -90)

    // Document silhouette
    NSColor.white.withAlphaComponent(0.95).setFill()
    let doc = NSBezierPath(roundedRect: NSRect(x: CGFloat(px)*0.26, y: CGFloat(px)*0.22,
                                               width: CGFloat(px)*0.48, height: CGFloat(px)*0.56),
                           xRadius: CGFloat(px)*0.05, yRadius: CGFloat(px)*0.05)
    doc.fill()

    // Cyan scan beam
    NSColor(calibratedRed: 0.15, green: 0.85, blue: 0.95, alpha: 0.95).setFill()
    NSRect(x: CGFloat(px)*0.16, y: CGFloat(px)*0.48, width: CGFloat(px)*0.68, height: CGFloat(px)*0.06).fill()
    NSGraphicsContext.restoreGraphicsState()

    if let png = rep.representation(using: .png, properties: [:]) {
        try! png.write(to: URL(fileURLWithPath: "\(outDir)/\(name)"))
    }
}
SWIFT_ICON
python3 - "$ICONSET" "$APP_BUNDLE/Contents/Resources/AppIcon.icns" << 'PY_ICNS'
import struct, sys, os
iconset, out_icns = sys.argv[1], sys.argv[2]
chunks = b""
for tag, fn in [(b"ic10", "icon_512x512@2x.png"), (b"ic09", "icon_256x256@2x.png"), (b"ic08", "icon_128x128@2x.png")]:
    with open(os.path.join(iconset, fn), "rb") as f:
        data = f.read()
    chunks += tag + struct.pack(">I", len(data) + 8) + data
icns = b"icns" + struct.pack(">I", len(chunks) + 8) + chunks
with open(out_icns, "wb") as f:
    f.write(icns)
PY_ICNS

echo "[5/5] 执行 Ad-Hoc 代码签名..."
codesign --force --deep --sign - "$APP_BUNDLE"

echo "构建完成: $APP_BUNDLE"
