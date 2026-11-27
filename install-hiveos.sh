#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
#
# HiveOS installer for the CMP100-210 Tensor unlock port.
# Lays out the same /usr/lib/cmp100-unlocker + /var/lib/cmp100-unlocker
# structure as the upstream CmpUnlocker-100-210 install.sh, plus HiveOS
# prerequisites: GV100 nouveau firmware fetch (hash-pinned), nouveau module
# availability check, and kprobe capability check.
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
STATE_DIR=/var/lib/cmp100-unlocker
LIB_DIR=/usr/lib/cmp100-unlocker
FW_DIR=/lib/firmware/nvidia/gv100
FW_FECS=$FW_DIR/gr/fecs_sig.bin
FW_BL=$FW_DIR/acr/bl.bin
FW_UCODE=$FW_DIR/acr/ucode_load.bin
TMPDIR_CMP=$(mktemp -d)

# Pinned baseline (matches tools/build_payloads.py and the upstream README).
PIN_FECS_SHA=8b636da582662995aa5ed3b8f530299a8aca801934657c85e6a031fb8fd1eab1
PIN_BL_SHA=01326cc997716bebb0eab9fe1f463fffa0ee586079e4ca0e5bb096ab6fcfedab
PIN_UCODE_SHA=b349f0355548716770531eb9082544bb84de059f17bbf3952fb09dd27d8673d4
LFW_BASE="https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git/plain/nvidia/gv100"

cleanup() { rm -rf -- "$TMPDIR_CMP"; }
trap cleanup EXIT

