#!/bin/bash
# Reaches internet mode the way a device without Tailscale does: by its public address.
ts=/Applications/Tailscale.app/Contents/MacOS/Tailscale
host=$("$ts" status --json | sed -n '/"Self"/,$p' | sed -n 's/.*"DNSName": "\(.*\)\.",*/\1/p' | head -1)
echo "host: $host"
echo "public DNS:"
ips=$(curl -s -m 8 -G https://dns.google/resolve -d type=A -d "name=$host" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' | sort -u)
for ip in $ips; do
    case "$ip" in 8.8.*|100.*) continue;; esac
    got=$(curl -s -m 15 -o /tmp/tr-pub.html -w '%{http_code} in %{time_total}s %{errormsg}' --resolve "$host:8443:$ip" "https://$host:8443/")
    grep -q '<form' /tmp/tr-pub.html 2>/dev/null && got="$got - page OK"
    echo "  $ip: $got"
    rm -f /tmp/tr-pub.html
done
"$ts" funnel status 2>&1 | head -8
"$ts" status 2>&1 | grep -i -A5 "health"
echo CHECK-DONE
