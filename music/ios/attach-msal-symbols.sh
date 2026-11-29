#!/bin/bash
set -euo pipefail

archive=${1:?Pass the Xcode archive path}
app_path=$(plutil -extract ApplicationProperties.ApplicationPath raw "$archive/Info.plist")
framework="$archive/Products/$app_path/Frameworks/MSAL.framework"
destination="$archive/dSYMs/MSAL.framework.dSYM"
dwarf="Contents/Resources/DWARF/MSAL"

fail() {
    echo "error: $*" >&2
    exit 1
}

# A dSYM must cover the exact UUID and architecture of every archived slice.
uuids() {
    xcrun dwarfdump --uuid "$1" | awk '{print $2, $3}' | sort
}

expected=$(uuids "$framework/MSAL")
[[ -n "$expected" ]] || fail "Could not read the archived MSAL UUID."
if [[ -e "$destination" ]]; then
    [[ "$(uuids "$destination/$dwarf")" == "$expected" ]] ||
        fail "The existing MSAL dSYM does not match the archived framework."
    exit 0
fi

# Microsoft publishes the iOS device symbols separately from the Swift package.
version=$(plutil -extract CFBundleShortVersionString raw "$framework/Info.plist")
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "Unexpected MSAL release version: $version"
mkdir -p "$archive/dSYMs"
stage=$(mktemp -d "$archive/dSYMs/.msal.XXXXXX")
trap 'rm -rf "$stage"' EXIT
url="https://github.com/AzureAD/microsoft-authentication-library-for-objc/releases/download/$version/MSAL-iOS.framework.dSYM.zip"
curl --fail --silent --show-error --location --max-time 20 "$url" -o "$stage/symbols.zip" ||
    fail "Could not download the MSAL $version iOS dSYM."
ditto -x -k "$stage/symbols.zip" "$stage/unpacked"
symbols=$(find "$stage/unpacked" -type d -name MSAL.framework.dSYM)
[[ -f "$symbols/$dwarf" && "$(uuids "$symbols/$dwarf")" == "$expected" ]] ||
    fail "Microsoft's MSAL $version dSYM does not match the archived framework."
mv "$symbols" "$destination"
echo "Attached MSAL $version dSYM ($expected)."