die() { echo "ERROR: $*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die 'Run install-hiveos.sh as root (sudo).'
for command in python3 make gcc sha256sum install systemctl modprobe insmod; do
    command -v "$command" >/dev/null || die "Missing command: $command"
done
[[ -d /lib/modules/$(uname -r)/build ]] || die "Missing kernel headers for $(uname -r). On HiveOS: apt install linux-headers-\$(uname -r) (or the hiveos-matched headers package)."

# The hook module needs kprobes/kretprobes in the hiveos kernel.
KCFG=""
for c in "/boot/config-$(uname -r)" "/lib/modules/$(uname -r)/config" "/proc/config.gz"; do
    [[ -e $c ]] && KCFG=$c && break
done
if [[ -n $KCFG ]]; then
    read_cfg() { if [[ $KCFG == *.gz ]]; then zcat "$KCFG"; else cat "$KCFG"; fi; }
    grep -q '^CONFIG_KPROBES=y' <(read_cfg) || die "CONFIG_KPROBES is not enabled in $(uname -r); the kprobe hook cannot work."
else
    echo 'WARN: kernel config not found; cannot verify CONFIG_KPROBES.' >&2
fi

# Nouveau must be loadable: it is the only driver that consumes
# /lib/firmware/nvidia/gv100/* and boots the ACR chain the exploit rides on.
if ! modinfo nouveau >/dev/null 2>&1; then
    echo "nouveau module not found for $(uname -r)."
    echo "Try: apt-get install -y linux-modules-extra-\$(uname -r)  (Ubuntu-style kernels)"
    echo "or the hiveos-matched module package providing drivers/gpu/drm/nouveau/nouveau.ko"
    die "nouveau is required for the ACR unlock path."
fi

# Pre-flight: the hook kprobes these Nouveau symbols by name. Verify the
# running kernel's nouveau actually exports them BEFORE building anything,
# so an unsupported kernel/nouveau version fails here with a clear message
# instead of at kprobe registration time during the unlock.
HOOKED_SYMBOLS="nvkm_falcon_pio_wr gp108_acr_hsfw_load_bld gm200_flcn_fw_boot"
NOUVEAU_LOADED_BY_US=0
if ! grep -qw nvkm_falcon_pio_wr /proc/kallsyms 2>/dev/null; then
    # Loading nouveau while NVIDIA owns the GPUs is harmless (no rebind);
    # it only registers the PCI driver so kallsyms exposes its symbols.
    if modprobe nouveau modeset=1 >/dev/null 2>&1; then
        NOUVEAU_LOADED_BY_US=1
    fi
fi
MISSING_SYMS=()
for sym in $HOOKED_SYMBOLS; do
    grep -qw "$sym" /proc/kallsyms 2>/dev/null || MISSING_SYMS+=("$sym")
done
if (( ${#MISSING_SYMS[@]} > 0 )); then
    if [[ $NOUVEAU_LOADED_BY_US == 1 ]]; then rmmod nouveau 2>/dev/null || true; fi
    die "running nouveau does not export hooked symbol(s): ${MISSING_SYMS[*]}. This kernel/nouveau version is unsupported by the ACR hook; do not proceed."
fi
if [[ $NOUVEAU_LOADED_BY_US == 1 ]]; then rmmod nouveau 2>/dev/null || true; fi
echo "Hooked Nouveau symbols present: $HOOKED_SYMBOLS"

# Secure Boot makes unsigned module loads fail; warn only (HiveOS normally has it off).
if [[ -d /sys/firmware/efi ]] && command -v mokutil >/dev/null 2>&1 && mokutil --sb-state 2>/dev/null | grep -qi enabled; then
    echo 'WARN: Secure Boot is enabled. The unsigned hook module will fail to load; disable Secure Boot in firmware.' >&2
fi

# Ensure the hash-pinned GV100 nouveau firmware is present (HiveOS images may
# not ship the nvidia/gv100 subtree). Fail closed on any hash mismatch.
fetch_fw() {
    local rel=$1 expected=$2 dest=$FW_DIR/$1
    if [[ -f $dest ]]; then
        [[ $(sha256sum "$dest" | awk '{print $1}') == "$expected" ]] && return 0
        die "Existing $dest does not match the pinned baseline. Do not bypass; restore stock linux-firmware GV100 files."
    fi
    echo "Fetching $rel from linux-firmware..."
    mkdir -p "$(dirname "$dest")"
    curl -fsSL --retry 3 "$LFW_BASE/$rel" -o "$dest" || die "Failed to fetch $rel"
    [[ $(sha256sum "$dest" | awk '{print $1}') == "$expected" ]] || { rm -f "$dest"; die "Hash mismatch fetching $rel"; }
}
fetch_fw acr/bl.bin "$PIN_BL_SHA"
fetch_fw acr/ucode_load.bin "$PIN_UCODE_SHA"
fetch_fw gr/fecs_sig.bin "$PIN_FECS_SHA"

install -d -m 0755 "$STATE_DIR/stock" "$LIB_DIR/payloads"
if [[ ! -f $STATE_DIR/stock/fecs_sig.bin ]]; then
    install -m 0644 "$FW_FECS" "$STATE_DIR/stock/fecs_sig.bin"
    install -m 0644 "$FW_BL" "$STATE_DIR/stock/bl.bin"
    install -m 0644 "$FW_UCODE" "$STATE_DIR/stock/ucode_load.bin"
fi

python3 "$ROOT/tools/build_payloads.py" \
    --fecs "$STATE_DIR/stock/fecs_sig.bin" \
    --bl "$STATE_DIR/stock/bl.bin" \
    --ucode "$STATE_DIR/stock/ucode_load.bin" \
    --output "$TMPDIR_CMP/payloads"

make -C "$ROOT/src" clean >/dev/null 2>&1 || true
make -C "$ROOT/src"

install -m 0644 "$TMPDIR_CMP/payloads/fecs_sig.candidate-c-504.bin" "$LIB_DIR/payloads/"
install -m 0644 "$TMPDIR_CMP/payloads/bl.load-candidate-c.bin" "$LIB_DIR/payloads/"
install -m 0644 "$TMPDIR_CMP/payloads/ucode_load.tensor-success-lsb-restore.bin" "$LIB_DIR/payloads/"
install -m 0644 "$ROOT/src/gv100_nouveau_acr_hook.ko" "$LIB_DIR/"
install -m 0755 "$ROOT/scripts/cmp100-tensor-unlock-hiveos" /usr/local/sbin/
install -m 0644 "$ROOT/systemd/cmp100-tensor-unlock-hiveos.service" /etc/systemd/system/

# Optional HBM memory-clock switch (duggasco/CMP100-210, PolyForm
# Noncommercial-1.0.0 — separate license from the GPL-2.0 unlock core;
# see README before commercial use). Verified against the pinned hash.
HBM_MCLK_SHA=72f235dbf8e83e8b8710b4c33592888d2040ef9490ab33e4546fb2747dfa4ebf
[[ -f $ROOT/tools/hbm_mclk_switch.py ]] || die "missing tools/hbm_mclk_switch.py"
[[ $(sha256sum "$ROOT/tools/hbm_mclk_switch.py" | awk '{print $1}') == "$HBM_MCLK_SHA" ]] \
    || die "tools/hbm_mclk_switch.py does not match the pinned upstream hash"
install -m 0755 "$ROOT/tools/hbm_mclk_switch.py" "$LIB_DIR/"

cat > "$STATE_DIR/manifest.env" <<EOF
STOCK_FECS_SHA=$(sha256sum "$STATE_DIR/stock/fecs_sig.bin" | awk '{print $1}')
STOCK_BL_SHA=$(sha256sum "$STATE_DIR/stock/bl.bin" | awk '{print $1}')
STOCK_UCODE_SHA=$(sha256sum "$STATE_DIR/stock/ucode_load.bin" | awk '{print $1}')
CUSTOM_FECS_SHA=$(sha256sum "$LIB_DIR/payloads/fecs_sig.candidate-c-504.bin" | awk '{print $1}')
CUSTOM_BL_SHA=$(sha256sum "$LIB_DIR/payloads/bl.load-candidate-c.bin" | awk '{print $1}')
CUSTOM_UCODE_SHA=$(sha256sum "$LIB_DIR/payloads/ucode_load.tensor-success-lsb-restore.bin" | awk '{print $1}')
HOOK_SHA=$(sha256sum "$LIB_DIR/gv100_nouveau_acr_hook.ko" | awk '{print $1}')
EOF
chmod 0600 "$STATE_DIR/manifest.env"

if [[ ! -e /etc/default/cmp100-unlocker ]]; then
    cat > /etc/default/cmp100-unlocker <<'EOF'
# Optional space-separated BDF allow-list. Empty means auto-detect 10de:1d84.
# CMP100_BDFS="0000:01:00.0 0000:02:00.0"

# Workload services stopped before driver handoff. HiveOS default: miner.
CMP100_STOP_SERVICES="miner"

# Optional HBM memory-clock switch (runs after Tensor unlock, GPUs idle).
# NDIV 65 = 877.5 MHz (stock Tesla V100 value for this die; the CMP ships
# at 810 MHz). ONE switch per GPU per boot. Validate with a memtest before
# trusting it. Leave commented out to skip the memory switch entirely.
# CMP100_MEM_NDIV=65
# CMP100_MEM_ALLOW_OVERCLOCK=0
EOF
fi

systemctl daemon-reload

echo
echo 'Install complete. First manual run (stops the miner briefly):'
echo '  sudo cmp100-tensor-unlock-hiveos status'
echo '  sudo systemctl start cmp100-tensor-unlock-hiveos.service'
echo '  sudo journalctl -u cmp100-tensor-unlock-hiveos.service -b --no-pager'
echo
echo 'Enable at boot only after the manual run passes:'
echo '  sudo systemctl enable cmp100-tensor-unlock-hiveos.service'
