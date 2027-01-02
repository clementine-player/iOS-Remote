#!/bin/sh
# Builds OpenSSL from its release tarball into OpenSSL.xcframework, for the TLS connection to
# Clementine (Packages/ClementineKit/Sources/CTls). Apple's own TLS can't do TLS 1.3 with an
# external pre-shared key, which pairing and paired connections use.
#
# The xcframework has static frameworks (libssl and libcrypto in one) for iOS devices, the iOS
# simulator and macOS (for `swift test`), all arm64, with OpenSSL's headers and its
# privacy manifest (scripts/openssl-PrivacyInfo.xcprivacy).
# It's written to build/openssl/, zipped, with the checksum Package.swift's binaryTarget needs.
# The openssl workflow runs this, signs what it built (scripts/sign-openssl.sh) and releases it.
#
# With --local, it also puts the xcframework in Packages/ClementineKit, which then uses it in
# place of the release's (to try a new build before releasing it).
#
# To move to another OpenSSL release, change both lines below and the release Package.swift
# points at.
set -eu
local=
if [ "${1:-}" = --local ]; then
    local=1
fi
version=4.1.1
sha256=cb6a1080edd2f71fd0cf785d57df479fe67998aa166151f407cb50e50db8fc62

# The deployment targets of Packages/ClementineKit/Package.swift.
ios_min=26.0
macos_min=26.0

cd "$(dirname "$0")/.."
top=$PWD
out=build/openssl
work="$out/work"
rm -rf "$out"
mkdir -p "$work"

tarball="$work/openssl-$version.tar.gz"
curl --fail --silent --show-error --location --retry 3 --output "$tarball" \
    "https://github.com/openssl/openssl/releases/download/openssl-$version/openssl-$version.tar.gz"
echo "$sha256  $tarball" | shasum -a 256 -c -

# Half the cores: this also runs on developers' own Macs.
jobs=$(( $(sysctl -n hw.ncpu) / 2 ))
[ "$jobs" -ge 1 ] || jobs=1

# What the remote connection doesn't need: anything but TLS 1.3 with a pre-shared key, ML-KEM and
# X25519 key exchange and ChaCha20-Poly1305. Old and national ciphers and hashes, signatures and
# certificate formats go, which leaves less code for OpenSSL's security fixes to touch.
options="no-shared no-module no-dso no-apps no-docs no-tests no-ui-console no-legacy no-comp
    no-srp no-quic no-ssl3 no-tls1 no-tls1_1 no-dtls
    no-tls1_2 no-aria no-argon2 no-bf no-blake2 no-camellia no-cast no-des no-dsa no-ec2m no-gost
    no-idea no-md4 no-mdc2 no-ocb no-rc2 no-rc4 no-rmd160 no-scrypt no-seed no-siphash no-siv no-sm2
    no-sm3 no-sm4 no-whirlpool no-ml-dsa no-slh-dsa no-cmp no-cms no-ct no-ts no-ocsp no-http no-srtp
    no-nextprotoneg no-rfc3779 no-ech no-ssl-trace"

# build <name> <Configure target> <sdk> <minimum version flag>
build() {
    name=$1 target=$2 sdk=$3 min_flag=$4
    src="$work/src-$name"
    prefix="$work/install-$name"
    mkdir -p "$src"
    tar -xzf "$tarball" -C "$src" --strip-components 1
    (
        cd "$src"
        # shellcheck disable=SC2086 # options is a list of words.
        ./Configure "$target" $options --prefix="$top/$prefix" --libdir=lib \
            CC="xcrun -sdk $sdk cc" CFLAGS="$min_flag -O2" > configure.log
        make -j "$jobs" build_libs > build.log
        make install_dev > install.log
    )
    framework "$name"
}

# framework <name>: wraps what was built in openssl.framework. A framework, as a library on its
# own can't carry the privacy manifest Apple asks of OpenSSL; static, so the code is still linked
# into the app. Its name, in lower case, is what makes <openssl/ssl.h> find its headers. There's no module
# map: only CTls's C includes them.
framework() {
    name=$1
    framework="$out/$name/openssl.framework"
    mkdir -p "$framework"
    if [ "$name" = macos ]; then
        # macOS frameworks are versioned, with links to the current version at the top.
        contents="$framework/Versions/A"
        resources="$contents/Resources"
        mkdir -p "$resources"
        ln -s A "$framework/Versions/Current"
        for item in openssl Headers Resources; do
            ln -s "Versions/Current/$item" "$framework/$item"
        done
        info="$resources/Info.plist"
    else
        contents=$framework
        resources=$framework
        info="$framework/Info.plist"
    fi
    # One library, so there's one to link.
    libtool -static -D -o "$contents/openssl" "$prefix/lib/libssl.a" "$prefix/lib/libcrypto.a"
    cp -R "$prefix/include/openssl" "$contents/Headers"
    cp scripts/openssl-PrivacyInfo.xcprivacy "$resources/PrivacyInfo.xcprivacy"
    case $name in
        ios) platform=iPhoneOS min_key=MinimumOSVersion min=$ios_min ;;
        iossimulator) platform=iPhoneSimulator min_key=MinimumOSVersion min=$ios_min ;;
        macos) platform=MacOSX min_key=LSMinimumSystemVersion min=$macos_min ;;
    esac
    cat > "$info" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>openssl</string>
    <key>CFBundleIdentifier</key>
    <string>org.clementine-player.openssl</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>openssl</string>
    <key>CFBundlePackageType</key>
    <string>FMWK</string>
    <key>CFBundleShortVersionString</key>
    <string>$version</string>
    <key>CFBundleSupportedPlatforms</key>
    <array>
        <string>$platform</string>
    </array>
    <key>CFBundleVersion</key>
    <string>$version</string>
    <key>$min_key</key>
    <string>$min</string>
</dict>
</plist>
EOF
    plutil -lint -s "$info" "$resources/PrivacyInfo.xcprivacy"
}

build ios ios64-xcrun iphoneos "-mios-version-min=$ios_min"
build iossimulator iossimulator-arm64-xcrun iphonesimulator "-mios-simulator-version-min=$ios_min"
build macos darwin64-arm64-cc macosx "-mmacosx-version-min=$macos_min"

xcodebuild -create-xcframework \
    -framework "$out/ios/openssl.framework" \
    -framework "$out/iossimulator/openssl.framework" \
    -framework "$out/macos/openssl.framework" \
    -output "$out/OpenSSL.xcframework"
cp "$work/src-macos/LICENSE.txt" "$out/OpenSSL.xcframework/LICENSE.txt"

(cd "$out" && zip -q -r -y -X OpenSSL.xcframework.zip OpenSSL.xcframework)
# What `swift package compute-checksum` gives: the zip's SHA-256.
checksum=$(shasum -a 256 "$out/OpenSSL.xcframework.zip" | cut -d " " -f 1)
echo "$checksum" > "$out/OpenSSL.xcframework.zip.checksum"
echo "OpenSSL $version: $out/OpenSSL.xcframework.zip, checksum $checksum"

if [ -n "$local" ]; then
    rm -rf Packages/ClementineKit/OpenSSL.xcframework
    cp -R "$out/OpenSSL.xcframework" Packages/ClementineKit/
    echo "Packages/ClementineKit uses this build until you delete Packages/ClementineKit/OpenSSL.xcframework."
fi
