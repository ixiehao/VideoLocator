#!/bin/sh
set -eu
cd "$(dirname "$0")"
app="$PWD/dist/Video Locator.app"
test -f "$app/Contents/Resources/component-catalog.json"
test ! -e "$app/Contents/Resources/Model"
test ! -e "$app/Contents/Resources/PythonRuntime"
test ! -e "$app/Contents/Resources/Python"
python="${PACKAGING_PYTHON:-$PWD/.build/dmg-tools/bin/python3}"
if ! "$python" -c 'import dmgbuild, ds_store, mac_alias' 2>/dev/null; then
    printf '%s\n' '请按 README 安装 DMG 打包工具，或用 PACKAGING_PYTHON 指定已配置的 Python。' >&2
    exit 1
fi
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")
minimum=$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$app/Contents/Info.plist")
product=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleDisplayName' "$app/Contents/Info.plist")
arch=$(lipo -archs "$app/Contents/MacOS/VideoLibrary")
case "$arch" in
    arm64) device=AppleSilicon ;;
    x86_64) device=Intel ;;
    'arm64 x86_64'|'x86_64 arm64') device=Universal ;;
    *) printf '%s\n' "不支持的应用架构 $arch" >&2; exit 1 ;;
esac
name="VideoLocator-$version-Mac-$device.dmg"
stage=$(mktemp -d /tmp/video-search-dmg.XXXXXX)
mount="$stage/mounted"
mounted=false
cleanup() {
    if [ "$mounted" = true ] && ! hdiutil detach -quiet "$mount"; then
        printf '无法卸载校验镜像，保留暂存目录 %s\n' "$stage" >&2
        return
    fi
    rm -rf "$stage"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' HUP TERM
codesign --verify --deep --strict "$app"
CLANG_MODULE_CACHE_PATH="$PWD/.build/ModuleCache" \
    /usr/bin/swift Resources/Installer/background.swift "$stage/background.png" "$minimum" "$product"
DITTONORSRC=1 "$python" -B -m dmgbuild -s Resources/Installer/layout.py -D app="$app" \
    -D background="$stage/background.png" "$product $version" "$stage/$name"
hdiutil verify -quiet "$stage/$name"
mkdir "$mount"
hdiutil attach -quiet -readonly -nobrowse -noautoopen -mountpoint "$mount" "$stage/$name"
mounted=true
"$python" -B Resources/Installer/layout.py "$mount" "${app##*/}"
codesign --verify --deep --strict "$mount/${app##*/}"
hdiutil detach -quiet "$mount"
mounted=false
(cd "$stage" && shasum -a 256 "$name" > "$name.sha256")
mv -f "$stage/$name" "$stage/$name.sha256" dist/
printf '%s\n' "$PWD/dist/$name"
