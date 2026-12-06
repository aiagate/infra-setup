#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 1 || ! -f $1 ]]; then
    echo "Usage: $0 SITE.conf" >&2
    exit 2
fi
provider_dir=$(cd -- "$(dirname -- "$0")" && pwd)
# shellcheck disable=SC1090
source "$(realpath -- "$1")"
: "${SNIPPET_STORAGE:?}"
volume="$SNIPPET_STORAGE:snippets/infra-setup-ubuntu.yaml"

# Verify the storage is mounted before writing through its filesystem path.
status=$(pvesh get "/nodes/$(hostname -s)/storage" --storage "$SNIPPET_STORAGE" --content snippets --enabled 1 --output-format json)
if ! perl -MJSON::PP -0777 -e 'exit !grep { $_->{storage} eq $ARGV[0] && $_->{active} } @{decode_json(<STDIN>)}' \
        -- "$SNIPPET_STORAGE" <<< "$status"; then
    echo "Active snippets storage required: $SNIPPET_STORAGE" >&2
    exit 1
fi
destination=$(pvesm path "$volume")
mkdir -p -- "$(dirname -- "$destination")"
source_file="$provider_dir/../../cloud-init/ubuntu/vendor.yaml"
if cmp -s -- "$source_file" "$destination"; then
    exit 0
fi
temporary=$(mktemp -- "${destination}.XXXXXX")
trap 'rm -f -- "$temporary"' EXIT
install -m 0644 -- "$source_file" "$temporary"
mv -f -- "$temporary" "$destination"
