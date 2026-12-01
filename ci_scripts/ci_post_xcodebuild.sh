#!/bin/bash
set +x
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077
script_dir=$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
if test "${CI_XCODEBUILD_ACTION:-}" != archive; then
    printf 'No distribution packaging for a non-archive action\n'
    exit 0
fi
python3 "$script_dir/cloud-upload.py" validate-env --archive >/dev/null
exec /bin/bash "$script_dir/package-dmg.sh"
