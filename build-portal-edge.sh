#!/bin/zsh
set -euo pipefail

cd -- "${0:A:h}"
app="$PWD/Portal Edge.app"
contents="$app/Contents"
module_cache="${TMPDIR:-/tmp}/portal-edge-module-cache"
mkdir -p "$contents/MacOS" "$contents/Resources"

icon_output="$(mktemp -d "${TMPDIR:-/tmp}/portal-edge-assets.XXXXXX")"
trap 'rm -rf -- "$icon_output"' EXIT
xcrun -sdk macosx actool --compile "$icon_output" \
    --platform macosx --target-device mac --minimum-deployment-target 13.0 \
    --app-icon AppIcon --output-partial-info-plist "$icon_output/Info.plist" "$PWD/AppIcon.icon" "$PWD/PortalAssets.xcassets"
cp "$icon_output/AppIcon.icns" "$icon_output/Assets.car" "$contents/Resources/"
cp "iOS/Portal Cube.png" "$contents/Resources/"

cat PortalRefraction.h EdgeEffect.metal DesktopRipple.metal > "$contents/Resources/EdgeEffect.metal"
MACOSX_DEPLOYMENT_TARGET=13.0 xcrun -sdk macosx swiftc -O -module-cache-path "$module_cache" \
    -framework AppKit -framework MetalKit -framework QuartzCore -framework ScreenCaptureKit \
    EdgePortal.swift PortalStatusGlyph.swift PortalLink.swift PortalFilePreview.swift PortalFilePublication.swift PendingMacTransfers.swift PortalWebPush.swift EdgeRendering.swift DesktopCapture.swift MacPortalTrial.swift PortalTrialArtwork.swift -o "$contents/MacOS/Portal Edge"

cat > "$contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>Portal Edge</string>
    <key>CFBundleName</key><string>Portal</string>
    <key>CFBundleDisplayName</key><string>Portal Edge</string>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleIconName</key><string>AppIcon</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleIdentifier</key><string>local.portal-edge.preview</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.1</string>
    <key>CFBundleVersion</key><string>134</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSBonjourServices</key><array><string>_portal-edge._tcp</string><string>_portal-cube._tcp</string></array>
    <key>NSLocalNetworkUsageDescription</key><string>Portal uses the local network to transfer files and sync portals with iPhone.</string>
    <key>NSDownloadsFolderUsageDescription</key><string>Portal saves files sent from iPhone to Downloads.</string>
    <key>NSScreenCaptureUsageDescription</key><string>Portal captures the desktop to render the ripple at the edge of the screen.</string>
</dict>
</plist>
PLIST

if [[ -n "${PORTAL_WEB_PUSH_SETUP_URL:-}" ]]; then
    /usr/libexec/PlistBuddy -c "Add :PortalWebPushSetupURL string $PORTAL_WEB_PUSH_SETUP_URL" "$contents/Info.plist"
fi

# Finder uses the filesystem-matching name above to look up the displayed name.
mkdir -p "$contents/Resources/en.lproj"
cat > "$contents/Resources/en.lproj/InfoPlist.strings" <<'STRINGS'
"CFBundleDisplayName" = "Portal";
"CFBundleName" = "Portal";
STRINGS

codesign --force --sign "${PORTAL_EDGE_SIGN_IDENTITY:--}" "$app"
printf '%s\n' "$app"
