#!/bin/zsh
# Builds PaperLite.app next to this script.
set -e
cd "${0:A:h}"
swift build -c release --product PaperLite
app=PaperLite.app
# Replacing a running app makes the keychain refuse it the saved password.
if pgrep -qf "$PWD/$app/Contents/MacOS/"; then echo "请先退出 PaperLite 再构建"; exit 1; fi
rm -rf $app && mkdir -p $app/Contents/{MacOS,Resources}
cp Resources/AppIcon.icns $app/Contents/Resources/
cp "$(swift build -c release --show-bin-path)/PaperLite" $app/Contents/MacOS/
# swift build records the oldest supported system as the SDK, and macOS then draws the window in its old style.
vtool -set-build-version macos 14.4 "$(xcrun --show-sdk-version)" -replace -output $app/Contents/MacOS/new $app/Contents/MacOS/PaperLite 2>/dev/null
mv $app/Contents/MacOS/new $app/Contents/MacOS/PaperLite
cat > $app/Contents/Info.plist <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.paperlite</string>
<key>CFBundleName</key><string>PaperLite</string>
<key>CFBundleExecutable</key><string>PaperLite</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.1</string>
<key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
<key>LSMinimumSystemVersion</key><string>14.4</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict></plist>
P
codesign --force --sign - $app
echo "Built $PWD/$app"
