# AutoFDO and Propeller

Run from the Linux-TkG checkout. Build each pass with `makepkg -si` on Arch or
`./install.sh install` elsewhere, then boot the new kernel. Keep the kernel
sources, toolchain and build settings consistent across passes.

## Requirements

- Linux 6.13+, Clang 17+ for AutoFDO, Clang and LLD 19+ for Propeller.
- `perf` with branch sampling, `sudo` and `readelf`. AMD needs BRS or `amd_lbr_v2` and a libpfm-enabled `perf`.
- LLVM 19+ `llvm-profgen` and `llvm-profdata` for AutoFDO. Propeller needs `generate_propeller_profiles` or `create_llvm_prof`.
- An unstripped `vmlinux` matching the running kernel. Set `VMLINUX` if it is outside `/lib/modules/$(uname -r)/build/vmlinux`.

Run the recorder as your normal user. During recording, run workloads you
actually use. Timed recordings default to 600 seconds. Pass a second argument
to change the duration, for example `./optimization/generate-profile.sh autofdo 300`.

## 1. Train AutoFDO

Set in `customization.cfg`, then build and boot.

```ini
_compiler="llvm"
_lto_mode="thin"
_llvm_autofdo="pass1"
_llvm_propeller="false"
```

```bash
./optimization/generate-profile.sh autofdo
```

## 2. Use AutoFDO and optionally train Propeller

```ini
_llvm_autofdo="pass2"
_llvm_autofdo_profile="~/.config/frogminer/tkg.afdo"
_llvm_propeller="false"
```

For AutoFDO alone, build and boot with these settings. To add Propeller, set
`_llvm_propeller="pass1"` before building. Boot that kernel and record again.

```bash
./optimization/generate-profile.sh propeller
```

## 3. Use both profiles

Keep the AutoFDO Pass 2 settings and set the Propeller mode and profile prefix.

```ini
_llvm_propeller="pass2"
_llvm_propeller_profile="~/.config/frogminer/tkg-propeller"
```

The prefix selects the `_cc_profile.txt` and `_ld_profile.txt` files. Pass 2
requires readable, non-empty profiles. Build and boot the final kernel.

## Optional training workload

`./optimization/profile-workload.sh` runs Git, source searches and file I/O.
Install `sysbench`, `python3` and `stress-ng` for random I/O, TCP/UDP loopback,
async I/O, scheduling, IPC and memory loads. Missing optional tools are skipped.

Use a shallow clone if you need a clean kernel source tree for the optional
build workload.

```bash
git clone --depth=1 --branch v7.4-rc7 \
  https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git \
  /tmp/linux-training

KERNEL_SOURCE=/tmp/linux-training \
  AUTOFDO_NATIVE_CMD=./optimization/profile-workload.sh \
  ./optimization/generate-profile.sh autofdo

KERNEL_SOURCE=/tmp/linux-training \
  PROPELLER_CMD=./optimization/profile-workload.sh \
  ./optimization/generate-profile.sh propeller
```

Use `WORKLOAD_DIR` for disk-backed scratch space and `JOBS`
to limit Sysbench and build threads. The workload prints the running kernel's
release at startup. Set `KERNEL_SOURCE` to a separate, clean kernel tree to add
a temporary LLVM build of `vmlinux` as training load for the running kernel.
