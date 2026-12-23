#!/usr/bin/env bash
# =============================================================================
#  proxmox-fpp-master.sh
#
#  Creates a Debian 13 (Trixie) VM on Proxmox VE and installs Falcon Player
#  (FPP) on it automatically on first boot, ready to act as an FPP Master,
#  with optional USB audio passthrough (USB sound card / FM transmitter).
#
#  Run as root in the Proxmox host shell:
#      bash proxmox-fpp-master.sh
#  or the one-line form:
#      bash -c "$(curl -fsSL https://raw.githubusercontent.com/lmpearce22/fpp-proxmox/main/proxmox-fpp-master.sh)"
#
#  Attach a USB sound card later (without rebuilding the VM):
#      bash proxmox-fpp-master.sh --attach-usb <VMID>
#  or the one-line form:
#      bash -c "$(curl -fsSL https://raw.githubusercontent.com/lmpearce22/fpp-proxmox/main/proxmox-fpp-master.sh)" -- --attach-usb <VMID>
#
#  Verified facts this script relies on:
#   * Image: https://cloud.debian.org/images/cloud/trixie/latest/debian-13-generic-amd64.qcow2
#     ("generic", NOT "genericcloud": generic ships linux-image-amd64 with
#     snd-usb-audio and the USB host drivers; the cloud kernel has neither).
#   * FPP branch "v10.6" exists (the release tag is "10.6"; using the branch
#     keeps /opt/fpp on a tracking branch so in-app updates keep working).
#   * FPP_Install.sh flags: --branch <branch>, --yes / -y (non-interactive).
#     Default (no --img) "side install" mode leaves hostname, networking and
#     existing users (debian) alone, so it does not fight cloud-init.
# =============================================================================

set -Eeuo pipefail

# How this script was started decides how its hints should tell the user to
# re-run it. Under the one-line form
#   bash -c "$(curl -fsSL .../proxmox-fpp-master.sh)" -- --attach-usb 110
# $0 is "bash" (no args) or "--" (args after --), and in a login shell "-bash".
# In those cases there is no script file, so print the one-line command.
SCRIPT_URL="https://raw.githubusercontent.com/lmpearce22/fpp-proxmox/main/proxmox-fpp-master.sh"
ONE_LINER="bash -c \"\$(curl -fsSL ${SCRIPT_URL})\""
case "$0" in
    bash|-bash|sh|-sh|dash|-dash|--|-)
        SCRIPT_NAME="proxmox-fpp-master.sh"
        RUN_CMD="${ONE_LINER}"
        # Arguments must follow "--" so bash passes them to the script.
        RUN_CMD_ARGS="${ONE_LINER} --"
        ;;
    *)
        SCRIPT_NAME="$(basename -- "$0")"
        RUN_CMD="bash ${SCRIPT_NAME}"
        RUN_CMD_ARGS="${RUN_CMD}"
        ;;
esac
VERSION="1.0.1"

# ---------------------------------------------------------------- defaults --
VMID="${VMID:-}"
VM_NAME="${VM_NAME:-fpp-master}"
STORAGE="${STORAGE:-}"
SNIPPET_STORAGE="${SNIPPET_STORAGE:-}"
BRIDGE="${BRIDGE:-vmbr0}"
VLAN="${VLAN:-}"
IP_MODE="${IP_MODE:-dhcp}"          # dhcp | static
STATIC_IP="${STATIC_IP:-}"          # e.g. 192.168.1.50/24
GATEWAY="${GATEWAY:-}"
DNS="${DNS:-}"
CORES="${CORES:-2}"
MEMORY="${MEMORY:-2048}"
DISK_GB="${DISK_GB:-32}"
TIMEZONE="${TIMEZONE:-Australia/Adelaide}"
FPP_BRANCH="${FPP_BRANCH:-v10.6}"
USB_IDS="${USB_IDS:-}"              # comma separated vvvv:pppp / list numbers, or "none"
CI_PASSWORD="${CI_PASSWORD:-}"      # optional console/SSH password for user "debian"
SSH_KEY_FILE="${SSH_KEY_FILE:-}"
IMAGE_DIR="${IMAGE_DIR:-/var/lib/vz/template/iso}"
IMAGE_URL="${IMAGE_URL:-https://cloud.debian.org/images/cloud/trixie/latest/debian-13-generic-amd64.qcow2}"
SUMS_URL="${SUMS_URL:-https://cloud.debian.org/images/cloud/trixie/latest/SHA512SUMS}"
ASSUME_YES="${ASSUME_YES:-0}"
START_VM=1
ATTACH_MODE_VMID=""
IMAGE_FILE="debian-13-generic-amd64.qcow2"

# ------------------------------------------------------------------ output --
if [[ -t 1 ]]; then
    C_RESET=$'\e[0m'; C_BOLD=$'\e[1m'; C_GREEN=$'\e[32m'; C_YELLOW=$'\e[33m'; C_RED=$'\e[31m'; C_CYAN=$'\e[36m'
else
    C_RESET=""; C_BOLD=""; C_GREEN=""; C_YELLOW=""; C_RED=""; C_CYAN=""
