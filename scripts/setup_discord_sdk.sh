#!/usr/bin/env bash
set -euo pipefail

# SDK binaries are downloaded from the application's Discord Developer Portal,
# not mirrored in this repository. No client secret or bot token is needed.
sdk_source="${1:-${DISCORD_SOCIAL_SDK_DIR:-}}"
if [[ -z "$sdk_source" ]]; then
  echo "Usage: bash scripts/setup_discord_sdk.sh /path/to/discord_social_sdk" >&2
  exit 1
fi
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
sdk_target="$repo_root/third_party/mornye_discord/sdk"
for sdk_file in include/discordpp.h lib/release/discord_partner_sdk.aar lib/release/discord_partner_sdk.xcframework/Info.plist; do
  if [[ ! -f "$sdk_source/$sdk_file" ]]; then
    echo "Missing SDK file: $sdk_file" >&2
    exit 1
  fi
done
rm -rf "$sdk_target/android"
mkdir -p "$sdk_target/android"
cp "$sdk_source/lib/release/discord_partner_sdk.aar" "$sdk_target/"
if [[ -n "${DISCORD_SDK_AAR_SHA256:-}" ]]; then
  actual_sha="$( (sha256sum "$sdk_target/discord_partner_sdk.aar" 2>/dev/null || shasum -a 256 "$sdk_target/discord_partner_sdk.aar") | awk '{print $1}' )"
  if [[ "$actual_sha" != "$DISCORD_SDK_AAR_SHA256" ]]; then
    echo "Error: discord_partner_sdk.aar SHA-256 mismatch (expected $DISCORD_SDK_AAR_SHA256, got $actual_sha)." >&2
    rm -f "$sdk_target/discord_partner_sdk.aar"
    exit 1
  fi
fi
python3 - "$sdk_target/discord_partner_sdk.aar" "$sdk_target/android" <<'PY'
import os, sys, zipfile
archive, dest = sys.argv[1], os.path.realpath(sys.argv[2])
with zipfile.ZipFile(archive, "r") as zf:
    for info in zf.infolist():
        target = os.path.realpath(os.path.join(dest, info.filename))
        if target != dest and not target.startswith(dest + os.sep):
            raise SystemExit(f"Unsafe ZIP entry in AAR: {info.filename}")
    zf.extractall(dest)
PY
mkdir -p "$repo_root/third_party/mornye_discord/ios/Frameworks"
cp -R "$sdk_source/lib/release/discord_partner_sdk.xcframework" "$repo_root/third_party/mornye_discord/ios/Frameworks/"
cp "$sdk_source/License-Notices.txt" "$sdk_target/"
mkdir -p "$sdk_target/notices"
cp "$sdk_source/License-Notices.txt" "$sdk_target/notices/Discord-License-Notices.txt"
cp "$sdk_source/License-Notices.txt" "$repo_root/third_party/mornye_discord/ios/Frameworks/Discord-License-Notices.txt"
cp "$repo_root/third_party/mornye_discord/ios/DiscordSimulator.xcconfig" "$repo_root/third_party/mornye_discord/ios/Frameworks/"
echo "Discord SDK staged. Run flutter pub get and rebuild both platforms."
