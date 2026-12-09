#!/bin/sh
set -eu
cd "$(dirname "$0")"

if [ "$#" -eq 0 ]; then
    set -- rootless
elif [ "$#" -eq 1 ] && [ "$1" = all ]; then
    set -- rootful rootless roothide
fi

# Validate every scheme before starting a build.
for scheme in "$@"; do
    case "$scheme" in
        rootful|rootless|roothide) ;;
        *) printf 'Unknown scheme: %s\n' "$scheme" >&2; exit 2 ;;
    esac
done

: "${THEOS:?Set THEOS to a compatible Theos toolchain first}"
for scheme in "$@"; do
    package_scheme="$scheme"
    if [ "$scheme" = rootful ]; then package_scheme=""; fi
    printf '\nBuilding %s\n' "$scheme"
    make clean THEOS_PACKAGE_SCHEME="$package_scheme"
    make package THEOS_PACKAGE_SCHEME="$package_scheme"
done

# Post-process every deb:
#  1) normalize uid/gid to root:root (macOS CI fakeroot may stamp 501:20);
#  2) migrate tweak dylib + filter plist from MobileSubstrate/DynamicLibraries
#     into /var/jb/usr/lib/TweakInject (NathanLR + ElleKit only scans that dir).
if command -v python3 >/dev/null 2>&1; then
    for deb in packages/*.deb; do
        [ -e "$deb" ] || continue
        python3 scripts/fix_deb_owner.py "$deb"
    done
else
    printf 'WARNING: python3 not found; deb post-processing was NOT applied\n' >&2
fi
