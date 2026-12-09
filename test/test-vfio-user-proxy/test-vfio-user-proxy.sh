#!/bin/bash
#
# Test for samples/vfio-user-proxy.c: passes an emulated ne2k_pci
# NIC through the proxy into a nested VM. The Host sends "hello" over the NIC,
# the nested VM appends " world" and sends it back. The test passes if the Host
# receives "hello world" back.
#
# Usage: test/test-vfio-user-proxy/test-vfio-user-proxy.sh [--keep]
#
# The VM and image are removed when the test exits. Pass --keep to keep
# them, e.g. for debugging.
#
set -euo pipefail
NAME=test-vfio-user-proxy-vm
IMAGE=localhost/$NAME:latest
DIR=$(dirname "$(realpath "$0")")
REPO_DIR=$(realpath "$DIR/../..")
NE2K_DEVID=10ec:8029
SUBNET=10.0.3.0/24
IP=10.0.3.2
PORT=4321
# Seconds to wait for the VM to shut down before failing.
TIMEOUT=60

KEEP=
case ${1:-} in
    -k|--keep) KEEP=1; shift ;;
    '') ;;
    *)
        echo "usage: $0 [--keep]" >&2
        exit 1
        ;;
esac

# Make temp directory.
TEMP_DIR=$(mktemp -d)
NETCAT_PID=
cleanup() {
    [[ -n "$NETCAT_PID" ]] && kill -9 "$NETCAT_PID" 2>/dev/null || true
    rm -rf "$TEMP_DIR"
    if [[ -z "$KEEP" ]]; then
        bcvk libvirt rm -f "$NAME" 2>/dev/null || true
        podman rmi "$IMAGE" 2>/dev/null || true
    fi
}
trap cleanup EXIT

cat > "$TEMP_DIR/hello-world.sh" <<EOF
#!/bin/sh
echo hello
head -n 1 > $TEMP_DIR/hello-world.txt
EOF
chmod +x "$TEMP_DIR/hello-world.sh"

# Start the listening script.
nc -l $PORT -c $TEMP_DIR/hello-world.sh &
NETCAT_PID=$!

# Build the image on the host
podman build -t "$IMAGE" -f "$DIR/Containerfile" \
    --ignorefile "$DIR/.containerignore" "$REPO_DIR"

# Boot the image as a VM managed by libvirt, with the kernel parameters
# needed for vfio and to keep the VM from claiming the ne2k card.
bcvk libvirt run --filesystem btrfs --name "$NAME" --replace --detach \
    --karg=intel_iommu=on \
    --karg=iommu=pt \
    --karg=modprobe.blacklist=ne2k_pci \
    "$IMAGE"

# Stop the VM so the NIC can be added. bcvk returns before the
# domain has fully shut down, so wait for virsh to report it as shut off.
echo "waiting for ssh to be ready"
bcvk libvirt ssh "$NAME" -- true
bcvk libvirt stop "$NAME"
for ((i = 0; i < TIMEOUT; i++)); do
    [[ $(virsh domstate "$NAME" 2>/dev/null) == "shut off" ]] && break
    sleep 1
done
if [[ $(virsh domstate "$NAME" 2>/dev/null) == "shut off" ]]; then
    echo "Nested VM shut down"
else
    echo "Nested VM did not shut down after $TIMEOUT seconds" >&2
    exit 1
fi

# Put the emulated ne2k_pci NIC behind an IOMMU so vfio-pci can bind it
# inside the VM. Keep the existing virtio NIC so SSH still works. The NIC
# is added via qemu-commandline rather than --network because its user
# network needs a subnet of its own: bcvk's SSH nic uses the slirp default
# (10.0.2.0/24) too, and with both of the nested VM's NICs on the same
# subnet its replies to inbound SSH connections leave through the wrong
# NIC, so SSH stops answering once the nested VM's ne2k driver loads. The
# explicit PCI address is needed because libvirt does not reserve slots
# for qemu-commandline devices.
virt-xml "$NAME" --add-device --iommu model=intel
virt-xml "$NAME" --edit --qemu-commandline="-netdev \"user,id=ne2knet,net=$SUBNET,host=$IP\""
virt-xml "$NAME" --edit --qemu-commandline="-device ne2k_pci,netdev=ne2knet,bus=pcie.0,addr=0x10"

# Start the VM
bcvk libvirt start "$NAME"

# Run the entrypoint script inside the VM.
STATUS=0
echo "/usr/local/bin/entrypoint.sh $NE2K_DEVID $IP $PORT" |
    bcvk libvirt ssh "$NAME" || STATUS=$?
if (( STATUS != 0 )); then
    echo "FAIL: entrypoint exited with status $STATUS"
    exit 1
fi

# The nested VM should have replied "hello world" over the pci card.
if grep -qx "hello world" "$TEMP_DIR/hello-world.txt" 2>/dev/null; then
    echo "PASS: got \"hello world\" over the network"
else
    echo "FAIL: expected \"hello world\" got: $(cat "$TEMP_DIR/hello-world.txt" 2>/dev/null || echo "(no file)")"
    exit 1
fi
