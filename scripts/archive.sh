#!/usr/bin/env bash
# Builds the app for App Store Connect: an archive, exported as an .ipa signed for distribution.
# Run by .github/workflows/testflight.yml and release.yml:
#
#   scripts/archive.sh <version> <build number> <output dir>
#
# It writes <output dir>/ClementineRemote.ipa, and the archive beside it.
#
# There's no certificate on the runner. The archive is built unsigned, and signed as it's
# exported by Xcode's cloud signing (-allowProvisioningUpdates), with a distribution certificate
# Apple keeps. Signing the archive itself would need a development certificate: a new one on
# every run. Exporting keeps the entitlements the bundles were signed with, though, and unsigned
# they have none, so first the app and the widget are signed ad hoc with their own (the app
# group they share, and for the app, pushes), and the Apple Watch app, which has none, ad hoc too.
#
# With TESTING_FEATURES=YES (as for TestFlight), the build has the features still being built
# (see TestingFeatures in ClementineKit). App Store releases are built without.
#
# With SENTRY_DSN (as on CI, from the repository variable), the app asks to send crash reports
# there after it crashes (App/Support/CrashReporting.swift). Without, it never sends any.
#
# With ASC_KEY_ID, ASC_ISSUER_ID and ASC_KEY_PATH (an App Store Connect API key, as on CI),
# Xcode signs in with that key; without them, with the Apple account signed in to Xcode.
set -euo pipefail

cd "$(dirname "$0")/.."
version=$1
build=$2
out=$3
archive="$out/ClementineRemote.xcarchive"

auth=(-allowProvisioningUpdates)
if [ -n "${ASC_KEY_ID:-}" ]; then
  auth+=(-authenticationKeyPath "$ASC_KEY_PATH" -authenticationKeyID "$ASC_KEY_ID"
    -authenticationKeyIssuerID "$ASC_ISSUER_ID")
fi

build_settings=()
if [ "${TESTING_FEATURES:-NO}" = YES ]; then
  build_settings=('SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) TESTING_FEATURES')
fi
if [ -n "${SENTRY_DSN:-}" ]; then
  build_settings+=("SENTRY_DSN=$SENTRY_DSN")
fi

scripts/xcodegen.sh generate --quiet
rm -rf "$archive"
mkdir -p "$out"
xcodebuild archive -project ClementineRemote.xcodeproj -scheme ClementineRemote \
  -destination generic/platform=iOS -archivePath "$archive" \
  -derivedDataPath build/DerivedData-archive \
  MARKETING_VERSION="$version" CURRENT_PROJECT_VERSION="$build" CODE_SIGNING_ALLOWED=NO \
  ${build_settings[@]+"${build_settings[@]}"}

# Each bundle's entitlements, with the build settings they use filled in: the extension first,
# as signing the app seals what's inside it.
settings=$(xcodebuild -project ClementineRemote.xcodeproj -scheme ClementineRemote \
  -configuration Release -showBuildSettings 2> /dev/null)
app_group=$(sed -n 's/^ *APP_GROUP = //p' <<< "$settings" | head -n 1)
[ -n "$app_group" ] || { echo "Couldn't read APP_GROUP from the build settings" >&2; exit 1; }
app="$archive/Products/Applications/Clementine Remote.app"
sign() {
  local bundle=$1 entitlements=$2
  sed "s/\$(APP_GROUP)/$app_group/g" "$entitlements" > "$out/entitlements.plist"
  if grep -q aps-environment "$out/entitlements.plist"; then
    # Pushes from Clementine come with testing features, over Apple's production service, as for
    # every build that isn't run from Xcode.
    if [ "${TESTING_FEATURES:-NO}" = YES ]; then
      /usr/libexec/PlistBuddy -c 'Set :aps-environment production' "$out/entitlements.plist"
    else
      /usr/libexec/PlistBuddy -c 'Delete :aps-environment' "$out/entitlements.plist"
    fi
  fi
  codesign --force --sign - --entitlements "$out/entitlements.plist" "$bundle"
}
# Xcode puts a stub in place of a static framework's binary, such as OpenSSL's, which the linker
# signs with the binary's name as its identifier. The export would require that identifier of the
# framework, while signing it with its bundle ID, and App Store Connect refuse it. Signed again,
# it has its bundle ID from the start.
for framework in "$app/Frameworks/"*.framework; do
  [ -e "$framework" ] || continue
  codesign --force --sign - "$framework"
