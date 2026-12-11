#!/bin/bash
# Usage: FLUTTER_ROOT=/path/to/flutter ./ios/Tests/run.sh <simulator-udid> [xcodebuild flags]
set -euo pipefail
device=${1:?Pass a booted iOS simulator UDID}
shift
tests_dir=$(cd "$(dirname "$0")" && pwd)
flutter_bin=${FLUTTER_ROOT:+$FLUTTER_ROOT/bin/}flutter
work=$(mktemp -d "${TMPDIR:-/tmp}/pcm-ios-tests.XXXXXX")
trap 'rm -rf "$work"' EXIT

# A Flutter host supplies the engine framework, Dart kernel and VM snapshots.
"$flutter_bin" create --platforms=ios --empty --no-pub "$work/pcm_lifecycle"
cd "$work/pcm_lifecycle"
"$flutter_bin" pub get
"$flutter_bin" build ios --simulator --debug --config-only --no-pub

# Compile this checkout directly into the template's existing RunnerTests target.
cp "$tests_dir"/../Classes/FlutterPcmSoundPlugin.{h,m} "$tests_dir/FlutterPcmSoundLifecycleTests.m" ios/RunnerTests/
cat > ios/RunnerTests/RunnerTests.m <<'OBJC'
#import "FlutterPcmSoundPlugin.m"
#import "FlutterPcmSoundLifecycleTests.m"
OBJC
project=ios/Runner.xcodeproj/project.pbxproj
# Only the generated fixture is edited. Fail visibly if the template changes.
ruby -e '
  path = ARGV.fetch(0)
  source = File.read(path)
  abort "Missing RunnerTests.swift file reference" unless source.include?("path = RunnerTests.swift;")
  source.gsub!(/lastKnownFileType = sourcecode.swift; path = RunnerTests.swift;/,
               "lastKnownFileType = sourcecode.c.objc; path = RunnerTests.m;")
  File.write(path, source.gsub("RunnerTests.swift", "RunnerTests.m"))
' "$project"

xcodebuild -workspace ios/Runner.xcworkspace -scheme Runner -configuration Debug \
  -destination "id=$device" -derivedDataPath "$work/DerivedData" -parallel-testing-enabled NO \
  -only-testing:RunnerTests/FlutterPcmSoundLifecycleTests "$@" test
