#!/bin/bash
set -euo pipefail

NESTED_VM=nested
NESTED_IMAGE=quay.io/fedora/fedora-bootc:45
# Seconds to wait for the VM to shut down before failing.
TIMEOUT=60

USAGE="usage: entrypoint.sh DEVID IP PORT"
# Vendor:device ID of the PCI card, e.g. 10ec:8029
DEVID=${1:?$USAGE}
# Address the nested VM connects to over the PCI card, e.g. 10.0.2.100 1234
IP=${2:?$USAGE}
PORT=${3:?$USAGE}
BDF=$(lspci -D -d "$DEVID" | head -1 | awk '{print $1}')

echo "NE2K device $DEVID found at $BDF"

modprobe vfio
modprobe vfio-pci
modprobe vfio_iommu_type1
# Allow vfio on hardware that lacks hardware interrupt remapping support
echo 1 > /sys/module/vfio_iommu_type1/parameters/allow_unsafe_interrupts

echo vfio-pci > "/sys/bus/pci/devices/$BDF/driver_override"
echo "$BDF" > /sys/bus/pci/drivers_probe

# Make temp directory
TEMP_DIR=$(mktemp -d)
cleanup() {
    bcvk libvirt rm -f "$NESTED_VM" 2>/dev/null || true
    kill "$PROXY_PID" 2>/dev/null || true
    rm -rf "$TEMP_DIR"
}
trap cleanup EXIT

vfio-user-proxy -v "$TEMP_DIR/proxy.sock" "$BDF" &
PROXY_PID=$!

# The nested VM's QEMU runs as the unprivileged 'qemu' user under the
# system libvirt, while this proxy runs as root over SSH. QEMU needs to
# traverse the directory mktemp -d created (0700) to reach the socket, and
# connect(2) to a unix socket needs write permission on the socket itself.
chmod 711 "$TEMP_DIR"
until [ -S "$TEMP_DIR/proxy.sock" ]; do
    sleep 1
done
chmod 777 "$TEMP_DIR/proxy.sock"

# Pull and boot the nested VM.
podman pull "$NESTED_IMAGE"
bcvk libvirt run --filesystem btrfs --name "$NESTED_VM" --replace --detach \
    "$NESTED_IMAGE"


# Stop the VM so vfiouser device can be added. bcvk returns before the
# domain has fully shut down, so wait for virsh to report it as shut off.
echo "waiting for ssh to be ready"
bcvk libvirt ssh "$NESTED_VM" -- true
bcvk libvirt stop "$NESTED_VM"
for ((i = 0; i < TIMEOUT; i++)); do
    [[ $(virsh domstate "$NESTED_VM" 2>/dev/null) == "shut off" ]] && break
    sleep 1
done
if [[ $(virsh domstate "$NESTED_VM" 2>/dev/null) == "shut off" ]]; then
    echo "Nested VM shut down"
else
    echo "Nested VM did not shut down after $TIMEOUT seconds" >&2
    exit 1
fi

# Add the proxy's ne2k card to the nested VM as a vfio-user device.
QEMU_DEVICE='-device {\"driver\":\"vfio-user-pci\",\"socket\":{\"type\":\"unix\",\"path\":\"'"$TEMP_DIR"'/proxy.sock\"}}'
virt-xml "$NESTED_VM" --edit --qemu-commandline="$QEMU_DEVICE"

bcvk libvirt start "$NESTED_VM"

echo bash -c \''exec 3<>/dev/tcp/'"$IP/$PORT"'
    read -r line <&3
    echo "received: $line"
    echo "$line world" >&3
    echo "sent: $line world"
'\' | bcvk libvirt ssh "$NESTED_VM"