done
sign "$app/PlugIns/ClementineWidget.appex" Widget/ClementineWidget.entitlements
# The Apple Watch app has no entitlements, but has to be signed for the app's signature to seal it.
codesign --force --sign - "$app/Watch/ClementineRemoteWatch.app"
if [ "${TESTING_FEATURES:-NO}" != YES ]; then
  # BackgroundSync is disabled unless TESTING_FEATURES=YES, so App Store builds must not declare
  # the background modes only it uses.
  /usr/libexec/PlistBuddy -c 'Delete :BGTaskSchedulerPermittedIdentifiers' "$app/Info.plist" 2>/dev/null || true
  if /usr/libexec/PlistBuddy -c 'Print :UIBackgroundModes' "$app/Info.plist" >/dev/null 2>&1; then
    idx=0
    while mode=$(/usr/libexec/PlistBuddy -c "Print :UIBackgroundModes:$idx" "$app/Info.plist" 2>/dev/null); do
      if [ "$mode" = "processing" ] || [ "$mode" = "remote-notification" ]; then
        /usr/libexec/PlistBuddy -c "Delete :UIBackgroundModes:$idx" "$app/Info.plist"
      else
        idx=$((idx + 1))
      fi
    done
  fi
fi
sign "$app" App/ClementineRemote.entitlements
rm "$out/entitlements.plist"

cat > "$out/ExportOptions.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key>
  <string>app-store-connect</string>
  <key>destination</key>
  <string>export</string>
  <key>signingStyle</key>
  <string>automatic</string>
  <key>teamID</key>
  <string>$(sed -n 's/^ *DEVELOPMENT_TEAM = //p' <<< "$settings" | head -n 1)</string>
  <!-- The version and build number are this script's. -->
  <key>manageAppVersionAndBuildNumber</key>
  <false/>
</dict>
</plist>
EOF
rm -rf "$out/export"
xcodebuild -exportArchive -archivePath "$archive" -exportOptionsPlist "$out/ExportOptions.plist" \
  -exportPath "$out/export" "${auth[@]}"
mv "$out/export/"*.ipa "$out/ClementineRemote.ipa"
rm -rf "$out/export"

# What App Store Connect checks on upload, so that a bundle it would refuse fails here: every
# framework is a dynamic library with a valid signature, the bundles inside the app have its
# version and build number, and everything in the .ipa is signed.
check="$out/ipa-check"
rm -rf "$check"
unzip -q "$out/ClementineRemote.ipa" -d "$check"
for framework in "$check/Payload/"*.app/Frameworks/*.framework; do
  [ -e "$framework" ] || continue
  binary="$framework/$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$framework/Info.plist")"
  if ! file -b "$binary" | grep -q 'dynamically linked shared library'; then
    echo "$(basename "$framework") isn't a dynamic library: $(file -b "$binary")" >&2
    exit 1
  fi
  # The app's own check, below, doesn't check what each framework's signature requires of it.
  codesign --verify --strict --verbose=2 "$framework"
done
for bundle in "$check/Payload/"*.app/PlugIns/*.appex "$check/Payload/"*.app/Watch/*.app; do
  [ -e "$bundle" ] || continue
  for key in CFBundleShortVersionString CFBundleVersion; do
    value=$(/usr/libexec/PlistBuddy -c "Print :$key" "$bundle/Info.plist")
    expected=$([ "$key" = CFBundleVersion ] && echo "$build" || echo "$version")
    if [ "$value" != "$expected" ]; then
      echo "$(basename "$bundle")'s $key is $value, not the app's $expected" >&2
      exit 1
    fi
  done
done
if [ "${TESTING_FEATURES:-NO}" = YES ] &&
    ! codesign -d --entitlements - --xml "$check/Payload/"*.app 2> /dev/null | grep -q '<key>aps-environment</key><string>production</string>'; then
  echo "The app isn't signed for pushes: turn on Push Notifications for its App ID" >&2
  exit 1
fi
codesign --verify --deep --strict --verbose=2 "$check/Payload/"*.app
rm -rf "$check"
echo "Built $out/ClementineRemote.ipa: $version ($build)"
