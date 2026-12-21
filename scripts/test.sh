#!/bin/zsh
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
repo_dir="$(cd "$script_dir/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/chatgpt-proxy-tests.XXXXXX")"
trap '/bin/rm -rf "$test_dir"' EXIT
sources=("$repo_dir"/Tests/*.swift)
for file in "$repo_dir"/Sources/ChatGPTProxy/**/*.swift; do
    [[ "$file" == */ChatGPTProxyApp.swift ]] || sources+=("$file")
done

for architecture in arm64 x86_64; do
    xcrun swiftc -parse-as-library -target "$architecture-apple-macos12.0" -module-cache-path "$test_dir/cache" "${sources[@]}" -o "$test_dir/tests-$architecture"
done
native_arch="$(uname -m)"
"$test_dir/tests-$native_arch"
if [[ "$native_arch" == arm64 ]] && /usr/bin/arch -x86_64 /usr/bin/true 2>/dev/null; then
    print 'Running the Intel test binary under Rosetta…'
    /usr/bin/arch -x86_64 "$test_dir/tests-x86_64"
fi
