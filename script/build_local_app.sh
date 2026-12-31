#!/usr/bin/env bash
# Build a self-contained WMusic.app using the pinned, stable signing identity.
set -euo pipefail

root_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
player_dir="$root_dir/player"
dist_dir="$root_dir/dist"
derived_data="${WMUSIC_DERIVED_DATA:-$player_dir/DerivedData}"
built_app="$derived_data/Build/Products/Release/WMusic.app"
final_app="$dist_dir/WMusic.app"
build_log_dir="$root_dir/.build-logs"

signing_args=(resolve)
validation_args=(validate)
if [[ "${1:-}" == --ad-hoc && $# == 1 ]]; then
  signing_args+=(--ad-hoc)
  validation_args+=(--expect-adhoc)
elif (( $# > 0 )); then
  echo "Usage: build_local_app.sh [--ad-hoc]" >&2
  exit 2
fi
# Fail before touching the candidate if the configured identity is unavailable.
signing_settings="$(python3 "$root_dir/script/signing_policy.py" "${signing_args[@]}")"
IFS='|' read -r signing_identity signing_team signing_mode <<< "$signing_settings"
signing_requirement=""
if [[ "$signing_mode" != adhoc ]]; then
  signing_requirement="$(python3 "$root_dir/script/signing_policy.py" requirement)"
fi

for command_name in xcodebuild xcodegen brew otool install_name_tool codesign; do
  command -v "$command_name" >/dev/null || {
    echo "Missing build tool: $command_name" >&2
    exit 1
  }
done

mkdir -p "$build_log_dir" "$dist_dir"
stage_dir="$(mktemp -d "$dist_dir/.wmusic-package.XXXXXX")"
previous_candidate="$stage_dir/previous-candidate.app"
candidate_ready=0
cleanup() {
  if [[ "$candidate_ready" == 0 && -d "$previous_candidate" ]]; then
    [[ ! -e "$final_app" ]] || mv "$final_app" "$stage_dir/failed-candidate.app"
    if ! mv "$previous_candidate" "$final_app"; then
      echo "Could not restore the previous candidate; preserved $stage_dir" >&2
      return
    fi
  fi
  rm -rf "$stage_dir"
}
trap cleanup EXIT
stage_app="$stage_dir/WMusic.app"

if [[ ! -f "$player_dir/Secrets.xcconfig" ]]; then
  cp "$player_dir/Secrets.xcconfig.template" "$player_dir/Secrets.xcconfig"
fi

echo "Preparing bundled audio tools..."
(cd "$player_dir" && bash Scripts/build-fpcalc.sh > "$build_log_dir/wmusic-fpcalc.log" 2>&1)
(cd "$player_dir" && bash Scripts/gen-notices.sh > "$build_log_dir/wmusic-notices.log" 2>&1)
(cd "$player_dir" && xcodegen generate > "$build_log_dir/wmusic-xcodegen.log" 2>&1)

echo "Building Release WMusic.app; final signing mode: $signing_mode"
# Xcode's intermediate product stays local. The final embedded package below
# is signed inside-out with the pinned identity and then verified.
if ! (cd "$player_dir" && xcodebuild \
  -project Bocan.xcodeproj \
  -scheme Bocan \
  -configuration Release \
  -destination 'platform=macOS' \
  -derivedDataPath "$derived_data" \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY=- \
  DEVELOPMENT_TEAM= \
  ENABLE_HARDENED_RUNTIME=NO \
  build > "$build_log_dir/wmusic-release-xcodebuild.log" 2>&1); then
  grep -nE 'error:|BUILD FAILED|CodeSign' "$build_log_dir/wmusic-release-xcodebuild.log" | tail -30 >&2 || true
  echo "Full build log: $build_log_dir/wmusic-release-xcodebuild.log" >&2
  exit 1
fi

[[ -x "$built_app/Contents/MacOS/WMusic" ]] || {
  echo "Release build did not produce $built_app" >&2
  exit 1
}
linked_libraries="$(otool -L "$built_app/Contents/MacOS/WMusic")"
if grep -q 'WMusic\.debug\.dylib' <<< "$linked_libraries"; then
  echo "Release app unexpectedly links the Debug dylib" >&2
  exit 1
fi

ditto "$built_app" "$stage_app"
cp "$player_dir/LICENSE" "$stage_app/Contents/Resources/LICENSE"

# Preserve the licence files from the precise Homebrew installations whose
# dylibs this build embeds. These files travel inside the app, so a Mac running
# WMusic does not need Homebrew to read them.
native_licence_dir="$stage_app/Contents/Resources/ThirdPartyLicenses"
mkdir -p "$native_licence_dir"
native_licence_specs=(
  'ffmpeg:LICENSE.md'
  'ffmpeg:COPYING.LGPLv2.1'
  'ffmpeg:COPYING.LGPLv3'
  'ffmpeg:COPYING.GPLv2'
  'ffmpeg:COPYING.GPLv3'
  'taglib:COPYING.LGPL'
  'taglib:COPYING.MPL'
  'chromaprint:LICENSE.md'
  'svt-av1:LICENSE.md'
  'svt-av1:LICENSE-BSD2.md'
  'dav1d:COPYING'
  'xz:COPYING'
  'xz:COPYING.0BSD'
  'lame:LICENSE'
  'lame:COPYING'
  'mpg123:COPYING'
  'opus:COPYING'
  'libvpx:LICENSE'
  'x264:COPYING'
  'x265:COPYING'
  'openssl@3:LICENSE.txt'
)
for licence_spec in "${native_licence_specs[@]}"; do
  formula_name="${licence_spec%%:*}"
  licence_name="${licence_spec#*:}"
  source_licence="$(brew --prefix "$formula_name")/$licence_name"
  [[ -f "$source_licence" ]] || {
    echo "Missing bundled library licence: $source_licence" >&2
    exit 1
  }
  cp "$source_licence" "$native_licence_dir/$formula_name-$licence_name"
done

cp "$derived_data/SourcePackages/artifacts/sparkle/Sparkle/LICENSE" "$native_licence_dir/sparkle-LICENSE"

echo "Embedding audio libraries and signing the independent app..."
SIGNING_ENTITLEMENTS="$player_dir/Resources/Bocan.entitlements" \
SIGNING_IDENTITY="$signing_identity" \
SIGNING_REQUIREMENT="$signing_requirement" \
  bash "$player_dir/Scripts/embed-deps.sh" "$stage_app" "$signing_identity" > "$build_log_dir/wmusic-embed-deps.log" 2>&1 || {
  tail -50 "$build_log_dir/wmusic-embed-deps.log" >&2
  exit 1
}

echo "Checking every bundled Mach-O dependency and signature..."
codesign --verify --deep --strict --verbose=2 "$stage_app"
python3 "$root_dir/script/signing_policy.py" "${validation_args[@]}" "$stage_app"
entitlements_file="$stage_dir/entitlements.plist"
codesign -d --entitlements :- "$stage_app" > "$entitlements_file" 2>/dev/null
[[ "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.app-sandbox' "$entitlements_file")" == true ]] || {
  echo "The signed app lost its sandbox entitlement" >&2
  exit 1
}

# In-app updates need all of this in place; a release without it could never
# replace itself, and the only cure would be another manual install.
bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$stage_app/Contents/Info.plist")"
installer_services="$(/usr/libexec/PlistBuddy \
  -c 'Print :com.apple.security.temporary-exception.mach-lookup.global-name' "$entitlements_file")"
for service in spks spki; do
  grep -q "^ *$bundle_id-$service\$" <<< "$installer_services" || {
    echo "The signed app cannot reach Sparkle's installer: missing $bundle_id-$service" >&2
    exit 1
  }
done
for sparkle_part in XPCServices/Installer.xpc Autoupdate Updater.app; do
  [[ -e "$stage_app/Contents/Frameworks/Sparkle.framework/Versions/B/$sparkle_part" ]] || {
    echo "Sparkle is incomplete in the app: missing $sparkle_part" >&2
    exit 1
  }
done

while IFS= read -r -d '' binary; do
  [[ "$(file -b "$binary")" == *Mach-O* ]] || continue
  codesign --verify --strict "$binary"
  while IFS= read -r dependency; do
    case "$dependency" in
      /usr/lib/*|/System/*|@*) ;;
      /*)
        echo "Machine-specific dependency in $binary: $dependency" >&2
        exit 1
        ;;
    esac
  done < <(otool -L "$binary" | awk '/^\t/ {print $1}') # universal files repeat the header line
  while IFS= read -r runpath; do
    case "$runpath" in
      /usr/lib/*|/System/*|@*) ;;
      /*)
        echo "Machine-specific runpath in $binary: $runpath" >&2
        exit 1
        ;;
    esac
  done < <(otool -l "$binary" | awk '/cmd LC_RPATH/{found=1} found && /path /{print $2; found=0}')
done < <(find "$stage_app/Contents" -type f -print0)

if [[ -e "$final_app" ]]; then
  [[ -d "$final_app" && ! -L "$final_app" ]] || {
    echo "Candidate destination is not a regular app directory: $final_app" >&2
    exit 1
  }
  mv "$final_app" "$previous_candidate"
fi
mv "$stage_app" "$final_app"
codesign --verify --deep --strict "$final_app"
candidate_ready=1
echo "Candidate ready: $final_app"
echo "Install after normally quitting WMusic: $root_dir/script/install_local_app.sh"
du -sh "$final_app"
