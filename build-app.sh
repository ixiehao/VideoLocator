#!/bin/sh
set -eu
cd "$(dirname "$0")"

build="$PWD/.build"
export CLANG_MODULE_CACHE_PATH="$build/ModuleCache"
mkdir -p "$build/cache" "$build/config" "$build/security"
swift build --configuration release --disable-sandbox -Xswiftc -DVIDEOCATOR_PACKAGED \
    --cache-path "$build/cache" \
    --config-path "$build/config" --security-path "$build/security"

destination="$PWD/dist/Video Locator.app"
mkdir -p "$PWD/dist"
stage=$(mktemp -d "$PWD/dist/.app-build.XXXXXX")
trap 'rm -rf "$stage"' EXIT HUP INT TERM
app="$stage/${destination##*/}"
minimum_os=14.0
release_repository=${VIDELOCATOR_RELEASE_REPOSITORY:-}
if [ -n "$release_repository" ] &&
    ! printf '%s\n' "$release_repository" | grep -Eq '^[A-Za-z0-9-]+/[A-Za-z0-9_.-]+$'; then
    printf '%s\n' 'VIDELOCATOR_RELEASE_REPOSITORY must be a GitHub owner/repository.' >&2
    exit 1
fi
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$build/release/VideoLibrary" "$app/Contents/MacOS/VideoLibrary"
cp "$build/release/VisualWorker" "$app/Contents/MacOS/VisualWorker"
cp Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
cp LICENSE "$app/Contents/Resources/VideoLocator-LICENSE.txt"
cp Vendor/MediaPlayback/LICENSE "$app/Contents/Resources/MediaPlayback-LICENSE.txt"
kit_source="${VIDEOLOCATOR_NEXTFRAMEPLAYER_PATH:-$build/checkouts/NextFramePlayer}"
if [ ! -d "$build/release/NextFramePlayer_NextFramePlayerKit.bundle" ] || [ ! -f "$kit_source/Vendor/MediaPlayback/LICENSE" ]; then
    printf '%s\n' 'NextFramePlayerKit resources or licenses are missing; resolve the SwiftPM dependency first.' >&2
    exit 1
fi
ditto "$build/release/NextFramePlayer_NextFramePlayerKit.bundle" "$app/Contents/Resources/NextFramePlayer_NextFramePlayerKit.bundle"
if [ -f "$kit_source/LICENSE" ]; then
    cp "$kit_source/LICENSE" "$app/Contents/Resources/NextFramePlayerKit-LICENSE.txt"
else
    # Kit-v0.2.1 predates the upstream LICENSE file (added in 839b0ff); the
    # project is MIT licensed, so ship the release license text from the host.
    cp Resources/NextFramePlayerKit-LICENSE.txt "$app/Contents/Resources/NextFramePlayerKit-LICENSE.txt"
fi
cp "$kit_source/Vendor/MediaPlayback/LICENSE" "$app/Contents/Resources/NextFramePlayer-MediaPlayback-LICENSE.txt"
cp Index/video_index.py Index/index_storage.py Index/visual_catalog.py \
    Index/embedding_search.py Index/auto_tags.py Index/auto_tag_calibration.py Index/component_manager.py \
    Index/component_download.py Index/portable_index.py Index/action_catalog.py Index/manual_marks.py Index/library_marks.py \
    Index/action_components.py Index/action-catalog.json Index/library_catalog_migration.py \
    Index/library_catalog_store.py Index/library_catalog_router.py Index/library_registry.py Index/video_moves.py Index/scan_backups.py "$app/Contents/Resources/"
cp Resources/SemanticModel/component-catalog.json "$app/Contents/Resources/"
ditto Resources/SemanticModel "$app/Contents/Resources/SemanticModel"
ditto Resources/ActionModel "$app/Contents/Resources/ActionModel"
ditto Resources/Tabler "$app/Contents/Resources/Tabler"
ditto Sources/VideoLibrary/Localization "$app/Contents/Resources/Localization"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>VideoLibrary</string>
    <key>CFBundleIdentifier</key><string>local.videolibrary.prototype</string>
    <key>CFBundleName</key><string>Video Locator</string>
    <key>CFBundleDisplayName</key><string>Video Locator</string>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleLocalizations</key><array><string>en</string><string>zh-Hans</string><string>zh-Hant</string><string>ja</string></array>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleIconFile</key><string>AppIcon.icns</string>
    <key>CFBundleShortVersionString</key><string>0.4.1</string>
    <key>CFBundleVersion</key><string>104</string>
    <key>VideoLocatorReleaseRepository</key><string>$release_repository</string>
    <key>VideoLibraryManagedComponents</key><true/>
    <key>LSMinimumSystemVersion</key><string>$minimum_os</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>UTExportedTypeDeclarations</key>
    <array><dict>
        <key>UTTypeIdentifier</key><string>local.videolibrary.indexed-video</string>
        <key>UTTypeConformsTo</key><array><string>public.data</string></array>
    </dict></array>
</dict>
</plist>
PLIST
strip -S "$app/Contents/MacOS/VideoLibrary"
strip -S "$app/Contents/MacOS/VisualWorker"
codesign --force --sign - "$app/Contents/MacOS/VisualWorker"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
if [ -e "$destination" ]; then mv "$destination" "$stage/previous.app"; fi
if ! mv "$app" "$destination"; then
    if [ -e "$stage/previous.app" ]; then mv "$stage/previous.app" "$destination"; fi
    exit 1
fi
printf '%s\n' "$destination"
