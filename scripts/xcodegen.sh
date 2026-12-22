#!/bin/sh
# Runs the XcodeGen release the project is generated with, on your Mac and on CI alike:
#
#   scripts/xcodegen.sh generate
#
# The first run downloads it into ~/Library/Caches, which every checkout shares, and later ones
# use that copy. Pinned, because a new XcodeGen can change what it generates (2.47 changed the
# default LastUpgradeCheck and schemes' buildArchitectures), and the committed project has to match.
# To move to another release, change both lines below, run this, and commit the regenerated
# project with it.
set -eu
version=2.48.0
sha256=620c9f0dc10849f94728ab5df52d225ebab8187439dd6fee1925e59e80dff892

cache="$HOME/Library/Caches/clementine-remote-ios"
dir="$cache/xcodegen-$version"
if [ ! -x "$dir/bin/xcodegen" ]; then
    echo "Downloading XcodeGen $version" >&2
    mkdir -p "$cache"
    # Moved into place once it's complete, so that an interrupted download leaves nothing behind
    # that looks installed.
    work=$(mktemp -d "$cache/download.XXXXXX")
    trap 'rm -rf "$work"' EXIT
    trap 'exit 1' HUP INT TERM
    curl --fail --silent --show-error --location --retry 3 --output "$work/xcodegen.zip" \
        "https://github.com/yonaskolb/XcodeGen/releases/download/$version/xcodegen.zip"
    echo "$sha256  $work/xcodegen.zip" | shasum -a 256 -c - >&2
    unzip -q "$work/xcodegen.zip" -d "$work"
    # Unless another run got there first.
    [ -x "$dir/bin/xcodegen" ] || mv "$work/xcodegen" "$dir"
    rm -rf "$work"
    trap - EXIT HUP INT TERM
fi

# By its own path: XcodeGen finds its setting presets next to it, and not through a symlink.
exec "$dir/bin/xcodegen" "$@"