fi
info() { printf '%s[*]%s %s\n' "$C_CYAN" "$C_RESET" "$*"; }
ok()   { printf '%s[+]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '%s[!]%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
die()  { printf '%s[x] %s%s\n' "$C_RED" "$*" "$C_RESET" >&2; exit 1; }

trap 'die "Failed at line $LINENO (exit $?). See the messages above."' ERR

usage() {
    cat <<EOF
${SCRIPT_NAME} v${VERSION} - Debian 13 VM + Falcon Player (FPP) master on Proxmox VE

Usage:
  ${RUN_CMD_ARGS} [options]                 Create a new FPP VM
  ${RUN_CMD_ARGS} --attach-usb <VMID>       Attach USB device(s) to an existing VM

Options (each can also be given as an environment variable of the same name):
  --vmid <id>              VM ID (default: next free ID)
  --name <name>            VM name / hostname (default: fpp-master)
  --storage <id>           Storage for the VM disk (default: local-lvm if usable)
  --snippet-storage <id>   Storage for the cloud-init snippet (default: auto)
  --bridge <name>          Network bridge (default: vmbr0)
  --vlan <tag>             VLAN tag (default: none)
  --dhcp                   Use DHCP (default)
  --static <ip/cidr>       Static IPv4, e.g. 192.168.1.50/24 (needs --gateway)
  --gateway <ip>           Gateway for static IP
  --dns <ip>               DNS server for static IP (optional)
  --cores <n>              CPU cores (default: 2, CPU type "host")
  --memory <MB>            RAM in MB (default: 2048)
  --disk <GB>              Disk size in GB (default: 32)
  --timezone <tz>          Timezone (default: Australia/Adelaide)
  --fpp-branch <branch>    FPP git branch (default: v10.6)
  --usb <list>             USB device(s) to pass through: vvvv:pppp[,...], or "none"
  --password <pw>          Console/SSH password for the "debian" user (optional)
  --ssh-key <file>         SSH public key file for the "debian" user (optional)
  --image-dir <dir>        Where to cache the Debian image (default: ${IMAGE_DIR})
  --no-start               Create the VM but do not start it
  -y, --yes                Non-interactive: accept defaults / given values
  -h, --help               Show this help
EOF
}

# ------------------------------------------------------------- arguments ----
need_arg() { [[ $# -ge 2 ]] || die "Option $1 needs a value"; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --vmid)            need_arg "$@"; VMID="$2"; shift 2 ;;
        --name)            need_arg "$@"; VM_NAME="$2"; shift 2 ;;
        --storage)         need_arg "$@"; STORAGE="$2"; shift 2 ;;
        --snippet-storage) need_arg "$@"; SNIPPET_STORAGE="$2"; shift 2 ;;
        --bridge)          need_arg "$@"; BRIDGE="$2"; shift 2 ;;
        --vlan)            need_arg "$@"; VLAN="$2"; shift 2 ;;
        --dhcp)            IP_MODE="dhcp"; shift ;;
        --static)          need_arg "$@"; IP_MODE="static"; STATIC_IP="$2"; shift 2 ;;
        --gateway)         need_arg "$@"; GATEWAY="$2"; shift 2 ;;
        --dns)             need_arg "$@"; DNS="$2"; shift 2 ;;
        --cores)           need_arg "$@"; CORES="$2"; shift 2 ;;
        --memory)          need_arg "$@"; MEMORY="$2"; shift 2 ;;
        --disk)            need_arg "$@"; DISK_GB="$2"; shift 2 ;;
        --timezone)        need_arg "$@"; TIMEZONE="$2"; shift 2 ;;
        --fpp-branch)      need_arg "$@"; FPP_BRANCH="$2"; shift 2 ;;
        --usb)             need_arg "$@"; USB_IDS="$2"; shift 2 ;;
        --password)        need_arg "$@"; CI_PASSWORD="$2"; shift 2 ;;
        --ssh-key)         need_arg "$@"; SSH_KEY_FILE="$2"; shift 2 ;;
        --image-dir)       need_arg "$@"; IMAGE_DIR="$2"; shift 2 ;;
        --no-start)        START_VM=0; shift ;;
        -y|--yes)          ASSUME_YES=1; shift ;;
        --attach-usb)      need_arg "$@"; ATTACH_MODE_VMID="$2"; shift 2 ;;
        -h|--help)         usage; exit 0 ;;
        *)                 usage; die "Unknown option: $1" ;;
    esac
done

# ------------------------------------------------------------- utilities ----
INTERACTIVE=0
if [[ "$ASSUME_YES" != "1" && -t 0 && -r /dev/tty ]]; then
    INTERACTIVE=1
fi

# ask VAR "prompt" "default"
ask() {
    local __var="$1" prompt="$2" def="${3:-}" reply=""
    if [[ "$INTERACTIVE" == "1" ]]; then
        if [[ -n "$def" ]]; then
            read -r -p "$prompt [$def]: " reply < /dev/tty || reply=""
        else
            read -r -p "$prompt: " reply < /dev/tty || reply=""
        fi
    fi
    [[ -n "$reply" ]] || reply="$def"
    printf -v "$__var" '%s' "$reply"
}

