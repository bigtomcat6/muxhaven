#!/bin/sh
# Decode the canonical committed icon before Xcode signs the finished app bundle.
set -eu
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
icon_source="${SCRIPT_INPUT_FILE_0:?Missing icon input}"
icon_output="${SCRIPT_OUTPUT_FILE_0:?Missing icon output}"
/bin/mkdir -p "$(/usr/bin/dirname "$icon_output")"
/usr/bin/base64 -D -i "$icon_source" -o "$icon_output"
