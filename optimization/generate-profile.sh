#!/usr/bin/env bash

# Generate optimization profiles for the running linux-tkg kernel.
# Usage: see --help.

set -Eeuo pipefail

PROFILE_DIR="${PROFILE_DIR:-${HOME}/.config/frogminer}"
SOURCE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
PROFILE_LOG="${PROFILE_LOG:-${SOURCE_DIR}/logs/profile-training.log.txt}"
kernel_release="$(uname -r)"
kernel_build="/lib/modules/$kernel_release/build"
VMLINUX="${VMLINUX:-$kernel_build/vmlinux}"
PROPELLER_SECONDS="${PROPELLER_SECONDS:-${RECORD_SECONDS:-}}"
PROFILE_MIN_SAMPLES="${PROFILE_MIN_SAMPLES:-100}"
default_sample_period=500009
sample_period="${PROFILE_SAMPLE_PERIOD:-$default_sample_period}"

READELF="${READELF:-readelf}"
PROPELLER_PROFILER="${PROPELLER_PROFILER:-${CREATE_LLVM_PROF:-}}"

work_dir=""
old_kptr=""
old_paranoid=""
sysctls_changed=false
propeller_profiler_kind=""

_msg() {
  printf '==> %s\n' "$*"
}

_die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

_usage() {
  cat <<EOF
Usage: $0 autofdo [preset]
       $0 propeller [--preset NAME | seconds | -- command [arg ...]]

Both modes use hC-AutoFDO presets (default: balanced).
Linux-TkG detects the training image and LLVM for a fresh checkout.
Set VMLINUX or LLVM_DIR to override the detected paths.
Propeller uses VMLINUX=$VMLINUX. Pass seconds for a timed recording
or provide a workload command that runs without perf record.
PROFILE_SAMPLE_PERIOD overrides the Propeller perf period (default: $default_sample_period).
PROFILE_MIN_SAMPLES sets the minimum Propeller branch-stack samples (default: 100).

Profiles are installed in $PROFILE_DIR.
Run as a normal user. See optimization/README.md for the complete workflow.
EOF
}

_require_tool() {
  command -v "$1" >/dev/null 2>&1 || _die "Required tool not found: $1"
}

_positive_number() {
  [[ $1 =~ ^[1-9][0-9]*$ ]] || _die "$2 must be a positive number."
}

_select_propeller_profiler() {
  local help

  if [[ -n $PROPELLER_PROFILER ]]; then
    _require_tool "$PROPELLER_PROFILER"
  elif command -v generate_propeller_profiles >/dev/null 2>&1; then
    PROPELLER_PROFILER="generate_propeller_profiles"
  elif command -v create_llvm_prof >/dev/null 2>&1; then
    PROPELLER_PROFILER="create_llvm_prof"
  else
    _die "Required tool not found: generate_propeller_profiles or create_llvm_prof"
  fi

  help="$("$PROPELLER_PROFILER" --helpfull 2>&1 || true)"
  if [[ -z $help ]]; then
    _die "Could not inspect Propeller profiler: $PROPELLER_PROFILER"
  fi

  if [[ $help == *"--cc_profile"* && $help == *"--ld_profile"* ]]; then
    propeller_profiler_kind="modern"
  elif [[ $help == *"--format"* && $help == *"--out"* && \
    $help == *"--propeller_symorder"* ]]; then
    propeller_profiler_kind="legacy"
  else
    _die "Unsupported Propeller profiler interface: $PROPELLER_PROFILER"
  fi

  _msg "Using Propeller profiler: $PROPELLER_PROFILER ($propeller_profiler_kind interface)"
}

_restore_perf_access() {
  if [[ $sysctls_changed == true ]]; then
    _msg "Restoring perf sysctls"
    sudo sysctl -q -w "kernel.kptr_restrict=${old_kptr}" \
      "kernel.perf_event_paranoid=${old_paranoid}" >/dev/null ||
      printf 'WARNING: Could not restore the perf sysctls.\n' >&2
    sysctls_changed=false
  fi
}

_cleanup() {
  local status=$?

  trap - EXIT
  _restore_perf_access
  if [[ -n $work_dir && -d $work_dir ]]; then
    _msg "Removing temporary files from $work_dir"
    rm -rf -- "$work_dir"
  fi
  exit "$status"
}
trap _cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