# ask_secret VAR "prompt"
ask_secret() {
    local __var="$1" prompt="$2" reply=""
    if [[ "$INTERACTIVE" == "1" ]]; then
        read -r -s -p "$prompt: " reply < /dev/tty || reply=""
        echo > /dev/tty
    fi
    printf -v "$__var" '%s' "$reply"
}

# yesno "prompt" default(y|n) -> returns 0 for yes
yesno() {
    local prompt="$1" def="${2:-y}" reply=""
    if [[ "$INTERACTIVE" != "1" ]]; then
        [[ "$def" == "y" ]]
        return
    fi
    read -r -p "$prompt [$( [[ $def == y ]] && echo 'Y/n' || echo 'y/N' )]: " reply < /dev/tty || reply=""
    reply="${reply:-$def}"
    [[ "$reply" =~ ^[Yy] ]]
}

is_uint()  { [[ "$1" =~ ^[0-9]+$ ]]; }
is_ipv4()  { [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; }
is_cidr()  { [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$ ]]; }
is_usbid() { [[ "$1" =~ ^[0-9a-fA-F]{4}:[0-9a-fA-F]{4}$ ]]; }

vm_exists() { qm status "$1" >/dev/null 2>&1; }

# storage_list <content-type> -> active storage IDs that allow that content
storage_list() {
    pvesm status -content "$1" 2>/dev/null | awk 'NR>1 && $3=="active" {print $1}'
}

storage_has_content() {
    storage_list "$2" | grep -qx -- "$1"
}

# ------------------------------------------------------------ preflight -----
preflight() {
    [[ "$(id -u)" -eq 0 ]] || die "Please run this script as root on the Proxmox VE host."
    local c
    for c in qm pvesh pvesm curl sha512sum awk sed grep; do
        command -v "$c" >/dev/null 2>&1 || die "Required command '$c' not found. Is this a Proxmox VE host?"
    done
    [[ -d /etc/pve ]] || die "/etc/pve not found. Is this a Proxmox VE host?"
}

# --------------------------------------------------------- USB handling -----
USB_TABLE=()
build_usb_table() {
    USB_TABLE=()
    command -v lsusb >/dev/null 2>&1 || { warn "lsusb not found (package usbutils); USB devices cannot be listed. You can still pass --usb vvvv:pppp."; return 0; }
    local line id desc flag e seen
    while IFS= read -r line; do
        id="$(sed -nE 's/^Bus [0-9]+ Device [0-9]+: ID ([0-9a-fA-F]{4}:[0-9a-fA-F]{4}).*/\1/p' <<<"$line")"
        [[ -n "$id" ]] || continue
        desc="$(sed -E 's/^Bus [0-9]+ Device [0-9]+: ID [0-9a-fA-F]{4}:[0-9a-fA-F]{4}[[:space:]]*//' <<<"$line")"
        grep -qiE 'root hub' <<<"$desc" && continue
        flag=""
        if grep -qiE 'audio|sound|speaker|dac|c-media|creative|sound ?blaster|burr-?brown|pcm29|headset|usb pnp' <<<"$desc" \
           || [[ "${id,,}" == 0d8c:* || "${id,,}" == 041e:* ]]; then
            flag="audio"
        fi
        seen=0
        for e in "${USB_TABLE[@]}"; do
            [[ "${e#*|}" == "${id,,}|"* ]] && seen=1
        done
        [[ "$seen" == "1" ]] && continue
        USB_TABLE+=("$(( ${#USB_TABLE[@]} + 1 ))|${id,,}|$desc|$flag")
    done < <(lsusb 2>/dev/null || true)
    return 0
}

