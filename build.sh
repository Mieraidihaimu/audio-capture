#!/bin/bash
set -euo pipefail

source_dir=$(cd "$(dirname "$0")" && pwd)
destination=${1:-"$source_dir/build/Audio Capture.app"}
case "$destination" in
    /*) ;;
    *) destination="$PWD/$destination" ;;
esac
if [[ "$destination" != *.app || -e "$destination" || -L "$destination" ]]; then
    printf 'Choose a new destination ending in .app. Got %s\n' "$destination" >&2
    exit 1
fi

scratch=$(mktemp -d "${TMPDIR:-/tmp}/audio-capture.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
bundle="$scratch/Audio Capture.app"
model_resources="$bundle/Contents/Resources/TinyASR"
mkdir -p "$bundle/Contents/MacOS" "$model_resources"
cp "$source_dir/Info.plist" "$bundle/Contents/Info.plist"

printf 'Preparing bundled TinyASR language packs and Silero VAD\n'
revision=0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239
while read -r checksum file; do
    [[ "$file" =~ ^[a-z_-]+\.(tzf|onnx)\.gz$ ]] || exit 1
    archive="$scratch/$file"
    if [[ -n "${TINYASR_CACHE_DIR:-}" && -f "$TINYASR_CACHE_DIR/$file" ]]; then
        cp "$TINYASR_CACHE_DIR/$file" "$archive"
    else
        /usr/bin/curl --fail --silent --show-error --location --retry 3 --max-time 180 \
            --output "$archive" "https://huggingface.co/TelegramMessenger/TinyASR/resolve/$revision/models/$file"
    fi
    (cd "$scratch" && printf '%s  %s\n' "$checksum" "$file" | /usr/bin/shasum -a 256 --check --quiet)
    gzip -dc "$archive" > "$model_resources/${file%.gz}"
    rm "$archive"
done < "$source_dir/TinyASR.sha256"

for arch in arm64 x86_64; do
    options=(
        --package-path "$source_dir"
        --scratch-path "$scratch/$arch"
        --configuration release
        --triple "$arch-apple-macosx26.0"
        --force-resolved-versions
    )
    xcrun swift build "${options[@]}" --product AudioCapture
    bin_path=$(xcrun swift build "${options[@]}" --show-bin-path)
    cp "$bin_path/AudioCapture" "$scratch/AudioCapture-$arch"
done

tinyasr="$scratch/arm64/checkouts/TinyASRSwift"
cp "$tinyasr/"{LICENSE,NOTICE} "$source_dir/TinyASR Notices.txt" "$model_resources/"
cp -R "$tinyasr/ThirdParty/Rust" "$model_resources/"
cp "$source_dir/Sources/PrivacyInfo.xcprivacy" "$bundle/Contents/Resources/PrivacyInfo.xcprivacy"
cp "$source_dir/Sources/AppIcon.icns" "$bundle/Contents/Resources/AppIcon.icns"

mkdir -p "$bundle/Contents/Frameworks"
if [[ -d "$bin_path/Sparkle.framework" ]]; then
    cp -R "$bin_path/Sparkle.framework" "$bundle/Contents/Frameworks/Sparkle.framework"
fi

xcrun lipo -create "$scratch/AudioCapture-arm64" "$scratch/AudioCapture-x86_64" \
    -output "$bundle/Contents/MacOS/AudioCapture"
install_name_tool -add_rpath "@executable_path/../Frameworks" "$bundle/Contents/MacOS/AudioCapture"

sign_identity="${DEVELOPER_ID_APPLICATION:-}"
if [[ -z "$sign_identity" ]]; then
    sign_identity=$(security find-identity -v -p codesigning \
        | awk '/"(Developer ID Application|Apple Development):/ && !found++ { print $2 }')
fi
if [[ -z "$sign_identity" ]]; then
    sign_identity=-
    printf 'Warning: signing ad hoc. macOS treats each build as a new app, so permissions must be granted again after every build.\n' >&2
fi
sign_args=(--force --sign "$sign_identity" --options runtime)
if [[ "$sign_identity" != "-" ]]; then
    sign_args+=(--timestamp)
fi

if [[ -d "$bundle/Contents/Frameworks/Sparkle.framework" ]]; then
    codesign "${sign_args[@]}" --deep "$bundle/Contents/Frameworks/Sparkle.framework"
fi

codesign "${sign_args[@]}" --entitlements "$source_dir/AudioCapture.entitlements" "$bundle"
codesign --verify --strict "$bundle"
mkdir -p "$(dirname "$destination")"
mv "$bundle" "$destination"
printf '%s\n' "$destination"
