#!/bin/zsh
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
source "$script_dir/toolchain.sh"
repo_dir="$(cd "$script_dir/.." && pwd)"
if (( $# > 1 )) || [[ $# == 1 && "$1" != --public ]]; then
    print -u2 "Usage: $0 [--public]"
    exit 2
fi
build_dir="${BUILD_DIR:-$repo_dir/build}"
mkdir -p "$build_dir"
build_dir="$(cd "$build_dir" && pwd -P)"
app_path="$build_dir/ChatGPT Proxy.app"
lock_dir="$build_dir/.chatgpt-proxy-build.lock"
source_files=("$repo_dir"/Sources/ChatGPTProxy/**/*.swift(N))

if (( ${#source_files[@]} == 0 )); then
    print -u2 "No Swift source files found under Sources/ChatGPTProxy"
    exit 1
fi

if ! mkdir "$lock_dir" 2>/dev/null; then
    print -u2 "Another build is using $build_dir. Wait for it to finish."
    exit 1
fi

staging_dir=""
previous_app=""
cleanup() {
    local exit_status=$?
    if [[ -n "$previous_app" && -d "$previous_app" && ! -e "$app_path" ]]; then
        mv "$previous_app" "$app_path"
    fi
    if [[ -n "$staging_dir" && "$staging_dir" == "$build_dir"/.chatgpt-proxy-build.* ]]; then
        /bin/rm -rf "$staging_dir"
    fi
    rmdir "$lock_dir"
    return "$exit_status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

staging_dir="$(mktemp -d "$build_dir/.chatgpt-proxy-build.XXXXXX")"
staged_app="$staging_dir/ChatGPT Proxy.app"
mkdir -p "$staged_app/Contents/MacOS" "$staged_app/Contents/Resources"

swift_flags=()
rules="$repo_dir/.local/bypass.txt"
if (( $# == 0 )) && [[ -f "$rules" ]]; then
    # Generate source only in the temporary build directory. Accept domains, not Swift syntax.
    LC_ALL=C awk '
        BEGIN { print "let localBypassEntries: [String] = [" }
        { sub(/^[[:space:]]+/, ""); sub(/[[:space:]]+$/, "") }
        /^#/ || !length { next }
        !/^([*][.])?[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?([.][a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?)*$/ {
            print "Invalid domain in .local/bypass.txt at line " NR > "/dev/stderr"
            exit 1
        }
        { printf "    \"%s\",\n", tolower($0) }
        END { print "]" }
    ' "$rules" > "$staging_dir/LocalBypass.swift"
    source_files+=("$staging_dir/LocalBypass.swift")
    swift_flags+=(-D LOCAL_BYPASS)
    print -u2 "Local build: includes .local/bypass.txt. Use --public for distribution."
fi

for architecture in arm64 x86_64; do
    xcrun swiftc -parse-as-library -O -whole-module-optimization -target "$architecture-apple-macos12.0" -module-cache-path "$staging_dir/module-cache" "${swift_flags[@]}" "${source_files[@]}" -o "$staging_dir/ChatGPTProxy-$architecture"
done
lipo -create "$staging_dir/ChatGPTProxy-arm64" "$staging_dir/ChatGPTProxy-x86_64" -output "$staged_app/Contents/MacOS/ChatGPTProxy"
lipo "$staged_app/Contents/MacOS/ChatGPTProxy" -verify_arch arm64 x86_64
for architecture in arm64 x86_64; do
    minimum_os="$(xcrun otool -arch "$architecture" -l "$staged_app/Contents/MacOS/ChatGPTProxy" | awk '$1 == "cmd" && $2 == "LC_BUILD_VERSION" { found = 1 } found && $1 == "minos" { print $2; found = 0 }')"
    if [[ "$minimum_os" != "12.0" ]]; then
        print -u2 "Unexpected deployment target for $architecture: $minimum_os (expected 12.0)."
        exit 1
    fi
done

cp "$repo_dir/Info.plist" "$staged_app/Contents/Info.plist"
cp "$repo_dir/Resources/app.icns" "$staged_app/Contents/Resources/app.icns"
plutil -lint "$staged_app/Contents/Info.plist"
if [[ "$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$staged_app/Contents/Info.plist")" != "12.0" ]]; then
    print -u2 "Info.plist minimum macOS version must match the binary deployment target (12.0)."
    exit 1
fi
codesign --force --sign - "$staged_app"
codesign --verify --deep --strict --verbose=2 "$staged_app"

# Keep the previous app until compilation and all compatibility checks succeed.
if [[ -e "$app_path" ]]; then
    previous_app="$staging_dir/previous.app"
    mv "$app_path" "$previous_app"
fi
mv "$staged_app" "$app_path"

printf 'Built: %s\n' "$app_path"
lipo -archs "$app_path/Contents/MacOS/ChatGPTProxy"
