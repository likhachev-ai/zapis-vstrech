#!/bin/bash
# Кладёт в build/python свой Python со всем, что нужно для расшифровки: на чужом Mac ставить ничего не придётся.
# Берёт Python 3.13 с python.org и пакеты из него. Перед первым запуском:
#   python3.13 -m pip install mlx-whisper==0.4.3
set -euo pipefail
cd "$(dirname "$0")"

FW=/Library/Frameworks/Python.framework/Versions/3.13
LIB="$FW/lib/python3.13"
SP="$LIB/site-packages"
OUT=build/python
DST="$OUT/lib/python3.13"
[ -d "$SP/mlx_whisper" ] || { echo "Нет Python 3.13 с python.org или пакета mlx-whisper"; exit 1; }

rm -rf "$OUT"
mkdir -p "$OUT/bin" "$DST/site-packages" "$OUT/licenzii"

# Сам Python без учебных и тестовых частей. _ssl и _hashlib не нужны: в сеть отсюда никто не ходит.
rsync -a --exclude __pycache__ --exclude site-packages --exclude /test --exclude /idlelib --exclude /tkinter \
  --exclude /turtledemo --exclude /ensurepip --exclude /pydoc_data --exclude 'config-3.13-*' --exclude /venv \
  --exclude '_test*' --exclude 'xx*' --exclude '_xx*' --exclude '_tkinter*' --exclude '_ssl*' --exclude '_hashlib*' \
  --exclude '_ctypes_test*' --exclude '_curses*' --exclude '_dbm*' --exclude '_sqlite3*' --exclude 'readline*' \
  "$LIB/" "$DST/"
lipo -thin arm64 "$FW/Python" -output "$OUT/lib/libpython3.13.dylib"
lipo -thin arm64 "$FW/Resources/Python.app/Contents/MacOS/Python" -output "$OUT/bin/python3"
chmod u+w "$OUT/lib/libpython3.13.dylib" "$OUT/bin/python3"

for p in mlx mlx_whisper numpy tiktoken tiktoken_ext regex tqdm; do
  [ -d "$SP/$p" ] || { echo "Нет пакета $p"; exit 1; }
  rsync -a --exclude __pycache__ --exclude tests --exclude '*.pyi' --exclude /include --exclude /share --exclude cmake \
    --exclude /f2py --exclude /_core/include --exclude '*.a' "$SP/$p/" "$DST/site-packages/$p/"
done

# Условия чужих программ едут вместе с ними.
cp "$LIB/LICENSE.txt" "$OUT/licenzii/python.txt"
for d in "$SP"/{mlx,mlx_metal,mlx_whisper,numpy,tiktoken,regex,tqdm}-*.dist-info; do
  n=$(basename "$d" .dist-info)
  { grep -E '^(Name|Version|License|License-Expression|Home-page|Project-URL):' "$d/METADATA" || true; echo
    find "$d" -type f \( -iname 'LICEN*' -o -iname 'COPYING*' -o -iname 'NOTICE*' \) -exec cat {} +; } > "$OUT/licenzii/$n.txt"
done

# mlx-whisper раздаётся под MIT, но текста условий в его пакете нет - кладём сами.
cat >> "$OUT/licenzii/$(basename "$SP"/mlx_whisper-*.dist-info .dist-info).txt" <<'MIT'

MIT License

Copyright (c) 2023 Apple Inc.

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
MIT

# Библиотеку Python ищем рядом, а не в системной папке. Лишние архитектуры убираем.
OLD="$FW/Python"
install_name_tool -id @rpath/libpython3.13.dylib "$OUT/lib/libpython3.13.dylib" 2>/dev/null
install_name_tool -change "$OLD" @executable_path/../lib/libpython3.13.dylib "$OUT/bin/python3" 2>/dev/null
find "$OUT" -type f \( -name '*.so' -o -name '*.dylib' \) | while read -r f; do
  if lipo -info "$f" | grep -q 'x86_64'; then lipo -thin arm64 "$f" -output "$f.1" && mv "$f.1" "$f"; fi
done
find "$OUT" -type f \( -name '*.so' -o -name '*.dylib' -o -path '*/bin/python3' \) -exec codesign --force --sign - {} + 2>/dev/null
if find "$OUT" -type f \( -name '*.so' -o -name '*.dylib' -o -path '*/bin/python3' \) -exec otool -L {} + | grep -E '^\s+(/Library|/opt|/usr/local|/Users)' ; then
  echo "Что-то ещё держится за системную папку, на чужом Mac не запустится"; exit 1
fi

# Заранее собранный код: внутрь подписанной программы Python писать не сможет. Пути сборщика в него не попадают.
export PYTHONHOME="$PWD/$OUT"
"$OUT/bin/python3" -s -m compileall -q -j 0 --invalidation-mode unchecked-hash -s "$PWD/$OUT" -p / "$OUT/lib/python3.13" >/dev/null
du -sh "$OUT"
