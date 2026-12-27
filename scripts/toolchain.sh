# Keep a project-specific universal toolchain separate from the system selection.
if [[ -z "${DEVELOPER_DIR:-}" && -x "$HOME/Library/Developer/ChatGPTProxy/CommandLineTools/usr/bin/swiftc" ]]; then
    export DEVELOPER_DIR="$HOME/Library/Developer/ChatGPTProxy/CommandLineTools"
    export SDKROOT="$DEVELOPER_DIR/SDKs/MacOSX.sdk"
fi