print_usb_table() {
    if [[ ${#USB_TABLE[@]} -eq 0 ]]; then
        warn "No USB devices found on this host (other than root hubs)."
        return 0
    fi
    printf '  %-3s %-10s %s\n' "#" "ID" "Device"
    local e idx id desc flag
    for e in "${USB_TABLE[@]}"; do
        IFS='|' read -r idx id desc flag <<<"$e"
        if [[ "$flag" == "audio" ]]; then
            printf '  %-3s %-10s %s %s<-- looks like audio%s\n' "$idx" "$id" "$desc" "$C_GREEN" "$C_RESET"
        else
            printf '  %-3s %-10s %s\n' "$idx" "$id" "$desc"
        fi
    done
}

USB_SELECTED=()
parse_usb_selection() {
    local sel="$1" tok e idx id found
    USB_SELECTED=()
    sel="$(tr -d ' ' <<<"$sel")"
    if [[ -z "$sel" || "${sel,,}" == "none" || "${sel,,}" == "skip" || "$sel" == "0" ]]; then return 0; fi
    local IFS=','
    for tok in $sel; do
        if is_usbid "$tok"; then
            USB_SELECTED+=("${tok,,}")
        elif is_uint "$tok"; then
            found=0
            for e in "${USB_TABLE[@]}"; do
                IFS='|' read -r idx id _ _ <<<"$e"
                if [[ "$idx" == "$tok" ]]; then USB_SELECTED+=("$id"); found=1; fi
            done
            [[ "$found" == "1" ]] || die "USB selection '$tok' is not in the list."
        else
            die "Invalid USB selection '$tok' (use list numbers or vvvv:pppp IDs)."
        fi
    done
}

choose_usb() {
    build_usb_table
    if [[ -n "$USB_IDS" ]]; then
        parse_usb_selection "$USB_IDS"
        return 0
    fi
    if [[ "$INTERACTIVE" != "1" ]]; then
        USB_SELECTED=()
        return 0
    fi
    echo
    info "USB devices attached to this Proxmox host:"
    print_usb_table
    echo
    echo "  Pick the USB sound card / FM transmitter to pass through to the VM."
    echo "  Enter list number(s) separated by commas, a vvvv:pppp ID, or press Enter to skip"
    echo "  (you can attach it later with: ${RUN_CMD_ARGS} --attach-usb <VMID>)."
    local sel
    ask sel "USB audio device(s) to pass through" ""
    parse_usb_selection "$sel"
}

next_usb_slot() {
    local vmid="$1" cfg n
    cfg="$(qm config "$vmid")"
    for n in $(seq 0 4); do
        if ! grep -qE "^usb${n}:" <<<"$cfg"; then echo "$n"; return 0; fi
    done
    return 1
}

attach_usb_ids() {
    local vmid="$1"; shift
    local id slot cfg
    cfg="$(qm config "$vmid")"
    for id in "$@"; do
        if grep -qiE "^usb[0-9]+:.*host=${id}" <<<"$cfg"; then
            warn "USB ${id} is already attached to VM ${vmid}; skipping."
            continue
        fi
        slot="$(next_usb_slot "$vmid")" || die "No free USB slot (usb0-usb4) on VM ${vmid}."
        qm set "$vmid" "-usb${slot}" "host=${id},usb3=1" >/dev/null
        ok "Attached USB ${id} to VM ${vmid} as usb${slot} (host=${id},usb3=1)"
        cfg="$(qm config "$vmid")"
    done
}

attach_usb_mode() {
    local vmid="$1" sel
    is_uint "$vmid" || die "Invalid VMID '$vmid'"
    vm_exists "$vmid" || die "VM ${vmid} does not exist."
    build_usb_table
    echo
    info "USB devices attached to this Proxmox host:"
    print_usb_table
    echo
    info "Current USB configuration of VM ${vmid}:"
    qm config "$vmid" | grep -E '^usb[0-9]+:' || echo "  (none)"
    echo
    if [[ -n "$USB_IDS" ]]; then
        sel="$USB_IDS"
    else
        [[ -r /dev/tty ]] || die "No terminal available; use --usb <vvvv:pppp> together with --attach-usb."
        INTERACTIVE=1
        ask sel "USB device(s) to attach (numbers or vvvv:pppp, comma separated)" ""
    fi
    parse_usb_selection "$sel"
    [[ ${#USB_SELECTED[@]} -gt 0 ]] || die "Nothing selected."
    attach_usb_ids "$vmid" "${USB_SELECTED[@]}"
    echo
    ok "Done. If the VM is running, Proxmox hot-plugs the device; otherwise it appears at next start."
    echo "   Check inside the VM with:  lsusb   and   aplay -l"
    echo "   Then in the FPP web UI pick it under FPP Settings > Audio/Video > Audio Output Device."
}

# -------------------------------------------------------- cloud-init YAML ---
yaml_squote() {
    local s="$1"
    printf "'%s'" "${s//\'/\'\'}"
}

write_cloudinit_yaml() {
    local out="$1" pw_block="" key_block="" k
    if [[ -n "$CI_PASSWORD" ]]; then
        pw_block="ssh_pwauth: true
chpasswd:
  expire: false
  users:
    - name: debian
      password: $(yaml_squote "$CI_PASSWORD")
      type: text"
    fi
    if [[ -n "$SSH_KEY_FILE" ]]; then
        key_block="ssh_authorized_keys:"
        while IFS= read -r k || [[ -n "$k" ]]; do
            [[ -n "${k// /}" ]] && key_block+=$'\n'"  - $(yaml_squote "$k")"
        done < "$SSH_KEY_FILE"
    fi

    # Custom user-data replaces the user-data Proxmox generates, so an optional
    # password / SSH key is embedded here. Network config still comes from
    # Proxmox (--ipconfig0).
    cat > "$out" <<EOF
#cloud-config
# Falcon Player (FPP) master on Debian 13 - generated by ${SCRIPT_NAME} v${VERSION}
hostname: ${VM_NAME}
preserve_hostname: false
timezone: ${TIMEZONE}
${pw_block}
${key_block}

package_update: true
packages:
  - qemu-guest-agent
  - curl
  - ca-certificates
  - usbutils
  - alsa-utils
  - git

write_files:
  - path: /usr/local/sbin/fpp-firstboot-install.sh
    owner: root:root
    permissions: '0755'
    content: |
      #!/bin/bash
      # Installs Falcon Player (FPP) branch ${FPP_BRANCH}. Safe to re-run if a previous run failed:
      #   sudo /usr/local/sbin/fpp-firstboot-install.sh
      LOG=/var/log/fpp-install.log
      DONE=/var/lib/fpp-firstboot.done
      BRANCH="${FPP_BRANCH}"
      exec >>"\$LOG" 2>&1
      echo "=== FPP first-boot installer started at \$(date) ==="
      if [ -f "\$DONE" ]; then
          echo "Already installed (\$DONE exists); nothing to do."
          exit 0
      fi
      export HOME=/root DEBIAN_FRONTEND=noninteractive

      echo "Waiting for internet access..."
      for i in \$(seq 1 60); do
          if curl -fsI --max-time 10 https://github.com >/dev/null 2>&1; then break; fi
          sleep 5
      done

      echo "Waiting for apt/dpkg locks..."
      for ((i = 1; i <= 120; i++)); do
          if ! fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1 && ! fuser /var/lib/apt/lists/lock >/dev/null 2>&1; then break; fi
          sleep 5
      done

      systemctl enable --now qemu-guest-agent.service || true

      cd /root || exit 1
      if ! curl -fsSL --retry 5 --retry-delay 5 -o /root/FPP_Install.sh \
              "https://raw.githubusercontent.com/FalconChristmas/fpp/\${BRANCH}/SD/FPP_Install.sh"; then
          echo "ERROR: could not download FPP_Install.sh for branch \${BRANCH}"
          exit 1
      fi
      chmod 700 /root/FPP_Install.sh

      # Default (side install) mode keeps the hostname, cloud-init networking and the debian user.
      echo "Running: FPP_Install.sh --branch \${BRANCH} --yes"
      rc=0
      /root/FPP_Install.sh --branch "\${BRANCH}" --yes || rc=\$?
      if [ "\$rc" -eq 0 ] && grep -q "FPP Install Complete" /root/FPP_Install.log 2>/dev/null; then
          touch "\$DONE"
          echo "=== FPP install finished successfully at \$(date); rebooting ==="
          sync
          systemctl reboot
          exit 0
      fi
      echo "=== ERROR: FPP install did not complete (exit \$rc) at \$(date). See \$LOG and /root/FPP_Install.log ==="
      echo "=== Fix the problem (usually network/apt) and re-run: sudo /usr/local/sbin/fpp-firstboot-install.sh ==="
      exit 1
  - path: /etc/systemd/system/fpp-firstboot-install.service
    owner: root:root
    permissions: '0644'
    content: |
      [Unit]
      Description=Install Falcon Player (FPP) on first boot
      Wants=network-online.target
      After=network-online.target cloud-final.service
      ConditionPathExists=!/var/lib/fpp-firstboot.done

      [Service]
      Type=oneshot
      ExecStart=/usr/local/sbin/fpp-firstboot-install.sh
      TimeoutStartSec=0
      RemainAfterExit=yes

      [Install]
      WantedBy=multi-user.target
  - path: /etc/profile.d/fpp-install-status.sh
    owner: root:root
    permissions: '0644'
    content: |
      # shellcheck shell=sh
      # Shown on interactive login (console / SSH)
      if [ -n "\$PS1" ]; then
        if [ -f /var/lib/fpp-firstboot.done ]; then
          echo "Falcon Player (FPP) is installed. Web UI: http://\$(hostname -I 2>/dev/null | awk '{print \$1}')/"
        else
          echo "Falcon Player (FPP) install is running or did not finish. Watch it:  sudo tail -f /var/log/fpp-install.log"
        fi
      fi

runcmd:
  - [ systemctl, daemon-reload ]
  - [ systemctl, enable, --now, qemu-guest-agent.service ]
  - [ systemctl, enable, fpp-firstboot-install.service ]
  - [ systemctl, start, --no-block, fpp-firstboot-install.service ]
EOF
    chmod 600 "$out"
}

# ---------------------------------------------------- snippet storage -------
snippet_dir_for() {
    local p
    if p="$(pvesm path "${1}:snippets/.probe" 2>/dev/null)" && [[ -n "$p" ]]; then
        dirname "$p"
        return 0
    fi
    return 1
}

ensure_snippet_storage() {
    local list current=""
    list="$(storage_list snippets || true)"
    if [[ -n "$SNIPPET_STORAGE" ]]; then
        grep -qx -- "$SNIPPET_STORAGE" <<<"$list" || die "Storage '$SNIPPET_STORAGE' is not active or does not allow snippets."
        return 0
    fi
    if [[ -n "$list" ]]; then
        if grep -qx local <<<"$list"; then SNIPPET_STORAGE="local"; else SNIPPET_STORAGE="$(head -n1 <<<"$list")"; fi
        return 0
    fi

    info "No storage currently allows snippets; enabling 'snippets' on storage 'local' (existing content types are kept)."
    current="$(pvesh get /storage/local --output-format json 2>/dev/null \
        | tr ',' '\n' | sed -nE 's/.*"content"[[:space:]]*:[[:space:]]*"([^"]*)".*/\1/p' | head -n1 || true)"
    [[ -n "$current" ]] || current="iso,vztmpl,backup"
    if [[ ",$current," != *",snippets,"* ]]; then
        pvesm set local --content "${current},snippets"
    fi
    storage_has_content local snippets || die "Could not enable snippets on 'local'. Enable it under Datacenter > Storage > local > Edit > Content, then re-run."
    SNIPPET_STORAGE="local"
}

# ------------------------------------------------------------ validation ----
validate_inputs() {
    [[ "$VM_NAME" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]] || die "Invalid VM name '$VM_NAME' (letters, digits, hyphens)."
    if ! is_uint "$VMID" || (( VMID < 100 )); then die "Invalid VMID '$VMID'"; fi
    if vm_exists "$VMID"; then die "VMID $VMID already exists."; fi
    if ! is_uint "$CORES" || (( CORES < 1 )); then die "Invalid cores '$CORES'"; fi
    if ! is_uint "$MEMORY" || (( MEMORY < 512 )); then die "Invalid memory '$MEMORY' (MB, minimum 512)"; fi
    if ! is_uint "$DISK_GB" || (( DISK_GB < 8 )); then die "Invalid disk size '$DISK_GB' (GB, minimum 8)"; fi
    [[ -d "/sys/class/net/$BRIDGE" ]] || die "Bridge '$BRIDGE' does not exist on this host."
    if [[ -n "$VLAN" ]]; then if ! is_uint "$VLAN" || (( VLAN < 1 || VLAN > 4094 )); then die "Invalid VLAN '$VLAN'"; fi; fi
    [[ -e "/usr/share/zoneinfo/$TIMEZONE" ]] || die "Unknown timezone '$TIMEZONE'"
    [[ "$FPP_BRANCH" =~ ^[A-Za-z0-9._/-]+$ ]] || die "Invalid FPP branch '$FPP_BRANCH'"
    if [[ "$IP_MODE" == "static" ]]; then
        is_cidr "$STATIC_IP" || die "Static IP must be in CIDR form, e.g. 192.168.1.50/24 (got '$STATIC_IP')"
        is_ipv4 "$GATEWAY" || die "Static IP needs a gateway (--gateway); got '$GATEWAY'"
        if [[ -n "$DNS" ]]; then is_ipv4 "$DNS" || die "Invalid DNS server '$DNS'"; fi
    fi
    if [[ -n "$SSH_KEY_FILE" && ! -r "$SSH_KEY_FILE" ]]; then die "Cannot read SSH key file '$SSH_KEY_FILE'"; fi
    storage_has_content "$STORAGE" images || die "Storage '$STORAGE' is not active or cannot hold VM disks."
}

# -------------------------------------------------------------- image -------
download_image() {
    mkdir -p "$IMAGE_DIR"
    local img="$IMAGE_DIR/$IMAGE_FILE" sums="$IMAGE_DIR/${IMAGE_FILE}.SHA512SUMS" want
    info "Fetching Debian 13 checksums..."
    curl -fsSL --retry 3 -o "$sums" "$SUMS_URL" || die "Could not download $SUMS_URL"
    want="$(awk -v f="$IMAGE_FILE" '$2==f {print $1}' "$sums")"
    [[ -n "$want" ]] || die "Checksum for $IMAGE_FILE not found in SHA512SUMS."

    if [[ -f "$img" ]] && [[ "$(sha512sum "$img" | awk '{print $1}')" == "$want" ]]; then
        ok "Using cached image $img (checksum OK)"
        return 0
    fi
    info "Downloading $IMAGE_URL ..."
    curl -fL --retry 3 --progress-bar -o "$img.part" "$IMAGE_URL" || die "Image download failed."
    if [[ "$(sha512sum "$img.part" | awk '{print $1}')" != "$want" ]]; then
        rm -f "$img.part"
        die "Checksum mismatch for downloaded image."
    fi
    mv -f "$img.part" "$img"
    ok "Downloaded and verified $img"
}

# ------------------------------------------------------------- summary ------
print_summary() {
    echo
    printf '%s==== FPP Master VM - planned configuration ====%s\n' "$C_BOLD" "$C_RESET"
    printf '  VM ID / name     : %s / %s\n' "$VMID" "$VM_NAME"
    printf '  Disk storage     : %s (%s GB)\n' "$STORAGE" "$DISK_GB"
    printf '  Snippet storage  : %s\n' "$SNIPPET_STORAGE"
    printf '  CPU / RAM        : %s cores (host) / %s MB\n' "$CORES" "$MEMORY"
    if [[ -n "$VLAN" ]]; then printf '  Network          : %s (VLAN %s)\n' "$BRIDGE" "$VLAN"; else printf '  Network          : %s\n' "$BRIDGE"; fi
    if [[ "$IP_MODE" == "static" ]]; then
        printf '  IP               : static %s, gw %s%s\n' "$STATIC_IP" "$GATEWAY" "${DNS:+, dns $DNS}"
    else
        printf '  IP               : DHCP\n'
    fi
    printf '  Timezone         : %s\n' "$TIMEZONE"
    printf '  FPP branch       : %s\n' "$FPP_BRANCH"
    if [[ ${#USB_SELECTED[@]} -gt 0 ]]; then
        printf '  USB passthrough  : %s\n' "${USB_SELECTED[*]}"
    else
        printf '  USB passthrough  : none (attach later: %s --attach-usb %s)\n' "$RUN_CMD_ARGS" "$VMID"
    fi
    if [[ -n "$CI_PASSWORD" ]]; then printf '  debian password  : (set)\n'; else printf '  debian password  : not set (log in as fpp / falcon instead)\n'; fi
    echo
}

get_guest_ip() {
    qm guest cmd "$1" network-get-interfaces 2>/dev/null \
        | grep -oE '"ip-address"[[:space:]]*:[[:space:]]*"[0-9.]+"' \
        | grep -oE '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' \
        | grep -vE '^(127\.|169\.254\.)' | head -n1 || true
}

# ---------------------------------------------------------------- main ------
main() {
    preflight

    if [[ -n "$ATTACH_MODE_VMID" ]]; then
        attach_usb_mode "$ATTACH_MODE_VMID"
        exit 0
    fi

    echo
    printf '%sFalcon Player (FPP) master - Proxmox VE VM setup%s\n' "$C_BOLD" "$C_RESET"
    echo "Debian 13 (Trixie) generic cloud image + FPP ${FPP_BRANCH}, installed automatically on first boot."
    echo

    local nextid
    nextid="$(pvesh get /cluster/nextid 2>/dev/null | tr -dc '0-9')"
    [[ -n "$VMID" ]] || VMID="$nextid"
    [[ -n "$VMID" ]] || die "Could not determine the next free VMID; pass --vmid."
    ask VMID "VM ID" "$VMID"
    while vm_exists "$VMID"; do
        warn "VMID $VMID already exists."
        [[ "$INTERACTIVE" == "1" ]] || die "VMID $VMID already exists."
        ask VMID "VM ID" "$(pvesh get /cluster/nextid | tr -dc '0-9')"
    done

    ask VM_NAME "VM name / hostname" "$VM_NAME"

    local img_stores
    img_stores="$(storage_list images || true)"
    [[ -n "$img_stores" ]] || die "No active storage can hold VM disk images."
    if [[ -z "$STORAGE" ]]; then
        if grep -qx local-lvm <<<"$img_stores"; then STORAGE="local-lvm"; else STORAGE="$(head -n1 <<<"$img_stores")"; fi
    fi
    [[ "$INTERACTIVE" == "1" ]] && info "Storages that can hold VM disks: $(tr '\n' ' ' <<<"$img_stores")"
    ask STORAGE "Storage for VM disk" "$STORAGE"

    [[ "$INTERACTIVE" == "1" ]] && info "Bridges on this host: $(find /sys/class/net -maxdepth 1 -name 'vmbr*' -printf '%f ' 2>/dev/null)"
    ask BRIDGE "Network bridge" "$BRIDGE"
    ask VLAN "VLAN tag (blank = none)" "$VLAN"

    if [[ "$INTERACTIVE" == "1" && "$IP_MODE" == "dhcp" && -z "$STATIC_IP" ]]; then
        local ipchoice
        echo "  IP: a static IP (or a DHCP reservation) is recommended for an FPP Master so remotes always find it."
        ask ipchoice "Use DHCP or static IP? (dhcp/static)" "dhcp"
        if [[ "${ipchoice,,}" == static* ]]; then
            IP_MODE="static"
            while ! is_cidr "$STATIC_IP"; do ask STATIC_IP "Static IP with CIDR (e.g. 192.168.1.50/24)" ""; done
            while ! is_ipv4 "$GATEWAY"; do ask GATEWAY "Gateway" ""; done
            ask DNS "DNS server (blank = Proxmox host DNS)" ""
        fi
    fi

    ask CORES "CPU cores" "$CORES"
    ask MEMORY "RAM (MB)" "$MEMORY"
    ask DISK_GB "Disk size (GB)" "$DISK_GB"
    ask TIMEZONE "Timezone" "$TIMEZONE"
    ask FPP_BRANCH "FPP branch" "$FPP_BRANCH"

    choose_usb

    if [[ "$INTERACTIVE" == "1" && -z "$CI_PASSWORD" ]]; then
        echo
        echo "  Optional: password for the 'debian' user (console/SSH login for troubleshooting)."
        echo "  FPP itself is managed from its web UI; its shell user is fpp (password: falcon)."
        ask_secret CI_PASSWORD "Password for 'debian' (Enter = none)"
    fi

    ensure_snippet_storage
    validate_inputs

    print_summary
    if [[ "$INTERACTIVE" == "1" ]]; then
        yesno "Create this VM now?" "y" || die "Cancelled by user."
    fi

    download_image

    info "Creating VM $VMID ($VM_NAME)..."
    local net0="virtio,bridge=${BRIDGE}"
    [[ -n "$VLAN" ]] && net0+=",tag=${VLAN}"
    qm create "$VMID" \
        --name "$VM_NAME" \
        --ostype l26 \
        --machine q35 \
        --cpu host \
        --cores "$CORES" \
        --memory "$MEMORY" \
        --net0 "$net0" \
        --scsihw virtio-scsi-single \
        --agent enabled=1 \
        --serial0 socket \
        --vga serial0 \
        --onboot 1 >/dev/null
    ok "VM created."

    info "Importing Debian disk into $STORAGE..."
    qm disk import "$VMID" "$IMAGE_DIR/$IMAGE_FILE" "$STORAGE" >/dev/null
    local unused
    unused="$(qm config "$VMID" | sed -nE 's/^unused0: *([^,]+).*/\1/p')"
    [[ -n "$unused" ]] || die "Imported disk not found as unused0 on VM $VMID."
    qm set "$VMID" --scsi0 "${unused},discard=on" >/dev/null
    qm set "$VMID" --boot order=scsi0 >/dev/null
    qm disk resize "$VMID" scsi0 "${DISK_GB}G" >/dev/null
    ok "Disk imported and resized to ${DISK_GB}G."

    info "Adding cloud-init drive and network config..."
    qm set "$VMID" --ide2 "${STORAGE}:cloudinit" >/dev/null
    if [[ "$IP_MODE" == "static" ]]; then
        qm set "$VMID" --ipconfig0 "ip=${STATIC_IP},gw=${GATEWAY}" >/dev/null
    else
        qm set "$VMID" --ipconfig0 "ip=dhcp" >/dev/null
    fi
    [[ -n "$DNS" ]] && qm set "$VMID" --nameserver "$DNS" >/dev/null

    local sdir snippet
    sdir="$(snippet_dir_for "$SNIPPET_STORAGE")" || die "Could not resolve snippets directory for storage '$SNIPPET_STORAGE'."
    mkdir -p "$sdir"
    snippet="$sdir/fpp-master-${VMID}.yaml"
    write_cloudinit_yaml "$snippet"
    qm set "$VMID" --cicustom "user=${SNIPPET_STORAGE}:snippets/fpp-master-${VMID}.yaml" >/dev/null
    ok "Cloud-init user-data written to $snippet"

    qm set "$VMID" --description "Falcon Player (FPP ${FPP_BRANCH}) master on Debian 13. Created by ${SCRIPT_NAME} v${VERSION}. Install log in guest: /var/log/fpp-install.log" >/dev/null || true

    if [[ ${#USB_SELECTED[@]} -gt 0 ]]; then
        attach_usb_ids "$VMID" "${USB_SELECTED[@]}"
    fi

    if [[ "$START_VM" == "1" ]]; then
        info "Starting VM $VMID..."
        qm start "$VMID" >/dev/null
        ok "VM started."
    fi

    local ip="" i
    if [[ "$START_VM" == "1" ]]; then
        info "Waiting for the guest agent to report an IP address (up to ~3 minutes)..."
        for ((i = 1; i <= 36; i++)); do
            ip="$(get_guest_ip "$VMID")"
            [[ -n "$ip" ]] && break
            sleep 5
        done
    fi

    echo
    printf '%s==================== Done ====================%s\n' "$C_BOLD" "$C_RESET"
    echo "VM ${VMID} (${VM_NAME}) has been created."
    if [[ -n "$ip" ]]; then
        ok "Guest IP address: ${ip}"
    elif [[ "$IP_MODE" == "static" ]]; then
        info "Configured static IP: ${STATIC_IP%/*}"
    else
        info "IP not reported yet. Check the VM's Summary tab in Proxmox or your DHCP leases,"
        info "or run: qm guest cmd ${VMID} network-get-interfaces"
    fi
    cat <<EOF

What happens next (first boot):
  1. cloud-init sets the hostname/timezone and installs qemu-guest-agent and tools.
  2. FPP ${FPP_BRANCH} is downloaded, compiled and installed. Allow roughly
     10-30 minutes depending on CPU and internet speed.
  3. The VM reboots by itself when the install finishes, then FPP starts.

Watch progress from the Proxmox console (VM > Console), or run:  qm terminal ${VMID}
(serial console; press Enter, exit with Ctrl+O). Inside the VM:
  sudo tail -f /var/log/fpp-install.log

Then open the FPP web UI:  http://<VM-IP>/
  - Master mode: FPP defaults to Player. Check the "FPP Mode" drop-up at the
    bottom of every FPP page says Player, then open Status/Control > MultiSync
    and tick "Send MultiSync Packets" so it drives your remotes.
  - Pick the USB sound card: gear menu (top right) > FPP Settings > Audio/Video
    > Audio Output Device, then reboot FPP when prompted.
EOF
    if [[ ${#USB_SELECTED[@]} -eq 0 ]]; then
        cat <<EOF

USB audio not attached yet. When the USB sound card is plugged into the Proxmox host:
  ${RUN_CMD_ARGS} --attach-usb ${VMID}
EOF
    fi
    echo
}

main "$@"
