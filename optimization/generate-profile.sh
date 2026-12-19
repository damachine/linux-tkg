#!/usr/bin/env bash

# Generate optimization profiles for the running linux-tkg kernel.
# Usage: ./optimization/generate-profile.sh autofdo|propeller [seconds]

set -Eeuo pipefail

PROFILE_DIR="${PROFILE_DIR:-${HOME}/.config/frogminer}"
VMLINUX="${VMLINUX:-/lib/modules/$(uname -r)/build/vmlinux}"
RECORD_SECONDS="${RECORD_SECONDS:-600}"
AUTOFDO_DESKTOP_SECONDS="${AUTOFDO_DESKTOP_SECONDS:-${RECORD_SECONDS}}"
PROPELLER_SECONDS="${PROPELLER_SECONDS:-${RECORD_SECONDS}}"

LLVM_PROFGEN="${LLVM_PROFGEN:-llvm-profgen}"
LLVM_PROFDATA="${LLVM_PROFDATA:-llvm-profdata}"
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
Usage: $0 autofdo|propeller [seconds]

autofdo   Create ${PROFILE_DIR}/tkg.afdo
propeller Create ${PROFILE_DIR}/tkg-propeller_{cc,ld}_profile.txt

seconds defaults to ${RECORD_SECONDS}.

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
    rm -rf -- "$work_dir"
  fi
  exit "$status"
}
trap _cleanup EXIT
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
    grep -m 1 '^flags' /proc/cpuinfo | grep -Eq '(^| )(brs|amd_lbr_v2)( |$)' ||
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
  shift 2
  local -a workload=("$@")
  local -a event_args=()

  if [[ $event == 'RETIRED_TAKEN_BRANCH_INSTRUCTIONS:k' ]]; then
    event_args=(--pfm-events "$event")
  else
    event_args=(-e "$event")
  fi

  _msg "Recording $(basename "$output"): ${workload[*]}"
  perf record "${event_args[@]}" -a -N -b -c 500009 \
    -o "$output" -- "${workload[@]}" ||
    _die "perf recording failed for event $event."
}

_convert_autofdo() {
  local datafile="$1"
  local outfile="${datafile%.data}.afdo"

  _msg "Converting $(basename "$datafile")"
  "$LLVM_PROFGEN" --kernel --binary="$VMLINUX" --perfdata="$datafile" \
    --format=extbinary -o "$outfile"
}

_autofdo_metadata() {
  local config
  local config_hash="unavailable"
  local build_id
  local vmlinux_path

  config="$(dirname "$VMLINUX")/.config"
  vmlinux_path="$(realpath "$VMLINUX")"
  build_id="$("$READELF" -n "$VMLINUX" | awk '/Build ID:/ { id=$NF } END { print id }')"
  if [[ -r $config ]]; then
    config_hash="$(sha256sum "$config" | awk '{ print $1 }')"
  fi
  {
    printf 'kernel=%s\n' "$(uname -r)"
    printf 'kernel_compiler=%s\n' "$(< /proc/version)"
    printf 'vmlinux=%s\n' "$vmlinux_path"
    printf 'vmlinux_build_id=%s\n' "${build_id:-unavailable}"
    printf 'config_sha256=%s\n' "$config_hash"
    printf 'event=%s\nsample_period=500009\n' "$1"
    perf --version
    "$LLVM_PROFGEN" --version
    "$LLVM_PROFDATA" --version
  } > "$work_dir/metadata.txt"
}

_record_autofdo() {
  local event="$1"
  local name="$2"
  shift 2

  {
    printf '\n%s_started=%s\n' "$name" "$(date -u +%FT%TZ)"
    printf '%s_command=' "$name"
    printf '%q ' "$@"
    printf '\n'
  } >> "$work_dir/metadata.txt"
  _record_perf "$event" "$work_dir/$name.data" "$@"
  printf '%s_finished=%s\n' "$name" "$(date -u +%FT%TZ)" >> "$work_dir/metadata.txt"
}

