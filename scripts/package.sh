#!/bin/zsh
# Packs Rustlift.dmg and Rustlift.zip into dist/ (the same build.sh, signed like the installed app).
# Does not touch /Applications or the running app.
set -e
cd "${0:A:h}/.."
rm -rf dist; mkdir -p dist/stage
RUSTLIFT_OUT="$PWD/dist/stage" ./build.sh
APP="dist/stage/Rustlift.app"
VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")
codesign --verify --strict "$APP"
scripts/check-release-signature.sh "$APP"
mkdir dist/dmg && cp -R "$APP" dist/dmg/ && ln -s /Applications dist/dmg/Applications
hdiutil create -quiet -volname "Rustlift $VERSION" -srcfolder dist/dmg -ov -format UDZO dist/Rustlift.dmg
ditto -c -k --keepParent "$APP" dist/Rustlift.zip
rm -rf dist/stage dist/dmg
ls -la dist
echo "OK: dist/Rustlift.dmg + dist/Rustlift.zip (version $VERSION)"
