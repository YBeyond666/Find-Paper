#!/bin/bash
set -euo pipefail

cache="$1"
resources="$2"
release=20261211
version=3.12.16
astral="https://github.com/astral-sh/python-build-standalone/releases/download/$release"
wheel=pypdf-6.19.0-py3-none-any.whl
wheel_url="https://files.pythonhosted.org/packages/3c/2c/c43c03eaf630435f023f1dc61ec4a4a78951ad5530a62c71cc89bde307b7/$wheel"
mkdir -p "$cache" "$resources/Python"

verified() {
    [[ -f "$1" && "$(/usr/bin/shasum -a 256 < "$1" | /usr/bin/cut -d ' ' -f 1)" == "$2" ]]
}

fetch() {
    local name="$1" url="$2" checksum="$3"
    local file="$cache/$name"
    if verified "$file" "$checksum"; then return; fi
    local temporary
    temporary="$(mktemp "$cache/.download.XXXXXX")"
    if ! /usr/bin/curl --fail --location --silent --show-error --retry 2 --max-time 180 "$url" -o "$temporary" ||
       ! verified "$temporary" "$checksum"; then
        rm -f "$temporary"
        echo "无法下载或校验 $name" >&2
        return 1
    fi
    mv -f "$temporary" "$file"
}

fetch "$wheel" "$wheel_url" 7e5d6e730e7dae87d560a2cee218b852f6498c8be61966f3cd02ead971e48d14
stem="cpython-$version+$release-aarch64-apple-darwin-install_only_stripped.tar.gz"
fetch "$stem" "$astral/${stem//+/%2B}" 3bd0bed8be496ce15ab7cd4e6d0426a43d72c238c3e101a618f078b8204ce937
destination="$resources/Python/arm64"
rm -rf "$destination" "$resources/Python/x86_64"
mkdir -p "$destination"
/usr/bin/tar -xzf "$cache/$stem" --strip-components=1 -C "$destination"
/usr/bin/unzip -oq "$cache/$wheel" -d "$destination/lib/python3.12/site-packages"
[[ "$(/usr/bin/lipo -archs "$destination/bin/python3.12")" == arm64 ]]

# Preserve symlinks and seal the native modules before signing the app.
{
    /usr/bin/find "$destination/lib" -type f \( -name '*.so' -o -name '*.dylib' \) -print0
    printf '%s\0' "$destination/bin/python3.12"
} | while IFS= read -r -d '' file; do
    /usr/bin/codesign --force --sign - "$file" 2>/dev/null || {
        echo "无法签名 $file" >&2
        exit 1
    }
done
