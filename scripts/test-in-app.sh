#!/bin/bash
# Runs tests inside a copy of the finished app, in another language: scripts/test-in-app.sh de [name of a test]
# Only there does text come from where the real app gets it. Needs `scripts/build-app.sh` first. The launcher itself isn't started.
set -euo pipefail
cd "$(dirname "$0")/.."

copy="build/tests-$1.app"
swift build --build-tests
rm -rf "$copy"
cp -R "build/LOTRO Launcher.app" "$copy"
# Swift's own program for running tests takes the launcher's place.
tools="$(dirname "$(xcrun --find swift)")/../libexec/swift/pm"
rm "$copy/Contents/MacOS/LOTRO Launcher"
cp "$tools/swiftpm-testing-helper" "$copy/Contents/MacOS/LOTRO Launcher"
# With a name of its own, it can't get at the launcher's settings.
plutil -replace CFBundleIdentifier -string com.evilsockmonster.lotro-launcher.tests "$copy/Contents/Info.plist"
codesign --force --sign - "$copy"
# Swift 6.4 builds a bundle for each target. Before that, there was one for all of them.
name=LotroLauncherTests products="$(swift build --show-bin-path)"
[ -d "$products/$name.xctest" ] || name=LotroLauncherPackageTests
tests="$products/$name.xctest/Contents/MacOS/$name"
platform="$(xcrun --show-sdk-platform-path)/Developer"
DYLD_FRAMEWORK_PATH="$platform/Library/Frameworks" DYLD_LIBRARY_PATH="$platform/usr/lib" \
  "$copy/Contents/MacOS/LOTRO Launcher" --test-bundle-path "$tests" "$tests" --testing-library swift-testing --filter "${2:-TranslationTests}" -AppleLanguages "($1)"
