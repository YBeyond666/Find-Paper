#!/bin/bash
set -euo pipefail

source_dir="$(cd "$(dirname "$0")" && pwd)"
build="${FIND_PAPER_BUILD_DIR:-$source_dir/build}"
app="$build/Find Paper.app"
assets="$app/Contents/Resources"
bin="$app/Contents/MacOS"
output="${1:-}"
mkdir -p "$assets" "$bin" "$build/cache-arm"
/bin/bash "$source_dir/Scripts/embed_python.sh" "$source_dir/build/.python-inputs" "$assets"
sources=()
while IFS= read -r -d '' file; do
    sources+=("$file")
done < <(/usr/bin/find "$source_dir/Sources/FindPaper" -type f -name '*.swift' -print0)

/usr/bin/swiftc -parse-as-library -O -target arm64-apple-macosx13.0 \
    -module-cache-path "$build/cache-arm" "${sources[@]}" -o "$bin/PaperInbox"
/bin/cp "$source_dir/Resources/Info.plist" "$app/Contents/Info.plist"
/usr/bin/swift -module-cache-path "$build/cache-arm" "$source_dir/Scripts/make_icon.swift" "$assets/PaperInbox.icns" "$assets/AppMark.png"
# Package only Python source. Preserve package paths and never include caches or local settings.
while IFS= read -r -d '' file; do
    relative="${file#"$source_dir/Worker/"}"
    mkdir -p "$assets/$(dirname "$relative")"
    /bin/cp "$file" "$assets/$relative"
done < <(/usr/bin/find "$source_dir/Worker" -type f -name '*.py' -print0)
/usr/bin/plutil -lint "$app/Contents/Info.plist"
/usr/bin/codesign --force --sign - "$app"
/usr/bin/codesign --verify --strict "$app"
/usr/bin/file "$bin/PaperInbox"
if [[ -n "$output" ]]; then
    /usr/bin/ditto -c -k --keepParent "$app" "$output"
    /usr/bin/du -h "$output"
fi
