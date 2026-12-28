#!/bin/bash
# SwiftPM's Xcode build emits the compiler's constant values but this project
# assembles the .app itself. Include the matching metadata before signing.
set -euo pipefail
cd "$(dirname "$0")/.."
bin="$1"
output="$2"
processor=$(xcrun --find appintentsmetadataprocessor)
arch=$(uname -m)
folder="$(dirname "$(dirname "$bin")")/Intermediates.noindex/Mountly.build/$(basename "$bin")/Mountly-p.build/Objects-normal/$arch"
sources="$folder/Mountly.SwiftFileList"
test -s "$sources"
values="$folder/Shortcuts.swiftconstvalues"
if [[ "$(basename "$bin")" == Release ]]; then values="$folder/Mountly-primary.swiftconstvalues"; fi
test -s "$values"
list=$(mktemp)
trap 'rm -f "$list"' EXIT
printf '%s\n' "$values" >"$list"
"$processor" --output "$output" --toolchain-dir "${processor%/usr/bin/*}" \
  --module-name Mountly --sdk-root "$(xcrun --sdk macosx --show-sdk-path)" \
  --xcode-version "$(xcodebuild -version | awk '/Build version/{print $3}')" \
  --platform-family macOS --deployment-target 27.0 --target-triple "$arch-apple-macos27.0" \
  --source-file-list "$sources" --swift-const-vals-list "$list" --force
test -s "$output/Metadata.appintents/extract.actionsdata"
python3 - "$output/Metadata.appintents/extract.actionsdata" <<'PYTHON'
import json, sys
from pathlib import Path
actions = json.loads(Path(sys.argv[1]).read_bytes())["actions"]
required = {"MountVolumeIntent", "EjectVolumeIntent", "VolumeStatusIntent", "CopyVolumeFileIntent"}
if not required.issubset(actions):
    raise SystemExit("Missing Mountly shortcut actions")
PYTHON
