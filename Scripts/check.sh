#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
python="${FIND_PAPER_PYTHON:-$HOME/zotero-pdf2zh/server/.venv/bin/python}"
if [[ ! -x "$python" ]]; then
    echo "找不到 Python。请用 FIND_PAPER_PYTHON 指定 Python 3.11 或以上的可执行文件。" >&2
    exit 1
fi
python="$(cd "$(dirname "$python")" && pwd)/$(basename "$python")"

PYTHONPATH="$root/Worker" "$python" -B "$root/Tests/smoke.py"

scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
native="$root/Sources/FindPaper"
sources=()
while IFS= read -r -d '' file; do
    sources+=("$file")
done < <(/usr/bin/find "$native/Domain" "$native/Application" "$native/Infrastructure" \
    -name '*.swift' ! -name 'FindPaperApp.swift' -print0)
/usr/bin/swiftc -parse-as-library -module-cache-path "$scratch/cache" \
    "${sources[@]}" "$root/Tests/NativeSmoke.swift" "$root/Tests/Release125.swift" -o "$scratch/native-smoke"
"$scratch/native-smoke" "$python" "$scratch"
