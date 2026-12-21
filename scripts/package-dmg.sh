#!/bin/zsh
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
repo_dir="$(cd "$script_dir/.." && pwd)"
dist_dir="${DIST_DIR:-$repo_dir/dist}"
mkdir -p "$dist_dir"
dist_dir="$(cd "$dist_dir" && pwd -P)"
suffix=""
if (( $# == 0 )); then
    if [[ -f "$repo_dir/.local/bypass.txt" ]]; then
        suffix="-local"
    else
        set -- --public
    fi
fi
output_dmg="$dist_dir/ChatGPT-Proxy-macOS12-Universal$suffix.dmg"
lock_dir="$dist_dir/.chatgpt-proxy-package.lock"
if ! mkdir "$lock_dir" 2>/dev/null; then
    print -u2 "Another packaging process is using $dist_dir. Wait for it to finish."
    exit 1
fi

staging_dir=""
cleanup() {
    local exit_status=$?
    if [[ -n "$staging_dir" && "$staging_dir" == "$dist_dir"/.chatgpt-proxy-package.* ]]; then
        /bin/rm -rf "$staging_dir"
    fi
    rmdir "$lock_dir"
    return "$exit_status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

staging_dir="$(mktemp -d "$dist_dir/.chatgpt-proxy-package.XXXXXX")"
disk_contents="$staging_dir/contents"
pending_dmg="$staging_dir/$(basename "$output_dmg")"
mkdir -p "$disk_contents"

# Build in isolation so a concurrent standalone build cannot replace the app being packaged.
BUILD_DIR="$staging_dir/build" "$script_dir/build.sh" "$@"
ditto "$staging_dir/build/ChatGPT Proxy.app" "$disk_contents/ChatGPT Proxy.app"
cp "$repo_dir/使用说明.txt" "$disk_contents/使用说明.txt"
cp "$repo_dir/docs/功能总览与迭代历史.md" "$disk_contents/功能总览与迭代历史.md"
cp "$repo_dir/docs/首次打开-隐私与安全性.png" "$disk_contents/首次打开-隐私与安全性.png"
cp "$repo_dir/docs/Clash端口示例-7897.png" "$disk_contents/Clash端口示例-7897.png"
ln -s /Applications "$disk_contents/Applications"

hdiutil create -volname "ChatGPT Proxy" -srcfolder "$disk_contents" -fs HFS+ -format UDZO "$pending_dmg"
hdiutil verify "$pending_dmg"
mv -f "$pending_dmg" "$output_dmg"

printf 'Packaged: %s\n' "$output_dmg"
