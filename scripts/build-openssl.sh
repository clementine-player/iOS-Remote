#!/bin/sh
# Builds OpenSSL from its release tarball into OpenSSL.xcframework, for the TLS connection to
# Clementine (Packages/ClementineKit/Sources/CTls). Apple's own TLS can't do TLS 1.3 with an
# external pre-shared key, which pairing and paired connections use.
#
# The xcframework has static libraries (libssl and libcrypto in one) for iOS devices, the iOS
# simulator and macOS (for `swift test`), all arm64, with OpenSSL's headers and a module map.
# It's written to build/openssl/, zipped, with the checksum Package.swift's binaryTarget needs.
# The openssl workflow runs this and attaches the zip to a GitHub release.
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
    mkdir -p "$out/$name"
    # One library, so the binary target is one library to link.
    libtool -static -D -o "$out/$name/libOpenSSL.a" "$prefix/lib/libssl.a" "$prefix/lib/libcrypto.a"
    # The headers, as <openssl/...>, with a module map for clang modules.
    mkdir -p "$out/$name/include"
    cp -R "$prefix/include/openssl" "$out/$name/include/"
    cat > "$out/$name/include/module.modulemap" <<'EOF'
module OpenSSL {
    header "openssl/ssl.h"
    header "openssl/err.h"
    header "openssl/evp.h"
    header "openssl/rand.h"
    link "OpenSSL"
    export *
}
EOF
}

build ios ios64-xcrun iphoneos "-mios-version-min=$ios_min"
build iossimulator iossimulator-arm64-xcrun iphonesimulator "-mios-simulator-version-min=$ios_min"
build macos darwin64-arm64-cc macosx "-mmacosx-version-min=$macos_min"

xcodebuild -create-xcframework \
    -library "$out/ios/libOpenSSL.a" -headers "$out/ios/include" \
    -library "$out/iossimulator/libOpenSSL.a" -headers "$out/iossimulator/include" \
    -library "$out/macos/libOpenSSL.a" -headers "$out/macos/include" \
    -output "$out/OpenSSL.xcframework"
cp "$work/src-macos/LICENSE.txt" "$out/OpenSSL.xcframework/LICENSE.txt"

(cd "$out" && zip -q -r -X OpenSSL.xcframework.zip OpenSSL.xcframework)
# What `swift package compute-checksum` gives: the zip's SHA-256.
checksum=$(shasum -a 256 "$out/OpenSSL.xcframework.zip" | cut -d " " -f 1)
echo "$checksum" > "$out/OpenSSL.xcframework.zip.checksum"
echo "OpenSSL $version: $out/OpenSSL.xcframework.zip, checksum $checksum"

if [ -n "$local" ]; then
    rm -rf Packages/ClementineKit/OpenSSL.xcframework
    cp -R "$out/OpenSSL.xcframework" Packages/ClementineKit/
    echo "Packages/ClementineKit uses this build until you delete Packages/ClementineKit/OpenSSL.xcframework."
fi
