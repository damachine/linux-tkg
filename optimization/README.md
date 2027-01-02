# AutoFDO and Propeller

Enable LLVM profiling in `customization.cfg`. Leave Propeller off for AutoFDO
alone.

```ini
_compiler="llvm"
_llvm_autofdo="true"
_llvm_propeller="true"
```

Use Linux 6.13+ and Clang 17+ for AutoFDO. For Propeller, use Clang and LLD
19+ from the first build. Build with `makepkg -si` on Arch or
`./install.sh install` elsewhere. Keep the sources, toolchain and build
settings consistent across stages.

1. **AutoFDO training.** Build with no usable AutoFDO profile. Boot that
   kernel, keep its unstripped `vmlinux` with DWARF, and record AutoFDO.
2. **Propeller training.** Keep the AutoFDO profile and rebuild with Propeller
   enabled and its profiles missing, unusable or older than the AutoFDO profile.
   Boot that kernel and record Propeller with its `vmlinux` containing
   `.llvm_bb_addr_map`.
3. **Optimized build.** Rebuild using the generated profiles and the same toggles.

Training builds set `_STRIP=false` setting.

Training is optional. Run the recorder as your normal user. Both modes need
`perf` with kernel branch-stack sampling, `readelf` and `sudo`. Install the
tools for the selected recorder and workload when you need them.

## AutoFDO

Clone [hC-AutoFDO](https://github.com/hellsgod/hC-autofdo) alongside
Linux-TkG, or set `KERNEL_AUTOFDO_DIR` to an existing checkout.

```bash
git clone https://github.com/hellsgod/hC-autofdo.git ../kernel-autofdo
```

Linux-TkG and tkginstaller prepare `config.conf` in a fresh checkout
automatically. The defaults use `/lib/modules/$(uname -r)/build/vmlinux` and
the LLVM toolchain selected in your shell. This also handles Gentoo's slotted
LLVM installations. For a build-tree image or a different LLVM installation,
set `VMLINUX` or `LLVM_DIR` in the environment. An existing `config.conf` is
kept, and paths explicitly set in that file take precedence.

Install the [upstream requirements](https://github.com/hellsgod/hC-autofdo#requirements-and-dependencies),
including the workload tools and prepared data for the
[preset](https://github.com/hellsgod/hC-autofdo#presets-both-modes) you choose.
Check prerequisites and start recording from the Linux-TkG checkout.

```bash
./optimization/run-workload.sh check --preset balanced
./optimization/generate-profile.sh autofdo balanced
```

`balanced` is the default. The preset controls workloads, sampling periods and
merge weights. hC-AutoFDO checks the image against the running kernel,
records and converts each workload, then merges and analyzes the profiles.
Linux-TkG records with `perf -z -m 1024` and explicitly disables the CPU idle
POLL state during recording. Set `PERF_RECORD_ARGS` in the environment to
override the perf arguments. Keep `DISABLE_IDLE_POLLING=true` in the generated
`config.conf` unless you intentionally want the idle state unchanged.
With `development-release`, Linux-TkG installs the development profile and
archives both merges. See the run path in the log for the full upstream
recordings and analysis. Use the same external checkout's `config.conf` and
presets to customize subsequent runs.

For the CachyOS all-in-one preset, point `KERNEL_AUTOFDO_DIR` at
[ptr1337's fork](https://github.com/ptr1337/kernel-autofdo#cachyos-kernel-training)
and prepare its desktop, SuperTuxKart and benchmarker dependencies. Run
`./optimization/generate-profile.sh autofdo cachyos`. AutoFDO uses the fork's
recording options.

## Propeller

Install either `generate_propeller_profiles` or `create_llvm_prof`.
Use the same hC-AutoFDO checkout and preset as for AutoFDO.
By default, Propeller runs `balanced` with the upstream workload settings.
Linux-TkG records all selected workloads in a single Propeller capture.
With ptr1337's fork, select `--preset cachyos` to capture its CachyOS workloads.
The default image is `/lib/modules/$(uname -r)/build/vmlinux`. Set `VMLINUX`
in the environment if the matching image is elsewhere. The recorder verifies
the running kernel's build ID, the block address map and branch-stack samples.

Select a preset, run a workload command directly, or record your current
session for a set time.

```bash
./optimization/generate-profile.sh propeller --preset balanced
./optimization/generate-profile.sh propeller -- schbench -m 2 -t 4 -r 120
./optimization/generate-profile.sh propeller 600
```

Use a workload that runs without `perf record`, such as a standalone
[hC-AutoFDO workload script](https://github.com/hellsgod/hC-autofdo/tree/master/workloads).
The Linux-TkG recorder owns the Propeller capture and conversion. Without a
command or duration, it uses the selected preset's workloads and durations.
Use `PROFILE_SAMPLE_PERIOD` and `PROFILE_MIN_SAMPLES` to tune Propeller sampling.

## Profiles and retraining

By default, profiles go to `~/.config/frogminer/`.

- `tkg.afdo`. The merged AutoFDO profile.
- `tkg-propeller_cc_profile.txt`, `tkg-propeller_ld_profile.txt` and
  `tkg-propeller.meta`.

Set `PROFILE_DIR` to install elsewhere. Set `_llvm_autofdo_profile` to the
AutoFDO file and `_llvm_propeller_profile` to the Propeller prefix in
`customization.cfg` before rebuilding. Logs go to
`logs/profile-training.log.txt` or the file set in `PROFILE_LOG`.

To retrain AutoFDO, move the current sample profile aside. To retrain
Propeller, keep the AutoFDO profile and move both Propeller profiles aside.
Build and boot the resulting training kernel before recording. Installing
a newer AutoFDO profile also triggers Propeller training on the next build.