_archive_autofdo() {
  local archive

  [[ -s $work_dir/tkg.afdo ]] || _die "Generated AutoFDO profile is empty."
  mkdir -p "$PROFILE_DIR/autofdo"
  archive="$(mktemp -d "$PROFILE_DIR/autofdo/$(date -u +%Y%m%dT%H%M%SZ).XXXXXX")"
  cp -- "$work_dir"/*.afdo "$archive/"
  sha256sum "$archive"/*.afdo >> "$work_dir/metadata.txt"
  printf '\narchive=%s\n' "$archive" >> "$work_dir/metadata.txt"
  install -m 0644 "$work_dir/metadata.txt" "$archive/metadata.txt"
  _msg "AutoFDO recordings archived: $archive"
}

_install_profile() {
  local source="$1"
  local destination="$2"
  local backup

  [[ -s $source ]] || _die "Generated profile is empty: $source"
  if [[ -e $destination ]]; then
    backup="${destination}.bak.$(date +%Y%m%d-%H%M%S)"
    cp -a -- "$destination" "$backup"
    _msg "Previous profile backed up to $backup"
  fi
  install -m 0644 "$source" "$destination"
}

_check_running_kernel() {
  local mode="$1"
  local config
  local running_id vmlinux_id

  config="$(dirname -- "$VMLINUX")/.config"
  _require_tool "$READELF"
  _require_tool perf
  [[ -f $VMLINUX && -r $VMLINUX ]] || _die "vmlinux not found: $VMLINUX"
  running_id="$(perf buildid-list --kernel)" ||
    _die "Could not read the running kernel's build ID."
  vmlinux_id="$("$READELF" -n "$VMLINUX" | awk '/Build ID:/ { print $NF }')" ||
    _die "Could not read the build ID from $VMLINUX."
  [[ -n $running_id && $running_id == "$vmlinux_id" ]] ||
    _die "VMLINUX does not match the running kernel's build ID: $VMLINUX"

  if [[ -r $config ]]; then
    if [[ $mode = autofdo ]]; then
      grep -q '^CONFIG_AUTOFDO_CLANG=y' "$config" ||
        _die "The running kernel was not built with CONFIG_AUTOFDO_CLANG=y."
    elif [[ $mode = propeller ]]; then
      grep -q '^CONFIG_AUTOFDO_CLANG=y' "$config" ||
        _die "Propeller requires an AutoFDO Pass 2 kernel."
      grep -q '^CONFIG_PROPELLER_CLANG=y' "$config" ||
        _die "The running kernel was not built with CONFIG_PROPELLER_CLANG=y."
    fi
  fi
}

_prepare_run() {
  (( EUID != 0 )) || _die "Run this script as your normal user, not with sudo."
  _require_tool sudo
  mkdir -p "$PROFILE_DIR"
  work_dir="$(mktemp -d "${TMPDIR:-/tmp}/tkg-profile.XXXXXX")"

  _enable_perf_access
}

_do_autofdo() {
  local event
  local -a profiles=()
  local -a native_cmd=() wine_cmd=()

  _require_tool "$LLVM_PROFGEN"
  _require_tool "$LLVM_PROFDATA"
  _require_tool sha256sum
  _check_running_kernel autofdo
  _prepare_run

  event="${AUTOFDO_EVENT:-$(_default_perf_event)}"
  _autofdo_metadata "$event"

  if [[ -z ${AUTOFDO_NATIVE_CMD:-} && -z ${AUTOFDO_WINE_CMD:-} ]]; then
    _positive_number "$AUTOFDO_DESKTOP_SECONDS" AUTOFDO_DESKTOP_SECONDS
    _record_autofdo "$event" desktop sleep "$AUTOFDO_DESKTOP_SECONDS"
  fi

  if [[ -n ${AUTOFDO_NATIVE_CMD:-} ]]; then
    read -r -a native_cmd <<< "$AUTOFDO_NATIVE_CMD"
    _record_autofdo "$event" native "${native_cmd[@]}"
  fi

  if [[ -n ${AUTOFDO_WINE_CMD:-} ]]; then
    read -r -a wine_cmd <<< "$AUTOFDO_WINE_CMD"
    _record_autofdo "$event" wine "${wine_cmd[@]}"
  fi

  for datafile in "$work_dir"/*.data; do
    _convert_autofdo "$datafile"
  done
  profiles=("$work_dir"/*.afdo)

  _msg "Merging AutoFDO profiles"
  "$LLVM_PROFDATA" merge --sample -o "$work_dir/tkg.afdo" "${profiles[@]}"
  _archive_autofdo
  _install_profile "$work_dir/tkg.afdo" "$PROFILE_DIR/tkg.afdo"
  _install_profile "$work_dir/metadata.txt" "$PROFILE_DIR/tkg.afdo.meta"
  _msg "AutoFDO profile ready: $PROFILE_DIR/tkg.afdo"
}

_do_propeller() {
  local event
  local cc_profile
  local ld_profile
  local -a workload=()

  _select_propeller_profiler
  _positive_number "$PROPELLER_SECONDS" PROPELLER_SECONDS
  _check_running_kernel propeller
  _prepare_run
  cc_profile="$work_dir/tkg-propeller_cc_profile.txt"
  ld_profile="$work_dir/tkg-propeller_ld_profile.txt"

  event="${PROPELLER_EVENT:-$(_default_perf_event)}"
  if [[ -n ${PROPELLER_CMD:-} ]]; then
    read -r -a workload <<< "$PROPELLER_CMD"
  else
    workload=(sleep "$PROPELLER_SECONDS")
  fi
  _record_perf "$event" "$work_dir/propeller.data" "${workload[@]}"

  _msg "Generating Propeller profiles"
  if [[ $propeller_profiler_kind = modern ]]; then
    "$PROPELLER_PROFILER" --binary="$VMLINUX" \
      --profile="$work_dir/propeller.data" \
      --cc_profile="$cc_profile" --ld_profile="$ld_profile" \
      --propeller_options='output_module_name: true'
  elif [[ $propeller_profiler_kind = legacy ]]; then
    "$PROPELLER_PROFILER" --binary="$VMLINUX" \
      --profile="$work_dir/propeller.data" --format=propeller \
      --propeller_output_module_name --out="$cc_profile" \
      --propeller_symorder="$ld_profile"
  else
    _die "No compatible Propeller profiler interface selected."
  fi

  [[ -s $cc_profile && -s $ld_profile ]] ||
    _die "Propeller conversion must produce two non-empty profiles."
  _install_profile "$cc_profile" "$PROFILE_DIR/tkg-propeller_cc_profile.txt"
  _install_profile "$ld_profile" "$PROFILE_DIR/tkg-propeller_ld_profile.txt"
  _msg "Propeller profiles ready under $PROFILE_DIR"
}

mode="${1:-}"
duration="${2:-}"

(( $# <= 2 )) || _die "Too many arguments."
if [[ -n $duration ]]; then
  _positive_number "$duration" seconds
fi

if [[ $mode = autofdo ]]; then
  [[ -z $duration ]] || AUTOFDO_DESKTOP_SECONDS="$duration"
  _do_autofdo
elif [[ $mode = propeller ]]; then
  [[ -z $duration ]] || PROPELLER_SECONDS="$duration"
  _do_propeller
elif [[ $mode = -h || $mode = --help ]]; then
  _usage
else
  _usage >&2
  exit 2
fi
