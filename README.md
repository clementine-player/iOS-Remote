# Clementine Remote for iOS

Clementine Remote controls the [Clementine](https://www.clementine-player.org/) music player on
your computer from your iPhone or iPad, over your local network. It does what the
[Android remote](https://github.com/clementine-player/Android-Remote) does: play and pause, browse
and search your library, browse Clementine's internet services (radio stations, Jamendo, Subsonic,
Plex and the rest), manage playlists, read lyrics, rate songs, download songs to your phone, and
play Clementine's music on your phone instead of your computer (remote streaming).

You need Clementine 1.3 or later, with Tools → Preferences → Network Remote turned on.

The design is in [design/DESIGN.md](design/DESIGN.md).

## Translating

The app is translated on [Transifex](https://explore.transifex.com/davidsansome/clementine-remot/),
together with the Android remote: sign in with a GitHub account, or make a Transifex one, and
join a language. Translations made there come back into the app by themselves, every night, and
go out with the next release. Please don't translate in pull requests: the next night's
translations would replace them.

## Building

Needs Xcode 27.1 or later (for the iOS 27.1 SDK).

```sh
scripts/build.sh          # regenerate the Xcode project, build for the simulator, sync the strings
scripts/build.sh test     # run the tests
```

The Xcode project is generated from `project.yml` by [XcodeGen](https://github.com/yonaskolb/XcodeGen);
after changing that file, run `scripts/xcodegen.sh generate`. The script downloads the release the
project uses the first time, so there's nothing to install: another release can generate a slightly
different project, which CI then refuses. `ClementineKit` (in `Packages/`) holds everything that doesn't need a screen,
and its tests also run with `swift test`.

To build to your own iPhone without being on the project's team, copy
`Config/Local.xcconfig.example` to `Config/Local.xcconfig` and set your team, bundle identifier
and app group there. It overrides `Config/Signing.xcconfig` and isn't committed. A free team can't
use pushes, so with one, also take `aps-environment` out of `App/ClementineRemote.entitlements`
before you build (`project.yml` puts it back). Clementine's pushes only reach builds with the
project's bundle identifier. Then:

```sh
DESTINATION="id=<your device's UDID>" scripts/build.sh -allowProvisioningUpdates build
```

## Apple Watch

The app comes with an Apple Watch app (`WatchApp/`, the `ClementineRemoteWatch` target), which
controls Clementine through the phone: see [Apple Watch](design/DESIGN.md#apple-watch). It's
embedded in the phone app, so `scripts/build.sh` builds it too, and it ships with it. To try it in
the simulator, pair a watch with a phone and install each app on its own:

```sh
phone=$(xcrun simctl create "Remote iPhone" "iPhone 17 Pro")
watch=$(xcrun simctl create "Remote Watch" "Apple Watch Ultra 2 (49mm)")
xcrun simctl pair "$watch" "$phone"
xcrun simctl boot "$phone"; xcrun simctl boot "$watch"
DESTINATION="id=$phone" scripts/build.sh
app="build/DerivedData/Build/Products/Debug-iphonesimulator/Clementine Remote.app"
xcrun simctl install "$phone" "$app"
xcrun simctl install "$watch" "$app/Watch/ClementineRemoteWatch.app"
```

Connect the phone to Clementine, then open Clementine on the watch. It's been tried with iOS 27
and watchOS 27 simulators (`xcodebuild -downloadPlatform watchOS` if you don't have one). The phone
app needs the watch app embedded for the two to talk, even in the simulator. The simulator may not
tell the phone
that the watch app is installed, so the phone can't send news on its own, but it still answers
the watch's requests, which the watch makes every 15 seconds.

## Screenshots

On pull requests that change the app, `.github/workflows/screenshots.yml` takes screenshots of
every main screen, light and dark, and posts them on the pull request next to main's, as the
Android remote does. The app runs on a simulator against a real Clementine: its latest macOS
release, playing the showcase library in `clementine-it/`. `UITests/Screenshots.swift` drives the
app; without Clementine's address it skips itself, so `scripts/build.sh test` doesn't run it. To
run it locally, with a Clementine set up by `clementine-it/start-clementine.sh`:

```sh
TEST_RUNNER_CLEMENTINE_HOST=127.0.0.1 TEST_RUNNER_SCREENSHOTS_DIR=$PWD/screenshots \
    scripts/build.sh test -only-testing:ClementineRemoteUITests/Screenshots/testTakeScreenshots
```

For the dark screenshots, run it again with the simulator dark (`xcrun simctl ui booted appearance
dark`) and `TEST_RUNNER_SCREENSHOTS_PREFIX=dark_`.

The workflow also takes the player on an iPhone Duo simulator, closed (`fold_outer_player`), with
`testTakeFoldScreenshots` and `DESTINATION=id=<the Duo's UDID>`. A test can't open or pose the Duo,
so check its other poses by hand in Device Hub.

The Apple Watch app's screenshot, for the App Store, is `WatchUITests/WatchScreenshots.swift`, run
by `.github/workflows/watch-screenshots.yml` on an Apple Watch simulator. A test can't pair the
watch with a phone, so the app (a debug build) shows the song it's given in
`SHOWCASE_NOW_PLAYING`. To run it locally:

```sh
TEST_RUNNER_SCREENSHOTS_DIR=$PWD/screenshots xcodebuild -project ClementineRemote.xcodeproj \
    -scheme ClementineRemoteWatch -destination "platform=watchOS Simulator,name=Apple Watch Ultra 2 (49mm)" test
```

The comment needs a Cloudflare R2 bucket to host the images: the workflow's header says which
secrets and variables to set. Without them, the screenshots are only the run's artifact.

## Releasing

Every change to the app on `main` goes to TestFlight, and App Store releases are made by running
the release workflow, which also takes the App Store's screenshots. See
[RELEASING.md](RELEASING.md).

## Scripts

`scripts/generate-proto.sh` regenerates the protocol code from
`Packages/ClementineKit/Proto/remotecontrolmessages.proto`, and `scripts/transifex.py` sends the
String Catalog to Transifex and merges its translations back (see
[RELEASING.md](RELEASING.md#translations)).

`scripts/build-openssl.sh` builds [OpenSSL](https://www.openssl.org) from its release tarball
into the xcframework the app's TLS connection to Clementine uses: Apple's own TLS can't do TLS
1.3 with a pre-shared key. It holds static frameworks rather than libraries, so that OpenSSL's privacy manifest (`scripts/openssl-PrivacyInfo.xcprivacy`) gets into the app.
`scripts/build-openssl.sh --local` builds one for the package to use in place of the released
one, until you delete `Packages/ClementineKit/OpenSSL.xcframework`.

The `openssl` workflow signs and releases it: see [RELEASING.md](RELEASING.md#openssl).

The Python scripts run with [uv](https://docs.astral.sh/uv/): `uv run scripts/transifex.py pull`.
CI checks them with `uv run ruff check`, `uv run ruff format --check`, `uv run ty check` and
`uv run pytest`.

## Licence

GNU GPL v3; see [LICENSE](LICENSE). The remote control protocol is under the Apache License 2.0.
