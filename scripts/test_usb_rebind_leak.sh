#!/usr/bin/env bash
set -e
set -o pipefail

SCRIPT_DIR=$(realpath "$(dirname "$(realpath "${BASH_SOURCE[0]}")")")

DEVICE_IP="${DEVICE_IP:-}"
DEVICE_USER="${DEVICE_USER:-root}"
REBINDS="${REBINDS:-20}"

source "${SCRIPT_DIR}/common.sh"

show_help() {
    echo "Usage: $0 [options]"
    echo
    echo "Unbinds and binds the USB device controller on the device and fails"
    echo "if the kernel keeps dentries that it cannot free."
    echo
    echo "Options:"
    echo "  -r, --remote <ip>    Device IP address"
    echo "  -u, --user <user>    Remote username (default: ${DEVICE_USER})"
    echo "  -n, --rebinds <n>    Number of rebinds (default: ${REBINDS})"
    echo "  --help               Show this help message"
    echo
}

while [[ $# -gt 0 ]]; do
    case $1 in
        -r|--remote)
            require_arg "$1" "${2:-}"
            DEVICE_IP="$2"
            shift 2
            ;;
        -u|--user)
            require_arg "$1" "${2:-}"
            DEVICE_USER="$2"
            shift 2
            ;;
        -n|--rebinds)
            require_arg "$1" "${2:-}"
            REBINDS="$2"
            shift 2
            ;;
        --help)
            show_help
            exit 0
            ;;
        *)
            msg_err "Unknown option: $1"
            show_help
            exit 1
            ;;
    esac
done

if [ -z "$DEVICE_IP" ]; then
    msg_err "Error: device IP is required (set via -r/--remote or DEVICE_IP)"
    show_help
    exit 1
fi

if ! [[ "$REBINDS" =~ ^[1-9][0-9]*$ ]]; then
    msg_err "Error: the number of rebinds must be a positive integer"
    exit 1
fi

check_ssh "$DEVICE_USER" "$DEVICE_IP"

msg_info ">> Rebinding the USB device controller ${REBINDS} times on ${DEVICE_IP}..."

sshdev sh -s -- "$REBINDS" <<'EOF'
set -e

rebinds=$1
driver=/sys/bus/platform/drivers/dwc3
controller=$(ls /sys/class/udc | head -n 1)

if [ -z "$controller" ]; then
    echo "Error: no USB device controller found"
    exit 1
fi

pinned_dentries() {
    echo 2 > /proc/sys/vm/drop_caches
    set -- $(cat /proc/sys/fs/dentry-state)
    echo $(($1 - $2))
}

gadget_attached() {
    for udc in /sys/kernel/config/usb_gadget/*/UDC; do
        [ -e "$udc" ] && [ -n "$(cat "$udc")" ] && return 0
    done
    return 1
}

wait_for() {
    waited=0
    until "$@"; do
        waited=$((waited + 1))
        if [ "$waited" -gt 120 ]; then
            echo "Error: timed out waiting for: $*"
            exit 1
        fi
        sleep 0.5
    done
}

controller_bound() {
    [ -e "$driver/$controller" ] && [ -e "/sys/class/udc/$controller" ]
}

expect_gadget=false
if gadget_attached; then
    expect_gadget=true
fi

before=$(pinned_dentries)

count=0
while [ "$count" -lt "$rebinds" ]; do
    wait_for controller_bound
    echo "$controller" > "$driver/unbind"
    sleep 0.2
    echo "$controller" > "$driver/bind" 2>/dev/null || true
    wait_for controller_bound
    if [ "$expect_gadget" = true ]; then
        wait_for gadget_attached
    fi
    count=$((count + 1))
done

after=$(pinned_dentries)
growth=$((after - before))

echo "Dentries in use: ${before} before, ${after} after ${rebinds} rebinds (${growth})"

if [ "$growth" -ge "$rebinds" ]; then
    echo "Error: the kernel keeps dentries after a rebind of the USB device controller"
    exit 1
fi
EOF

msg_ok "OK: no dentry leak on USB device controller rebind"