_enable_perf_access() {
  old_kptr="$(< /proc/sys/kernel/kptr_restrict)"
  old_paranoid="$(< /proc/sys/kernel/perf_event_paranoid)"

  sudo -v
  sysctls_changed=true
  sudo sysctl -q -w kernel.kptr_restrict=0 kernel.perf_event_paranoid=0 >/dev/null
}

_default_perf_event() {
  local vendor
  vendor="$(awk -F ': *' '/^vendor_id/{ print $2; exit }' /proc/cpuinfo)"

  if [[ $vendor = GenuineIntel ]]; then
    printf '%s\n' 'BR_INST_RETIRED.NEAR_TAKEN:k'
  elif [[ $vendor = AuthenticAMD ]]; then
    grep -Eq '(^| )(brs|amd_lbr_v2)( |$)' < <(grep -m 1 '^flags' /proc/cpuinfo) ||
      _die "This AMD CPU does not report BRS or amd_lbr_v2 support."
    grep -q -- '--pfm-events' < <(perf record -h 2>&1 || true) ||
      _die "AMD profiling requires perf built with libpfm support."
    printf '%s\n' 'RETIRED_TAKEN_BRANCH_INSTRUCTIONS:k'
  else
    _die "Unsupported CPU vendor: ${vendor:-unknown}"
  fi
}

