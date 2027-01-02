#!/bin/sh
# Signs the OpenSSL.xcframework in build/openssl/OpenSSL.xcframework.zip, as
# scripts/build-openssl.sh writes it, and zips it again in its place, with the new checksum.
# Run by the openssl workflow before it publishes a build.
#
# Apple wants the SDKs it lists, which OpenSSL is one of, signed when an app uses them as binaries.
# Xcode then warns of a later build that isn't signed by the same developer.
#
# SIGN_IDENTITY picks another certificate than the first Apple Distribution one, and SIGN_KEYCHAIN
# the keychain to look for it in.
set -eu
identity=${SIGN_IDENTITY:-Apple Distribution}

cd "$(dirname "$0")/../build/openssl"
echo "$(cat OpenSSL.xcframework.zip.checksum)  OpenSSL.xcframework.zip" | shasum -a 256 -c -
rm -rf signed
mkdir signed
unzip -q OpenSSL.xcframework.zip -d signed
codesign --timestamp ${SIGN_KEYCHAIN:+--keychain "$SIGN_KEYCHAIN"} --sign "$identity" signed/OpenSSL.xcframework
codesign --verify --strict --verbose=2 signed/OpenSSL.xcframework
codesign --display --verbose=2 signed/OpenSSL.xcframework

# With -y, as the macOS framework has symbolic links.
(cd signed && zip -q -r -y -X OpenSSL.xcframework.zip OpenSSL.xcframework)
mv signed/OpenSSL.xcframework.zip OpenSSL.xcframework.zip
rm -rf signed
# What `swift package compute-checksum` gives: the zip's SHA-256.
shasum -a 256 OpenSSL.xcframework.zip | cut -d " " -f 1 > OpenSSL.xcframework.zip.checksum
echo "Signed: checksum $(cat OpenSSL.xcframework.zip.checksum)"
