#!/usr/bin/env bash
# Lints SNS.podspec (CocoaPods) from this checkout. LINT ONLY: nothing here
# changes what apps get.
#
# Two things stop a plain `pod lib lint` on current Xcode, so this script
# hands the lint its own copies of the dependency podspecs, fetched into a
# temporary directory and never committed:
#   - Connect-Swift's last trunk release is 1.2.1; SNS needs 1.2.3, which is
#     only in its repo (apps pin it the same way: README "CocoaPods").
#   - Connect-Swift (iOS 12) and SwiftProtobuf (iOS 11) declare deployment
#     targets Xcode 27 refuses to build. Apps raise them in their Podfile's
#     post_install; the lint can't, so the copies say iOS 15.
#
# Usage: scripts/pod-lint.sh [extra pod lib lint flags]
# Needs CocoaPods and network access; builds for the iOS Simulator SDK
# without booting a simulator.
set -euo pipefail

CONNECT=1.2.3
PROTOBUF=1.31.2

root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

fetch() { # url name
  curl -fsSL "$1" -o "$tmp/$2.podspec"
  # Raise an iOS deployment target below 15 to 15.0 (lint only).
  sed -E -i.bak "s/(\.ios\.deployment_target *= *)['\"][0-9.]+['\"]/\1'15.0'/" "$tmp/$2.podspec"
  rm "$tmp/$2.podspec.bak"
  grep -q "ios.deployment_target = '15.0'" "$tmp/$2.podspec" || { echo "could not patch $2.podspec" >&2; exit 1; }
}
fetch "https://raw.githubusercontent.com/connectrpc/connect-swift/$CONNECT/Connect-Swift.podspec" Connect-Swift
fetch "https://raw.githubusercontent.com/apple/swift-protobuf/$PROTOBUF/SwiftProtobuf.podspec" SwiftProtobuf

cd "$root"
pod lib lint SNS.podspec --allow-warnings --platforms=ios --skip-tests \
  --external-podspecs="$tmp/*.podspec" "$@"
