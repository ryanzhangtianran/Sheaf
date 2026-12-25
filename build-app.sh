#!/bin/zsh
# Builds PaperLite.app next to this script.
set -e
cd "${0:A:h}"
swift build -c release --product PaperLite
app=PaperLite.app
rm -rf $app && mkdir -p $app/Contents/MacOS
cp "$(swift build -c release --show-bin-path)/PaperLite" $app/Contents/MacOS/
cat > $app/Contents/Info.plist <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.paperlite</string>
<key>CFBundleName</key><string>PaperLite</string>
<key>CFBundleExecutable</key><string>PaperLite</string>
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
