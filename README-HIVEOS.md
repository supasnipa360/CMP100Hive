# CMP100-210 Tensor unlock — HiveOS port

**v1.0.0** · GPL-2.0-only core (optional PolyForm-NC HBM component — see `NOTICE`) ·
verified end-to-end on a production 8× CMP100-210 HiveOS rig

Port of the proven [Brazzo978/CmpUnlocker-100-210](https://github.com/Brazzo978/CmpUnlocker-100-210)
Tensor unlock (GV100, `10de:1d84`) to bare-metal HiveOS rigs running the
proprietary NVIDIA driver. GPL-2.0-only, same as upstream.

**What it does:** volatile write `BAR0[0x00409664] = 0x00000888` (Tensor
issue-rate unlock, `0x999` → `0x888`). No VBIOS, eFuse, or on-disk firmware
modification survives the run — stock firmware is restored and re-verified
every time; a systemd unit reapplies the volatile change after each reboot.

## Why a port was needed (offline audit findings)

Established during this port, with evidence:

1. **The exploit only fires through Nouveau's ACR boot path.** The signed
   GV100 ACR parser consumes a host-controlled dependency-map count; the
   upstream kprobe module (`src/gv100_nouveau_acr_hook.c`) hooks Nouveau
   symbols (`nvkm_falcon_pio_wr`, `gp108_acr_hsfw_load_bld`,
   `gm200_flcn_fw_boot`) to widen the SEC2 load descriptor to `0x5d00` so
   the signed parser reaches the controlled payload tail.
2. **The proprietary driver never reads `/lib/firmware/nvidia/gv100/`.**
   Verified against the official `NVIDIA-Linux-x86_64-550.163.01.run`:
   its `.manifest` installs only `gsp_tu10x.bin`/`gsp_ga10x.bin` as
   firmware, and `kernel/nvidia/nv-kernel.o_binary` contains no `gv100`,
   `ucode_load`, or plaintext ACR image strings. Swapping the GV100
   firmware files and rebooting the proprietary driver alone therefore
   **cannot** trigger the exploit — Nouveau must boot the ACR chain.
3. **The payload chain is fully reproducible offline.** The three stock
   files in linux-firmware (`nvidia/gv100/acr/bl.bin`,
   `acr/ucode_load.bin`, `gr/fecs_sig.bin`) hash-match the pinned
   baseline exactly, and `tools/build_payloads.py` reproduces all five
   custom payload hashes from the upstream manifest byte-for-byte.

Consequence for HiveOS: the port keeps the upstream flow intact (Nouveau
boots the patched ACR chain per GPU, then hands the GPU back to the
proprietary driver) and adds what HiveOS actually lacks: miner workload
handling, nouveau availability checks, hash-pinned firmware fetch, and a
status command.

## Requirements (checked by the installer)

- HiveOS with the proprietary NVIDIA driver bound to the CMP100-210 GPUs
- Kernel headers for `$(uname -r)` + gcc + make + python3
- `nouveau.ko` loadable for the running kernel
  (`modinfo nouveau`; if missing try `apt-get install linux-modules-extra-$(uname -r)`
  or the hiveos-matched module package)
- `CONFIG_KPROBES=y` in the hiveos kernel
- Secure Boot disabled (the hook module is unsigned)
- Driver/firmware baseline: the pinned GV100 firmware hashes below
  (the installer fetches them from linux-firmware if absent and refuses
  mismatches)

| File | SHA-256 |
|---|---|
| `gr/fecs_sig.bin` | `8b636da582662995aa5ed3b8f530299a8aca801934657c85e6a031fb8fd1eab1` |
| `acr/bl.bin` | `01326cc997716bebb0eab9fe1f463fffa0ee586079e4ca0e5bb096ab6fcfedab` |
| `acr/ucode_load.bin` | `b349f0355548716770531eb9082544bb84de059f17bbf3952fb09dd27d8673d4` |

## Install

```bash
sudo apt update
sudo apt install -y build-essential linux-headers-$(uname -r) python3 busybox kmod curl
# ensure nouveau exists for this kernel (see Requirements)
cd cmp100-hiveos-unlock
sudo ./install-hiveos.sh
```

## Use

```bash
# read-only pre-flight — run this FIRST on any new rig. Safe while mining.
sudo cmp100-tensor-unlock-hiveos doctor

# read-only check (safe while mining)
sudo cmp100-tensor-unlock-hiveos status
sudo python3 tools/tensor-status.py

# one-shot unlock (stops the miner unit, ~seconds per GPU, then miner restarts
# via hive-agent or manually)
sudo systemctl start cmp100-tensor-unlock-hiveos.service
sudo journalctl -u cmp100-tensor-unlock-hiveos.service -b --no-pager

# boot automation, only after a manual PASS
sudo systemctl enable cmp100-tensor-unlock-hiveos.service
```

`doctor` verifies, without touching anything: CMP100-210 GPU presence,
Tensor register state per GPU, devmem tooling, kernel headers,
`CONFIG_KPROBES`, nouveau module presence **and that it exports the three
hooked symbols** (`nvkm_falcon_pio_wr`, `gp108_acr_hsfw_load_bld`,
`gm200_flcn_fw_boot`), Secure Boot state, installed payload/hook hashes
against the manifest, and the HiveOS miner CLI. Any `FAIL` means the
unlock cannot work on that machine — fix it or don't run it. Exit code
non-zero on any FAIL.

Success criteria in the journal (same as upstream): per GPU a
`BOOT_RETURN ... function_rc=0 ... tensor_409664=0x00000888` line, a
completed NVIDIA handoff (`nvidia-smi` lists the card), and a final `PASS`.

`status` prints `tensor_409664=0x00000888 (UNLOCKED)` per card.

## HiveOS specifics

- The unlock service orders `After=nvidia-persistenced` and
  `Before=miner.service`, so the Tensor write lands before the miner
  opens the GPUs. If your HiveOS build starts miners through a different
  unit, add it to `CMP100_STOP_SERVICES` in `/etc/default/cmp100-unlocker`.
- HiveOS blacklists nouveau in `/etc/modprobe.d`; the script's explicit
  `modprobe nouveau` (with `--ignore-install` fallback) bypasses that
  without editing the blacklist files.
- The unlock is volatile: a reboot or GPU reset restores `0x999`; the
  enabled service reapplies it at boot.
- Multi-GPU rigs: GPUs are processed one at a time; each must pass
  `function_rc=0` before the next is touched. Any failure restores stock
  firmware and rebinds NVIDIA (fail-closed).

## Recovery

- Failed run: the script's trap restores stock firmware, removes the hook,
  and rebinds NVIDIA. If a GPU is wedged, reboot the rig (volatile state
  means no permanent damage is expected).
- Disable boot automation: `sudo systemctl disable cmp100-tensor-unlock-hiveos.service`.
- Full removal: remove `/usr/lib/cmp100-unlocker`,
  `/var/lib/cmp100-unlocker`, `/usr/local/sbin/cmp100-tensor-unlock-hiveos`,
  and the unit file.

## Optional: HBM memory-clock switch (⚠ currently recommended OFF)

The unlock script supports an opt-in HBM memory-clock raise after the
Tensor unlock (GPUs idle, before the miner restarts), using
`hbm_mclk_switch.py` from [duggasco/CMP100-210](https://github.com/duggasco/CMP100-210):

> **⚠ WARNING — proven harmful on a production 8-GPU rig.** With
> `CMP100_MEM_NDIV=65` enabled, the switch repeatedly failed its own
> "complete cleanly" check and progressively **killed GPUs**: the HBM PLL
> was left in a state where the NVIDIA driver could not initialize them
> (`RmInitAdapter failed`, GPU absent from `nvidia-smi`, `nvidia-smi`
> hangs while querying them). The damage is volatile — a reboot with the
> switch disabled fully recovers every card — but until the upstream
> "did not complete cleanly" issue is understood, **leave this feature
> disabled**. The Tensor unlock does not need it and is unaffected.
>
> If your GPUs vanish from `nvidia-smi` after enabling it: comment out
> `CMP100_MEM_NDIV` in `/etc/default/cmp100-unlocker`, reboot, and they
> will return. Note the unlock service reads this file at service start —
> edit it before boot, not while the unlock is mid-run.

```bash
# /etc/default/cmp100-unlocker  (EXPERIMENTAL — keep commented unless you know why)
# CMP100_MEM_NDIV=65    # 877.5 MHz = stock Tesla V100 value for this die
```

- **One switch per GPU per boot** — the tool refuses repeats (CFG pristine
  check); re-runs are logged and non-fatal.
- NDIV 65 is a *restore* to stock V100 speed, not an overclock. Anything
  beyond needs `CMP100_MEM_ALLOW_OVERCLOCK=1` and is at your own risk.
- A memory-clock change can corrupt **silently**: validate with a real
  memtest (e.g. upstream `tools/bench/gv100_memtest.cu`) before trusting
  hashrate/ML results. Volatile — any reset restores 810 MHz.
- Leave `CMP100_MEM_NDIV` unset/commented to skip entirely (default).

## Licensing

- Unlock core (installer, hook module, unlock script, payload builder):
  **GPL-2.0-only**, same as upstream CmpUnlocker-100-210.
- `tools/hbm_mclk_switch.py` (and the mem-switch feature it enables):
  **PolyForm Noncommercial 1.0.0** (duggasco). It is kept as a separate
  file with its own SPDX header; if you cannot comply with
  noncommercial terms, do not set `CMP100_MEM_NDIV` and remove the file —
  the Tensor unlock is unaffected.

## Verification status (honest)

- `doctor` subcommand: **tested live** on a non-target machine (CachyOS
  desktop) and on a production 8× CMP100-210 rig (HiveOS 6.6.0-hiveos)
  — PASS 0 fail.
- Payload reproduction, stock hash match, module source compilation, and
  script syntax: **verified offline** during this port.
- End-to-end Tensor unlock on HiveOS: **VERIFIED** on a production
  8× CMP100-210 rig: all 8 GPUs `tensor_409664=0x00000888`,
  `function_rc=0` per GPU, NVIDIA handoff clean, service enabled at
  boot, miner restarted.
- HBM mem-switch: **PROVEN HARMFUL on the reference rig** — boot-time
  switches failed "complete cleanly" on every attempt and progressively
  killed GPUs (2/8 dead with `RmInitAdapter failed` within two boots).
  Recovery confirmed: disable `CMP100_MEM_NDIV`, reboot, all 8 return
  and mine at 100%. Do not enable this feature on production rigs.
- Tensor unlock only. Gen2 PCIe automation from upstream is a separate
  opt-in (see upstream `docs/PCIE-AUTOMATION.md`) and is not part of this
  port. Gen3 remains blocked by the XVE capability gate upstream.

## Layout

```
install-hiveos.sh                     installer (checks + symbol pre-flight + payload build)
scripts/cmp100-tensor-unlock-hiveos   doctor / status / unlock commands
src/gv100_nouveau_acr_hook.c          kprobe hook (upstream, unmodified)
src/Makefile                          module build
systemd/cmp100-tensor-unlock-hiveos.service
tools/build_payloads.py               payload builder (upstream, unmodified)
tools/tensor-status.py                read-only BAR0 status via sysfs
tools/hbm_mclk_switch.py              HBM mem-clock tool (duggasco, PolyForm NC, hash-pinned)
```
