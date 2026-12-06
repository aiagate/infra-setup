#!/usr/bin/env bash
set -euo pipefail

fail() {
    printf 'Error: %s\n' "$*" >&2
    exit 1
}

[[ $# == 1 ]] || fail "Usage: ${0##*/} SITE.conf"
(( EUID == 0 )) || fail 'Run this script as root on the Proxmox VE node.'
config_path=$(realpath -- "$1")
[[ -f $config_path && -r $config_path ]] || fail "Cannot read config: $config_path"
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# The environment file is trusted Bash code.
source "$config_path"

: "${TEMPLATE_ID:?Set TEMPLATE_ID in the config}"
: "${TEMPLATE_NAME:?Set TEMPLATE_NAME in the config}"
: "${STORAGE:?Set STORAGE in the config}"
: "${BRIDGE:?Set BRIDGE in the config}"
: "${CORES:?Set CORES in the config}"
: "${MEMORY_MIB:?Set MEMORY_MIB in the config}"
: "${IMAGE_CACHE_DIR:?Set IMAGE_CACHE_DIR in the config}"
: "${SNIPPET_STORAGE:?Set SNIPPET_STORAGE in the config}"

[[ $TEMPLATE_ID =~ ^[1-9][0-9]{2,8}$ ]] || fail "Invalid VM ID: $TEMPLATE_ID"
[[ $IMAGE_CACHE_DIR == /* && $IMAGE_CACHE_DIR != *,* ]] ||
    fail 'IMAGE_CACHE_DIR must be an absolute path without commas.'

node=$(hostname -s)
resources=$(pvesh get /cluster/resources --type vm --output-format json)
owner=$(perl -MJSON::PP -0777 -e '
    for my $guest (@{decode_json(<STDIN>)}) {
        if ($guest->{vmid} == $ARGV[0]) {
            print "$guest->{type}/$guest->{node}\n";
            last;
        }
    }
' -- "$TEMPLATE_ID" <<< "$resources")
if [[ -n $owner ]]; then
    [[ $owner == "qemu/$node" ]] || fail "VM ID $TEMPLATE_ID is already used by $owner."
    existing=$(pvesh get "/nodes/$node/qemu/$TEMPLATE_ID/config" --current 1 --output-format json)
    if ! perl -MJSON::PP -0777 -e '
        my $guest = decode_json(<STDIN>);
        exit($guest->{template} && ($guest->{name} // q{}) eq $ARGV[0] ? 0 : 1);
    ' -- "$TEMPLATE_NAME" <<< "$existing"; then
        fail "VM ID $TEMPLATE_ID is already in use. Expected template $TEMPLATE_NAME on $node."
    fi
fi

"$script_dir/publish-cloud-init.sh" "$config_path"
if [[ -n $owner ]]; then
    printf 'Template %s (%s) already exists on %s.\n' "$TEMPLATE_ID" "$TEMPLATE_NAME" "$node"
    exit 0
fi

image=ubuntu-26.04-server-cloudimg-amd64.img
image_url=https://cloud-images.ubuntu.com/releases/26.04/release
mkdir -p -- "$IMAGE_CACHE_DIR"
cached_image=$IMAGE_CACHE_DIR/$image
manifest=$(curl --fail --silent --show-error --location "$image_url/SHA256SUMS")
checksum=$(awk -v image="$image" '
    $2 == image || $2 == "*" image {
        if (++matches > 1 || length($1) != 64 || $1 !~ /^[[:xdigit:]]+$/) exit 1
        sum = tolower($1)
    }
    END {
        if (matches != 1 || !sum) exit 1
        print sum
    }
' <<< "$manifest") || fail "Cannot find a unique SHA-256 checksum for $image."

verify_image() {
    local result
    result=$(sha256sum < "$1") && [[ ${result%% *} == "$checksum" ]]
}

if [[ ! -f $cached_image ]] || ! verify_image "$cached_image"; then
    download=$(mktemp -- "$IMAGE_CACHE_DIR/.$image.XXXXXX")
    trap 'rm -f -- "$download"' EXIT
    curl --fail --silent --show-error --location --output "$download" "$image_url/$image"
    verify_image "$download" || fail "SHA-256 mismatch for $image."
    mv -fT -- "$download" "$cached_image"
    trap - EXIT
fi

vendor_volume=$SNIPPET_STORAGE:snippets/infra-setup-ubuntu.yaml
qm create "$TEMPLATE_ID" --name "$TEMPLATE_NAME" --ostype l26 \
    --cores "$CORES" --memory "$MEMORY_MIB" --net0 "virtio,bridge=$BRIDGE" \
    --scsihw virtio-scsi-pci --scsi0 "$STORAGE:0,import-from=$cached_image" \
    --boot order=scsi0 --ide2 "$STORAGE:cloudinit" --citype nocloud \
    --ciupgrade 0 --cicustom "vendor=$vendor_volume" --agent enabled=1

# Run the synchronous CLI in a transient service and return after it starts.
unit=infra-setup-template-${TEMPLATE_ID}.service
systemd-run --unit="$unit" --property=Type=exec --collect qm template "$TEMPLATE_ID"
printf 'Submitted template conversion for %s (%s) in %s.\n' "$TEMPLATE_ID" "$TEMPLATE_NAME" "$unit"
