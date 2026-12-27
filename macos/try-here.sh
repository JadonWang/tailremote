#!/bin/bash
# Runs the freshly built app for a moment in place of the installed one, checks who gets in,
# and puts the installed one back. Uses its own settings. Prints no working link.
app="$HOME/tailremote-build/macos/.build/TailRemote.app"
bin="$app/Contents/MacOS/TailRemote"
work=$(mktemp -d)
export TAILREMOTE_SETTINGS_PATH="$work/settings.json" TAILREMOTE_WAN_URL="https://mac.example:8443"
back() { kill "$pid" 2>/dev/null; sleep 1; rm -rf "$work"; unset TAILREMOTE_SETTINGS_PATH TAILREMOTE_WAN_URL; open -g -a /Applications/TailRemote.app --args --headless; }
trap back EXIT
osascript -e 'tell application id "com.reddawn.tailremote" to quit' >/dev/null 2>&1 || pkill -x TailRemote
for i in 1 2 3 4 5 6 7 8 9 10; do pgrep -x TailRemote >/dev/null || break; sleep 0.5; done
"$bin" --headless > "$work/app.log" 2>&1 & pid=$!
sleep 5
"$bin" wan on > "$work/on.txt" 2>&1; echo "wan on: exit $?"
token=$(sed -n 's#.*/t/\([0-9A-Z]*\).*#\1#p' "$work/on.txt" | head -1)
sed "s#$token#TOKEN#" "$work/on.txt"
echo "token length ${#token}"
b=http://127.0.0.1:17582; h="Host: mac.example:8443"; c="Cookie: tr_wan=$token"
check() { # name, expected, curl arguments
    local name=$1 want=$2 got; shift 2
    got=$(curl -s -m 8 -o "$work/body" -w "%{http_code}" "$@")
    [ "$got" = "$want" ] && echo "ok   $name" || echo "FAIL $name: $got, expected $want: $(head -c 120 "$work/body" | sed "s#$token#TOKEN#g")"
}
check "no token"            404 -H "$h" $b/
grep -q "<form" "$work/body" && echo "ok   form shown"
check "wrong token"         404 -H "$h" $b/t/WRONG
check "api without cookie"  401 -H "$h" $b/api/status
check "file without cookie" 404 -H "$h" $b/app.js
check "wrong host name"     404 -H "Host: evil.example" $b/t/$token
check "link"                200 -H "$h" $b/t/$token
grep -q "/t/$token/viewer.webmanifest" "$work/body" && grep -q '"wan":true' "$work/body" && echo "ok   page keeps the token and knows the mode"
check "link to a display"   200 -H "$h" $b/t/$token/display/1
check "manifest"            200 -H "$h" $b/t/$token/viewer.webmanifest
check "icon"                200 -H "$h" $b/t/$token/icon-180.png
check "pasted token"        302 -H "$h" "$b/?k=$token"
check "status with cookie"  200 -H "$h" -H "$c" $b/api/status
check "translations"        200 -H "$h" -H "$c" $b/i18n/zh-Hant.json
check "ice servers"         200 -H "$h" -H "$c" $b/api/ice
head -c 100 "$work/body"; echo
check "foreign origin"      403 -H "$h" -H "$c" -H "Origin: https://evil.example" -d '{}' $b/api/offer
check "remote control of the mode" 403 -H "$h" -H "$c" -H "Origin: https://mac.example:8443" -d '{"enabled":false}' $b/api/wan
"$bin" wan reset > /dev/null 2>&1
check "old token after reset" 401 -H "$h" -H "$c" $b/api/status
"$bin" wan off | head -2
check "after off"           000 -H "$h" $b/
tail -5 "$work/app.log" | cut -c1-200
