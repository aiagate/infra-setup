#!/usr/bin/env bash
set -euo pipefail

die() {
    printf '%s\n' "$*" >&2
    exit 1
}

[[ $# == 2 || $# == 3 ]] || die "Usage: $0 SITE.conf MACHINES_DIR [VMID]"
[[ $(id -u) == 0 ]] || die 'Run this script as root on the Proxmox VE node.'
[[ -f $1 && -r $1 ]] || die "Cannot read site config: $1"
site_config=$(realpath -- "$1")
machines_dir=$(cd -- "$2" && pwd -P) || die "Cannot open machines directory: $2"
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)

TEMPLATE_ID=
SNIPPET_STORAGE=
# Site and machine configuration files are trusted Bash.
source "$site_config"
vmid_pattern='^[1-9][0-9]{2,8}$'
[[ $TEMPLATE_ID =~ $vmid_pattern ]] || die "Invalid TEMPLATE_ID in $site_config"
[[ $SNIPPET_STORAGE =~ ^[A-Za-z][A-Za-z0-9._-]*$ ]] || die "Invalid SNIPPET_STORAGE in $site_config"

if [[ $# == 3 ]]; then
    [[ $3 =~ $vmid_pattern ]] || die "Invalid VMID: $3"
    configs=("$machines_dir/$3.conf")
else
    shopt -s nullglob
    configs=("$machines_dir"/*.conf)
fi
(( ${#configs[@]} )) || die "No machine configs found in $machines_dir"

node=$(hostname -s)
vendor_volume="$SNIPPET_STORAGE:snippets/infra-setup-ubuntu.yaml"
template_size=
published=false

guest_state() {
    pvesh get /cluster/resources --type vm --output-format json |
        perl -MJSON::PP -0777 -e '
            my ($vmid, $node, $name) = @ARGV;
            for my $guest (@{decode_json(<STDIN>)}) {
                next unless $guest->{vmid} == $vmid;
                if ($guest->{type} eq "qemu" && $guest->{node} eq $node &&
                    ($guest->{name} // "") eq $name && !$guest->{template}) {
                    print "matching\n";
                } else {
                    print "conflict\n";
                }
                exit;
            }
            print "free\n";
        ' -- "$1" "$node" "$2"
}

check_template() {
    local config size
    config=$(qm config "$TEMPLATE_ID" --current 1) || die "Cannot read local template $TEMPLATE_ID"
    grep -Fxq 'template: 1' <<< "$config" ||
        die "VMID $TEMPLATE_ID is not a QEMU template"
    if grep -Eq '^(lock|cipassword):' <<< "$config"; then
        die "Template $TEMPLATE_ID is locked or has a cloud-init password"
    fi
    grep -Fxq "cicustom: vendor=$vendor_volume" <<< "$config" ||
        die "Template $TEMPLATE_ID needs vendor snippet $vendor_volume"
    size=$(sed -nE 's/^scsi0: .*[, ]size=([^,]+).*$/\1/p' <<< "$config")
    [[ $size =~ ^[1-9][0-9]*(\.[0-9]+)?[BKMGTPE]?$ ]] ||
        die "Cannot determine the scsi0 disk size of template $TEMPLATE_ID"
    template_size=$(numfmt --from=iec "${size%B}")
}

provision_vm() (
    local vmid=$1 key_source=$2 requested_size=$3
    local key_file='' snippet_temp='' snippet_path key_line snippet_volume
    local key_pattern='^((ssh-|ecdsa-|sk-)[^[:space:]]+[[:blank:]]+[A-Za-z0-9+/]+={0,2})([[:blank:]].*)?$'
    local -a settings=(--cores "$CORES" --memory "$MEMORY_MIB" --ciuser "$CI_USER"
        --ciupgrade 0 --ipconfig0 "$IP_CONFIG")

    trap 'if [[ -n $key_file ]]; then rm -f -- "$key_file"; fi
          if [[ -n $snippet_temp ]]; then rm -f -- "$snippet_temp"; fi' EXIT

    # Keep only the key type and data to avoid YAML syntax in SSH key comments.
    key_file=$(mktemp)
    while IFS= read -r key_line || [[ -n $key_line ]]; do
        key_line=${key_line%$'\r'}
        [[ $key_line =~ $key_pattern ]] || die "Invalid SSH public key in $key_source"
        printf '%s\n' "${BASH_REMATCH[1]}" >> "$key_file"
    done < "$key_source"
    [[ -s $key_file ]] || die "No SSH public keys in $key_source"
    settings+=(--sshkeys "$key_file")
    if [[ -n $DNS_SERVERS ]]; then
        settings+=(--nameserver "$DNS_SERVERS")
    fi

    snippet_volume="$SNIPPET_STORAGE:snippets/infra-setup-vm-$vmid.yaml"
    snippet_path=$(pvesm path "$snippet_volume")
    [[ $snippet_path == /* ]] || die "Cannot resolve snippet path for VMID $vmid"
    snippet_temp=$(mktemp -- "${snippet_path}.XXXXXX")

    printf 'Creating VMID %s (%s)\n' "$vmid" "$VM_NAME"
    qm clone "$TEMPLATE_ID" "$vmid" --full 1 --name "$VM_NAME"
    qm set "$vmid" "${settings[@]}"
    if (( requested_size > template_size )); then
        qm resize "$vmid" scsi0 "${DISK_SIZE_GIB}G"
    fi

    # Retain the generated account, keys and hostname. Network and metadata
    # continue to come directly from Proxmox's cloud-init generator.
    # Quote bare names such as "yes" or "null" so YAML preserves them as strings.
    qm cloudinit dump "$vmid" user |
        sed -E "s/^((hostname|fqdn|user): )([A-Za-z0-9_.-]+)$/\\1'\\3'/" > "$snippet_temp"
    local header
    IFS= read -r header < "$snippet_temp"
    [[ $header == '#cloud-config' ]] || die "Expected cloud-config from qm for VMID $vmid"
    {
        printf '\nwrite_files:\n'
        printf '  - path: /etc/infra-setup/options\n'
        printf "    owner: root:root\n    permissions: '0600'\n"
        printf '    content: |\n      DEVELOPMENT=%s\n' "$DEVELOPMENT"
        printf '      EXTRA_PACKAGES=('
        if (( ${#EXTRA_PACKAGES[@]} )); then
            printf '%s ' "${EXTRA_PACKAGES[@]}"
        fi
        printf ')\n'
    } >> "$snippet_temp"
    chmod 0644 "$snippet_temp"
    mv -fT -- "$snippet_temp" "$snippet_path"
    snippet_temp=

    qm set "$vmid" --cicustom "vendor=$vendor_volume,user=$snippet_volume"
    qm start "$vmid"
    printf 'Started VMID %s (%s)\n' "$vmid" "$VM_NAME"
)

create_vm() {
    local config=$1 vmid state key_path package requested_size
    local VM_NAME='' CI_USER='' SSH_PUBLIC_KEY_FILE='' IP_CONFIG='' DNS_SERVERS=''
    local CORES='' MEMORY_MIB='' DISK_SIZE_GIB='' DEVELOPMENT=''
    local -a EXTRA_PACKAGES=()
    local name_pattern='^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*$'
    local package_pattern='^[a-z0-9][a-z0-9+.-]+(:[a-z0-9][a-z0-9-]*)?$'

    [[ -f $config && -r $config ]] || die "Cannot read machine config: $config"
    vmid=${config##*/}
    vmid=${vmid%.conf}
    [[ $vmid =~ $vmid_pattern ]] || die "Expected a machine config named VMID.conf: $config"
    [[ $vmid != "$TEMPLATE_ID" ]] || die "VMID $vmid is reserved for the template"
    source "$config"
    [[ $VM_NAME =~ $name_pattern ]] || die "Invalid VM_NAME in $config"

    state=$(guest_state "$vmid" "$VM_NAME")
    case $state in
        matching)
            printf 'Skipping existing VMID %s (%s) on %s\n' "$vmid" "$VM_NAME" "$node"
            return
            ;;
        conflict) die "VMID $vmid is occupied by a different guest or a template" ;;
        free) ;;
        *) die "Could not determine whether VMID $vmid is available" ;;
    esac

    [[ $CI_USER =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "Invalid CI_USER in $config"
    [[ $CORES =~ ^[1-9][0-9]*$ && $MEMORY_MIB =~ ^[1-9][0-9]*$ &&
       $DISK_SIZE_GIB =~ ^[1-9][0-9]*$ ]] || die "CORES, MEMORY_MIB and DISK_SIZE_GIB must be positive integers in $config"
    [[ -n $IP_CONFIG ]] || die "IP_CONFIG is required in $config"
    [[ $DEVELOPMENT == true || $DEVELOPMENT == false ]] || die "DEVELOPMENT must be true or false in $config"
    for package in "${EXTRA_PACKAGES[@]}"; do
        # APT interprets trailing + and - as operation modifiers.
        [[ $package =~ $package_pattern && $package != *[+-] ]] ||
            die "Invalid package name in $config: $package"
    done

    [[ -n $SSH_PUBLIC_KEY_FILE ]] || die "SSH_PUBLIC_KEY_FILE is required in $config"
    key_path=$SSH_PUBLIC_KEY_FILE
    if [[ $key_path != /* ]]; then
        key_path=${config%/*}/$key_path
    fi
    [[ -f $key_path && -r $key_path ]] || die "Cannot read SSH public key file: $key_path"

    if [[ -z $template_size ]]; then
        check_template
    fi
    requested_size=$(numfmt --from=iec "${DISK_SIZE_GIB}G")
    (( requested_size >= template_size )) ||
        die "DISK_SIZE_GIB for VMID $vmid is smaller than template scsi0 (${template_size} bytes)"

    if [[ $published == false ]]; then
        "$script_dir/publish-cloud-init.sh" "$site_config"
        published=true
    fi
    provision_vm "$vmid" "$key_path" "$requested_size"
}

for machine_config in "${configs[@]}"; do
    create_vm "$machine_config"
done
