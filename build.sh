#!/bin/zsh
# Build Rustlift.app (Rust core + Swift/AppKit window) into /Applications.
set -e
cd "${0:A:h}"
# One build or validator chain at a time: they share /Applications/Rustlift.app.
source scripts/lib/lock.sh && rl_lock
source "$HOME/.cargo/env" 2>/dev/null || true
# RUSTLIFT_OUT=<folder> builds the app there (scripts/package.sh) and leaves /Applications alone.
APP="${RUSTLIFT_OUT:-/Applications}/Rustlift.app"
B=build; rm -rf $B; mkdir -p $B

echo "→ ядро Rust"
cargo build --release --quiet --manifest-path core/Cargo.toml

echo "→ вікно Swift"
swiftc -O -parse-as-library -swift-version 5 \
  -import-objc-header core/include/rlcore.h \
  -o $B/Rustlift app/*.swift core/target/release/librlcore.a \
  -framework AppKit -framework Quartz -framework QuickLookThumbnailing -framework AVFoundation -framework CoreMedia -framework Carbon -framework NetFS -lsqlite3 2>&1 | grep -v -E "warning:|^\s*\||^\s*$|note:" || true
[[ -x $B/Rustlift ]]

echo "→ значок"
$B/Rustlift --icon $B/icon.png
mkdir $B/icon.iconset
for s in 16 32 128 256 512; do
  sips -z $s $s $B/icon.png --out $B/icon.iconset/icon_${s}x${s}.png >/dev/null
  sips -z $((s*2)) $((s*2)) $B/icon.png --out $B/icon.iconset/icon_${s}x${s}@2x.png >/dev/null
done
iconutil -c icns $B/icon.iconset -o $B/AppIcon.icns

echo "→ $APP"
[[ -z "$RUSTLIFT_OUT" ]] && { pkill -x Rustlift 2>/dev/null || true; }
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp $B/Rustlift "$APP/Contents/MacOS/"
# T23: read-only search tools for the Claude conversation (MCP over stdio).
cp core/target/release/rlmcp "$APP/Contents/MacOS/"
cp $B/AppIcon.icns "$APP/Contents/Resources/"
# Typefaces that ship with the app (Налаштування → Вигляд → Шрифт), each with its licence.
mkdir -p "$APP/Contents/Resources/Fonts" && cp assets/fonts/* "$APP/Contents/Resources/Fonts/"
mkdir -p "$APP/Contents/Resources/uk.lproj"
echo '"CFBundleDisplayName" = "Rustlift";' > "$APP/Contents/Resources/uk.lproj/InfoPlist.strings"
cat > "$APP/Contents/Info.plist" <<'PL'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Rustlift</string>
  <key>CFBundleDisplayName</key><string>Rustlift</string>
  <key>CFBundleIdentifier</key><string>ua.slava.rustlift</string>
  <key>CFBundleExecutable</key><string>Rustlift</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleDevelopmentRegion</key><string>uk</string>
  <key>CFBundleLocalizations</key><array><string>uk</string></array>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.1.4</string>
  <key>CFBundleVersion</key><string>1.1.4</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSLocalNetworkUsageDescription</key><string>Rustlift підключає мережеві теки й сервери (SMB, NFS, WebDAV) з вашої локальної мережі.</string>
  <key>NSAppleEventsUsageDescription</key><string>«Показати у Finder» з Rustlift просить Finder показати файл.</string>
  <key>CFBundleDocumentTypes</key><array><dict>
    <key>CFBundleTypeName</key><string>Тека</string>
    <key>CFBundleTypeRole</key><string>Viewer</string>
    <key>LSHandlerRank</key><string>Alternate</string>
    <key>LSItemContentTypes</key><array><string>public.folder</string></array>
  </dict></array>
</dict></plist>
PL
# Own self-signed identity "Rustlift Dev" (RUSTLIFT_SIGN_IDENTITY overrides), else ad-hoc.
# The same identity keeps macOS permissions (Full Disk Access etc.) across rebuilds.
SIGN_ID="${RUSTLIFT_SIGN_IDENTITY:--}"
[[ "$SIGN_ID" == "-" ]] && security find-certificate -c "Rustlift Dev" >/dev/null 2>&1 && SIGN_ID="Rustlift Dev"
codesign --force --identifier "ua.slava.rustlift" --sign "$SIGN_ID" "$APP"
touch "$APP"
echo "OK → $APP"
