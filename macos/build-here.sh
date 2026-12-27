#!/bin/bash
# Fetches this branch and builds TailRemote.app on this Mac (add "-s install" after bash to install it too):
#   curl -fsSL https://raw.githubusercontent.com/JadonWang/tailremote/macos-wan-mic/macos/build-here.sh | bash
set -u
dir="$HOME/tailremote-build"
log="$dir.log"

if ! xcode-select -p >/dev/null 2>&1; then
    echo "需要 Apple 的編譯工具，請在跳出的視窗按「安裝」，裝完再執行一次這行指令。"
    xcode-select --install
    exit 1
fi

fail() {
    echo
    echo "編譯失敗（$1），請把下面的內容貼給 Claude："
    echo "----------------------------------------"
    sw_vers -productVersion; uname -m; swiftc --version 2>&1 | head -1
    grep -E "error:|Error:|not found|No such" "$log" | sed "s#$HOME#~#g" | sort -u | head -40
    echo "--- 最後幾行"
    tail -15 "$log" | sed "s#$HOME#~#g" | cut -c1-300
    exit 1
}

echo "1/3 下載程式碼…"
if [ -d "$dir/.git" ]; then
    { git -C "$dir" fetch --depth 1 origin macos-wan-mic && git -C "$dir" reset --hard FETCH_HEAD; } > "$log" 2>&1 || fail 下載
else
    git clone --depth 1 -b macos-wan-mic https://github.com/JadonWang/tailremote "$dir" > "$log" 2>&1 || fail 下載
fi
cd "$dir" || exit 1

echo "2/3 編譯加密元件…"
if ! command -v cmake >/dev/null 2>&1; then
    # Kept beside the build instead of being installed on the system.
    tools="$HOME/tailremote-build-tools"
    [ -x "$tools/bin/cmake" ] || { python3 -m venv "$tools" && "$tools/bin/pip" install -q cmake; } >> "$log" 2>&1 </dev/null || fail cmake
    PATH="$tools/bin:$PATH"
fi
./tailrtc/scripts/build_mbedtls_min.sh >> "$log" 2>&1 </dev/null || fail 加密元件

echo "3/3 編譯 TailRemote（要幾分鐘）…"
./macos/build.sh --release >> "$log" 2>&1 </dev/null || fail TailRemote

app="$dir/macos/.build/TailRemote.app"
codesign --verify --deep --strict "$app" || fail 簽名檢查
if [ "${1:-}" != install ]; then
    echo
    echo "編譯成功：~/tailremote-build/macos/.build/TailRemote.app（還沒有安裝）"
    exit 0
fi

echo "安裝並重新打開…"
osascript -e 'tell application id "com.reddawn.tailremote" to quit' >/dev/null 2>&1
for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -x TailRemote >/dev/null || break; sleep 0.5; done
backup="$HOME/TailRemote-previous.app"
rm -rf "$backup"
[ ! -e /Applications/TailRemote.app ] || mv /Applications/TailRemote.app "$backup" || fail 備份
if ! ditto "$app" /Applications/TailRemote.app; then
    rm -rf /Applications/TailRemote.app
    [ ! -e "$backup" ] || mv "$backup" /Applications/TailRemote.app
    fail 安裝
fi
open /Applications/TailRemote.app
echo
echo "完成，新版已經打開。上一版在 ~/TailRemote-previous.app"
