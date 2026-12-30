#!/bin/zsh
# Builds Sheaf.app next to this script, and with "dmg" also the disk image for a release.
set -e
cd "${0:A:h}"
swift build -c release --product Sheaf
app=Sheaf.app
# Replacing a running app makes the keychain refuse it the saved password.
if pgrep -qf "$PWD/Sheaf.app/Contents/MacOS/"; then echo "请先退出 Sheaf 再构建"; exit 1; fi
rm -rf $app && mkdir -p $app/Contents/{MacOS,Resources}
cp -R Resources/{AppIcon.icns,Fonts} $app/Contents/Resources/
cp "$(swift build -c release --show-bin-path)/Sheaf" $app/Contents/MacOS/
# swift build records the oldest supported system as the SDK, and macOS then draws the window in its old style.
vtool -set-build-version macos 14.4 "$(xcrun --show-sdk-version)" -replace -output $app/Contents/MacOS/new $app/Contents/MacOS/Sheaf 2>/dev/null
mv $app/Contents/MacOS/new $app/Contents/MacOS/Sheaf
strip -S $app/Contents/MacOS/Sheaf 2>/dev/null  # the debug information names the folders on this Mac
cat > $app/Contents/Info.plist <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<!-- the first name, kept: settings and the saved password belong to it -->
<key>CFBundleIdentifier</key><string>local.paperlite</string>
<key>CFBundleName</key><string>Sheaf</string>
<key>CFBundleExecutable</key><string>Sheaf</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>ATSApplicationFontsPath</key><string>Fonts</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.3.20</string>
<key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
<key>LSMinimumSystemVersion</key><string>14.4</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict></plist>
P
codesign --force --sign - $app
echo "Built $PWD/$app"
if [[ $1 == dmg ]]; then
  dmg=Sheaf-$(plutil -extract CFBundleShortVersionString raw $app/Contents/Info.plist).dmg
  t=$(mktemp -d); trap 'rm -rf $t' EXIT
  cp -R $app $t/ && ln -s /Applications $t/Applications
  hdiutil create -quiet -ov -volname Sheaf -srcfolder $t -format UDZO $dmg
  echo "Built $PWD/$dmg"
fi
