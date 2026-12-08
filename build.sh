#!/usr/bin/env bash
set -e

DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" >/dev/null 2>&1 && pwd )"
cd "$DIR"

# Ensure Swift compiler is available
if ! command -v swiftc &> /dev/null; then
    echo "[!] swiftc compiler not found. Please install Xcode Command Line Tools:"
    echo "    xcode-select --install"
    exit 1
fi

echo "[*] Compiling GreytNotch native macOS app..."
mkdir -p GreytNotch.app/Contents/MacOS
mkdir -p GreytNotch.app/Contents/Resources
cp src/Info.plist GreytNotch.app/Contents/Info.plist
cp greyt_sync.py GreytNotch.app/Contents/Resources/greyt_sync.py
chmod +x GreytNotch.app/Contents/Resources/greyt_sync.py

swiftc -O -framework SwiftUI -framework AppKit -framework UserNotifications \
    src/AttendanceManager.swift \
    src/NotchViews.swift \
    src/NotchWindowController.swift \
    src/main.swift \
    -o GreytNotch.app/Contents/MacOS/GreytNotch

echo "[✓] Build complete: $DIR/GreytNotch.app"
