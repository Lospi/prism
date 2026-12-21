#!/bin/bash
# Build a separate, ad hoc signed local-file beta. No distribution or uploads.
set -euo pipefail
cd "$(dirname "$0")/.."
destination="$PWD/.build/enclave-replay"
flags="PRISM_REPLAY PRISM_LOCAL_ENCLAVE"
services=false
probe=false
for option in "$@"; do
  case "$option" in
    --services) services=true ;;
    --audit) flags+=" PRISM_REPLAY_AUDIT"; destination="$PWD/.build/audit-beta" ;;
    --player-probe) probe=true ;;
    *) echo "Usage: $0 [--audit] [--services [--player-probe]]" >&2; exit 2 ;;
  esac
done
if $services; then flags+=" PRISM_SERVICE_REPLAY"; fi
if $probe; then
  if ! $services; then echo "The desktop player probe requires --services." >&2; exit 2; fi
  destination="$PWD/.build/player-probe"
  flags+=" PRISM_PLAYER_PROBE"
fi
derived=${PRISM_DERIVED_DATA:-"$destination/DerivedData"}
packages=${PRISM_PACKAGES:-"$destination/SourcePackages"}
mkdir -p "$destination"
"${XCODEGEN:-xcodegen}" generate --spec Prism/project.yml
xcodebuild -project Prism/Prism.xcodeproj -scheme Prism -configuration Release \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath "$derived" \
  -clonedSourcePackagesDirPath "$packages" CODE_SIGNING_ALLOWED=NO \
  PRODUCT_BUNDLE_IDENTIFIER=dev.lospi.Prism "PRISM_REPLAY=$flags" build
stage=$(mktemp -d "$destination/stage.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
app="$stage/Prism.app"
ditto "$derived/Build/Products/Release/Prism.app" "$app"
codesign --force --deep --sign - "$app/Contents/Frameworks/Sparkle.framework"
codesign --force --sign - --entitlements Prism/Resources/Prism.entitlements "$app"
codesign --verify --deep --strict "$app"
if [[ -e "$destination/Prism.app" ]]; then
  mv "$destination/Prism.app" "$stage/previous.app"
fi
if ! mv "$app" "$destination/Prism.app"; then
  if [[ -d "$stage/previous.app" ]]; then
    trap - EXIT
    mv "$stage/previous.app" "$destination/Prism.app"
  fi
  exit 1
fi
printf 'Local beta at %s/Prism.app\n' "$destination"
