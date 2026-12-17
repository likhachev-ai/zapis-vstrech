#!/bin/bash
# Собирает «Запись встреч.app» и архив для раздачи: ./build.sh
# Нужны Command Line Tools от Apple и собранный один раз Python: ./sobrat-python.sh
set -euo pipefail
cd "$(dirname "$0")"

[ -x build/python/bin/python3 ] || ./sobrat-python.sh
APP="build/Запись встреч.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/programma"

# В некоторых Command Line Tools лежит лишний дубль module.modulemap, и swiftc падает с «redefinition of module
# SwiftBridging». Прячем его только на время сборки, систему не трогаем.
CLT_MAP=/Library/Developer/CommandLineTools/usr/include/swift/module.modulemap
SWIFT_FLAGS=(-O -swift-version 5 -target arm64-apple-macos14.4)
if [ -f "$CLT_MAP" ] && [ -f "$(dirname "$CLT_MAP")/bridging.modulemap" ]; then
  : > build/empty.modulemap
  printf '{"version":0,"roots":[{"name":"%s","type":"file","external-contents":"%s"}]}' "$CLT_MAP" "$PWD/build/empty.modulemap" > build/clt-fix.yaml
  SWIFT_FLAGS+=(-vfsoverlay build/clt-fix.yaml -Xcc -ivfsoverlay -Xcc build/clt-fix.yaml)
fi

swiftc "${SWIFT_FLAGS[@]}" native/main.swift native/Model.swift -o "$APP/Contents/MacOS/ZapisVstrech"
strip -x "$APP/Contents/MacOS/ZapisVstrech"
cp native/Info.plist "$APP/Contents/Info.plist"
cp native/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp programma/*.py programma/config.json programma/zadanie.txt LICENSE "$APP/Contents/Resources/programma/"
cp -R build/python "$APP/Contents/Resources/programma/python"
xattr -cr "$APP"
codesign --force --sign - "$APP" 2>/dev/null
codesign --verify --deep --strict "$APP"

# Личного внутри быть не должно: ни путей сборщика, ни имён его папок.
if grep -rlaE "$HOME|$(id -un)" "$APP" | head -5 | grep . ; then echo "Внутри программы остались пути сборщика"; exit 1; fi

ARHIV=build/zapis-vstrech.zip
rm -f "$ARHIV"
ditto -c -k --norsrc --keepParent "$APP" "$ARHIV"
du -sh "$APP" "$ARHIV"
