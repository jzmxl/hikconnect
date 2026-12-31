#!/bin/sh
# Builds the library for phones (iphoneos) or for the simulator (iphonesimulator).
# Needs Go and Xcode. "test" runs the tests instead, on any computer.
set -e
cd "$(dirname "$0")"

# What a camera app has no use for, above all sending logs to Tailscale.
tags=ios
for part in ace acme advertiseexitnode appconnectors aws bird capture clientupdate cloud completion completion_scripts \
    dbus debug debugeventbus debugportmapper desktop_sessions doctor drive hujsonconf identityfederation iptables kube \
    linkspeed linuxdnsfight logtail netlog networkmanager oauthkey outboundproxy portlist posture qrcodes relayserver \
    resolved runtimemetrics sdnotify serve synology syslog systray taildrop tap tpm tundevstats usermetrics \
    wakeonlan webbrowser webclient; do
    tags=$tags,ts_omit_$part
done

if [ "$1" = test ]; then # against Tailscale's own pretend servers, which need SSH to be there
    shift
    exec go test -count=1 -tags "${tags#ios,}" "$@" .
fi
sdk=${1:-iphoneos}
case $sdk in
    iphoneos) least=-miphoneos-version-min=17.0 ;;
    iphonesimulator) least=-mios-simulator-version-min=17.0 ;;
    *) echo "iphoneos, iphonesimulator or test?"; exit 1 ;;
esac
flags="-arch arm64 -isysroot $(xcrun --sdk "$sdk" --show-sdk-path) $least"
CC=$(xcrun --sdk "$sdk" --find clang) CGO_CFLAGS="$flags" CGO_LDFLAGS="$flags" CGO_ENABLED=1 GOOS=ios GOARCH=arm64 \
    go build -trimpath -buildvcs=false -tags "$tags,ts_omit_ssh" -ldflags='-s -w' -buildmode=c-archive -o "$sdk/libtailnet.a" .
ls -l "$sdk/libtailnet.a"