_record_perf() {
  local event="$1"
  local output="$2"
  local minimum="$3"
  local period="$4"
  shift 4
  local -a workload=("$@")
  local -a event_args=()
  local name started elapsed counts total usable lost

  if [[ $event == 'RETIRED_TAKEN_BRANCH_INSTRUCTIONS:k' ]]; then
    event_args=(--pfm-events "$event")
  else
    event_args=(-e "$event")
  fi

  name="$(basename "$output" .data)"
  _msg "Recording $name (event $event, period $period): ${workload[*]}"
  # EPOCHREALTIME uses the locale's decimal separator.
  started=${EPOCHREALTIME//[!0-9]/}
  perf record "${event_args[@]}" -a -N -b -c "$period" \
    -o "$output" -- "${workload[@]}" ||
    _die "perf or the workload failed while recording $name."
  elapsed=$(( ${EPOCHREALTIME//[!0-9]/} - started ))
  printf -v elapsed '%d.%03d' "$(( elapsed / 1000000 ))" "$(( elapsed / 1000 % 1000 ))"

  [[ -s $output ]] || _die "$name: perf produced no recording."
  counts="$(LC_ALL=C perf script -i "$output" --show-lost-events -F misc,ip,brstack |
    awk '
      /PERF_RECORD_LOST/ { lost++; next }
      $1 == "K" && $2 ~ /^[[:xdigit:]]+$/ {
        total++
        for (i = 3; i <= NF; i++) {
          if ($i ~ /^0x[[:xdigit:]]*[1-9a-fA-F][[:xdigit:]]*\/0x[[:xdigit:]]*[1-9a-fA-F][[:xdigit:]]*\//) {
            usable++
            break
          }
        }
      }
      END { print total+0, usable+0, lost+0 }
    ')" || _die "$name: could not read samples from the perf recording."
  read -r total usable lost <<< "$counts"
  _profile_metric "$name duration_seconds=$elapsed kernel_samples=$total branch_stack_samples=$usable lost_records=$lost"
  if (( lost > 0 )); then
    _msg "WARNING: $name has $lost lost-event records."
  fi
  if (( usable * 100 < total * 95 )); then
    _msg "WARNING: More than 5% of $name kernel samples lack usable branch stacks."
  fi
  (( usable >= minimum )) ||
    _die "$name: need at least $minimum kernel samples with branch stacks. Check perf permissions and branch support, lower PROFILE_SAMPLE_PERIOD or increase the workload duration."
}

_profile_metric() {
  _msg "$*"
  if [[ -f $work_dir/metadata.txt ]]; then
    printf '%s\n' "$*" >> "$work_dir/metadata.txt"
  fi
}

_perf_preflight() {
  _enable_perf_access
  # Exercise kernel branches even when the machine is otherwise idle.
  _record_perf "$1" "$work_dir/preflight.data" 1 "$sample_period" bash -ec '
    deadline=$(( ${EPOCHREALTIME//[!0-9]/} + 3000000 ))
    while (( ${EPOCHREALTIME//[!0-9]/} < deadline )); do
      dd if=/dev/zero of=/dev/null bs=4K count=4096 status=none
    done
  '
}

_install_profile() {
  local source="$1"
  local destination="$2"
  local backup

  [[ -s $source ]] || _die "Generated profile is empty: $source"
  if [[ -e $destination ]]; then
    backup="${destination}.bak.$(date +%Y%m%d-%H%M%S)"
    _msg "Backing up existing profile $destination to $backup"
    cp -a -- "$destination" "$backup"
  fi
  _msg "Installing profile $source to $destination"
  install -m 0644 "$source" "$destination"
}

_check_training_config() {
  local mode="$1" config="$2"

  [[ -r $config ]] || return 0
  grep -qx 'CONFIG_AUTOFDO_CLANG=y' "$config" ||
    _die "The running kernel was not built with CONFIG_AUTOFDO_CLANG=y."
  if [[ $mode == propeller ]]; then
    grep -qx 'CONFIG_PROPELLER_CLANG=y' "$config" ||
      _die "Boot the Propeller training kernel with CONFIG_PROPELLER_CLANG=y."
  elif grep -qx 'CONFIG_PROPELLER_CLANG=y' "$config"; then
    _die "Boot the AutoFDO training kernel before the Propeller stage."
  fi
}

_check_propeller_kernel() {
  local running_id config

  _require_tool "$READELF"
  _require_tool perf
  [[ -f $VMLINUX && -r $VMLINUX ]] || _die "vmlinux not found: $VMLINUX"
  running_id="$(perf buildid-list --kernel)" ||
    _die "Could not read the running kernel's build ID."
  vmlinux_id="$("$READELF" -n "$VMLINUX" | awk '/Build ID:/ { print $NF }')" ||
    _die "Could not read the build ID from $VMLINUX."
  [[ -n $running_id && $running_id == "$vmlinux_id" ]] ||
    _die "VMLINUX does not match the running kernel's build ID: $VMLINUX"

  config="$(dirname -- "$VMLINUX")/.config"
  [[ -r $config ]] || config="$kernel_build/.config"
  _check_training_config propeller "$config"
  "$READELF" -SW "$VMLINUX" | awk '
    {
      for (i = 1; i <= NF; i++)
        if ($i == ".llvm_bb_addr_map" && $(i+4) ~ /[1-9a-fA-F]/) found = 1
    }
    END { exit !found }
  ' || _die "VMLINUX needs a non-empty .llvm_bb_addr_map from the Propeller training build."
}

_do_autofdo() {
  local preset="$1" label run profile

  [[ $preset =~ ^[a-zA-Z0-9_-]+$ ]] || _die "Invalid hC-AutoFDO preset: $preset"
  _check_training_config autofdo "$kernel_build/.config"

  # Upstream validates vmlinux and checks sample weights during the merge.
  if ! "$SOURCE_DIR/optimization/run-workload.sh" all --preset "$preset" |
    tee "$work_dir/autofdo.log"; then
    _msg "hC-AutoFDO returned an error; checking for a completed profile"
  fi
  run="$(awk '/^(Run|Finished): / { sub(/^(Run|Finished): /, ""); run = $0 } END { print run }' "$work_dir/autofdo.log")"
  label="$preset"
  if [[ $preset == development-release ]]; then
    label=development
  fi
  profile="$run/hC-$label.afdo"
  [[ -n $run && -s $profile && -s $run/summary-$label.txt && -s $run/metadata.txt ]] ||
    _die "hC-AutoFDO failed: did not produce the merged profile and metadata for $preset."

  _msg "Installing profile $profile to $PROFILE_DIR/tkg.afdo"
  install -m 0644 "$profile" "$PROFILE_DIR/tkg.afdo"
  _msg "AutoFDO profile ready: $PROFILE_DIR/tkg.afdo"
}

_do_propeller() {
  local event vmlinux_id cc_profile ld_profile
  local -a workload=()

  _positive_number "$sample_period" PROFILE_SAMPLE_PERIOD
  _positive_number "$PROFILE_MIN_SAMPLES" PROFILE_MIN_SAMPLES
  if [[ ${1:-} == -- ]]; then
    shift
    (( $# )) || _die "Specify a Propeller workload command after --."
    workload=("$@")
  elif [[ -n ${PROPELLER_CMD:-} && $# == 0 ]]; then
    read -r -a workload <<< "$PROPELLER_CMD"
    (( ${#workload[@]} )) || _die "PROPELLER_CMD is empty."
  elif [[ ${1:-} == --preset || ( $# == 0 && -z $PROPELLER_SECONDS ) ]]; then
    local preset=balanced
    if (( $# )); then
      (( $# == 2 )) || _die "Specify one hC-AutoFDO preset."
      preset="$2"
    fi
    [[ $preset =~ ^[a-zA-Z0-9_-]+$ ]] || _die "Invalid hC-AutoFDO preset: $preset"
    workload=("$SOURCE_DIR/optimization/run-workload.sh" workloads --preset "$preset")
  else
    (( $# <= 1 )) || _die "Too many arguments for Propeller."
    local seconds="${1:-$PROPELLER_SECONDS}"
    _positive_number "$seconds" seconds
    workload=(sleep "$seconds")
  fi

  _require_tool sudo
  _select_propeller_profiler
  _check_propeller_kernel
  cc_profile="$work_dir/tkg-propeller_cc_profile.txt"
  ld_profile="$work_dir/tkg-propeller_ld_profile.txt"

  event="${PROPELLER_EVENT:-$(_default_perf_event)}"
  {
    printf 'kernel=%s\nkernel_compiler=%s\nvmlinux=%s\nvmlinux_build_id=%s\n' \
      "$kernel_release" "$(< /proc/version)" "$(realpath -- "$VMLINUX")" "$vmlinux_id"
    printf 'started=%s\nevent=%s\nsample_period=%s\nconverter=%s\ncommand=' \
      "$(date -u +%FT%TZ)" "$event" "$sample_period" "$PROPELLER_PROFILER"
    printf '%q ' "${workload[@]}"
    printf '\n'
    perf --version
  } > "$work_dir/metadata.txt"

  _perf_preflight "$event"
  _record_perf "$event" "$work_dir/propeller.data" "$PROFILE_MIN_SAMPLES" "$sample_period" \
    bash -c 'marker=$1; shift; "$@" && touch -- "$marker"' bash "$work_dir/workload-complete" "${workload[@]}"
  [[ -f $work_dir/workload-complete ]] || _die "The Propeller workload did not complete."
  _restore_perf_access

  _msg "Generating Propeller profiles"
  if [[ $propeller_profiler_kind = modern ]]; then
    "$PROPELLER_PROFILER" --binary="$VMLINUX" \
      --profile="$work_dir/propeller.data" \
      --cc_profile="$cc_profile" --ld_profile="$ld_profile" \
      --propeller_options='output_module_name: true'
  else
    "$PROPELLER_PROFILER" --binary="$VMLINUX" \
      --profile="$work_dir/propeller.data" --format=propeller \
      --propeller_output_module_name --out="$cc_profile" \
      --propeller_symorder="$ld_profile"
  fi

  # shellcheck source=linux-tkg-config/propeller
  source "$SOURCE_DIR/linux-tkg-config/propeller"
  _valid_propeller_profile_files "$work_dir/tkg-propeller" ||
    _die "Propeller conversion must produce usable compiler and linker profiles."
  _msg "Converted Propeller profiles: $cc_profile and $ld_profile"
  (cd -- "$work_dir" && sha256sum -- "${cc_profile##*/}" "${ld_profile##*/}") >> "$work_dir/metadata.txt"
  _install_profile "$work_dir/metadata.txt" "$PROFILE_DIR/tkg-propeller.meta"
  _install_profile "$cc_profile" "$PROFILE_DIR/tkg-propeller_cc_profile.txt"
  _install_profile "$ld_profile" "$PROFILE_DIR/tkg-propeller_ld_profile.txt"
  _msg "Propeller profiles ready under $PROFILE_DIR"
}

mode="${1:-}"
case "$mode" in
  -h|--help) _usage; exit 0 ;;
  autofdo|propeller) shift ;;
  *) _usage >&2; exit 2 ;;
esac

(( EUID != 0 )) || _die "Run this script as your normal user, not with sudo."
mkdir -p -- "$(dirname -- "$PROFILE_LOG")" "$PROFILE_DIR"
exec > >(tee -a "$PROFILE_LOG") 2>&1
_msg "Logging complete profile workflow to $PROFILE_LOG"
_msg "Mode: $mode; profile directory: $PROFILE_DIR"
work_dir="$(mktemp -d "${TMPDIR:-/tmp}/tkg-profile.XXXXXX")"

if [[ $mode == autofdo ]]; then
  (( $# <= 1 )) || _die "Specify one hC-AutoFDO preset."
  _do_autofdo "${1:-balanced}"
else
  _do_propeller "$@"
fi
