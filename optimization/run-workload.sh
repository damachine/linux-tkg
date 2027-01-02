#!/usr/bin/env bash

set -euo pipefail

_find_llvm_prefix() {
  local config_prefix profgen prefix

  config_prefix="$(llvm-config --prefix 2>/dev/null)" || config_prefix=""
  profgen="$(type -P llvm-profgen)" || profgen=""
  for prefix in "$config_prefix" "${profgen%/bin/llvm-profgen}" /usr; do
    if [[ -n $prefix && -x $prefix/bin/llvm-profgen && -x $prefix/bin/llvm-profdata ]]; then
      printf '%s\n' "$prefix"
      return 0
    fi
  done
  return 1
}

_prepare_config() (
  [[ ! -e config.conf && ! -L config.conf ]] || return 0
  local config

  config="$(mktemp .config.conf.XXXXXX)"
  trap 'rm -f -- "$config"' EXIT
  {
    cat <<'EOF'
# Defaults created by Linux-TkG.
VMLINUX="${TKG_AUTOFDO_VMLINUX:-/lib/modules/$(uname -r)/build/vmlinux}"
DISABLE_IDLE_POLLING=true
EOF
    printf 'LLVM_DIR=%q\n' "${TKG_AUTOFDO_LLVM_DIR:-/usr}"
    printf '%s\n' "LLVM_DIR=\"\${TKG_AUTOFDO_LLVM_DIR:-\$LLVM_DIR}\""
  } > "$config"
  ln -T -- "$config" config.conf || [[ -e config.conf || -L config.conf ]]
)

_run_workloads() (
  local overlay patch=kernel-autofdo-workloads.patch

  if [[ ${2:-} == --preset && ${3:-} == cachyos ]]; then
    patch=cachyos-autofdo-workloads.patch
  fi

  overlay="$(mktemp -d "${TMPDIR:-/tmp}/tkg-autofdo-workloads.XXXXXX")"
  trap 'rm -rf -- "$overlay"' EXIT
  mkdir -- "$overlay/scripts"
  cp -- autofdo.sh "$overlay/"
  cp -- scripts/workloads.sh "$overlay/scripts/"
  if ! git -C "$overlay" apply --no-index "$source_dir/optimization/$patch"; then
    printf 'ERROR: This hC-AutoFDO checkout is incompatible with the Propeller workload runner.\n' >&2
    return 1
  fi

  # Keep upstream defaults, presets and user paths relative to their checkout.
  TKG_AUTOFDO_OVERLAY="$overlay" bash -c 'source "$TKG_AUTOFDO_OVERLAY/autofdo.sh"' "$PWD/autofdo.sh" "$@"
)

_run_autofdo() (
  local perf_bin wrapper

  if [[ ${1:-} == all && ${2:-} == --preset && ${3:-} == cachyos ]]; then
    exec ./autofdo.sh "$@"
  fi

  perf_bin="$(type -P perf)" || {
    printf 'ERROR: Required tool not found: perf\n' >&2
    return 1
  }
  wrapper="$(mktemp -d "${TMPDIR:-/tmp}/tkg-autofdo-perf.XXXXXX")"
  trap 'rm -rf -- "$wrapper"' EXIT
  cat > "$wrapper/perf" <<'EOF'
#!/usr/bin/env bash
if [[ ${1:-} == record ]]; then
  read -r -a perf_record_args <<< "${TKG_AUTOFDO_PERF_RECORD_ARGS:-}"
  exec "$TKG_AUTOFDO_PERF" record "${perf_record_args[@]}" "${@:2}"
fi
exec "$TKG_AUTOFDO_PERF" "$@"
EOF
  chmod +x "$wrapper/perf"
  TKG_AUTOFDO_PERF="$perf_bin" PATH="$wrapper:$PATH" ./autofdo.sh "$@"
)

_find_browser() {
  local browser

  [[ -n ${BRAVE_BIN:-} ]] && {
    printf '%s\n' "$BRAVE_BIN"
    return
  }
  for browser in brave brave-browser chromium \
    /opt/brave.com/brave/brave-browser /opt/brave.com/brave/brave; do
    if command -v "$browser" >/dev/null 2>&1; then
      command -v "$browser"
      return
    fi
  done
}

_run_with_ydotool_service() (
  local preset=balanced started_service=false service_backend="" socket socket_override
  local preset_weights attempt index runtime_dir pidfile pid uid_gid
  local preset_name weight_desktop weight_gaming weight
  local -a named_weights
  local -a args=("$@")
  for (( index=0; index<${#args[@]}; index++ )); do
    if [[ ${args[index]} == --preset ]] && (( index + 1 < ${#args[@]} )); then
      preset=${args[index+1]}
      break
    fi
  done
  preset_weights="$(./autofdo.sh _preset_weights "$preset")" || return
  read -r preset_name _ _ _ weight_desktop weight_gaming <<< "$preset_weights"
  if [[ $preset_weights == "$preset "*=* ]]; then
    read -r -a named_weights <<< "${preset_weights#* }"
    weight_desktop=""
    weight_gaming=0
    for weight in "${named_weights[@]}"; do
      if [[ $weight == desktop=* ]]; then
        weight_desktop=${weight#*=}
      elif [[ $weight == gaming=* ]]; then
        weight_gaming=${weight#*=}
      fi
    done
  fi
  [[ $preset_name == "$preset" && $weight_desktop =~ ^[0-9]+$ && $weight_gaming =~ ^[0-9]+$ ]] || {
    printf 'ERROR: Unexpected hC-AutoFDO preset weights: %s\n' "$preset_weights" >&2
    return 1
  }
  (( 10#$weight_desktop > 0 )) || {
    if [[ ${args[0]:-} == workloads ]]; then _run_workloads "${args[@]}"; else _run_autofdo "${args[@]}"; fi
    return
  }

  BRAVE_BIN="$(_find_browser)" || BRAVE_BIN=""
  export BRAVE_BIN
  runtime_dir="${XDG_RUNTIME_DIR:-/tmp}"
  socket_override="${YDOTOOL_SOCKET:-}"
  socket="${socket_override:-$runtime_dir/.ydotool_socket}"
  pidfile="$runtime_dir/.ydotoold.pid"
  export YDOTOOL_SOCKET="$socket"
  # shellcheck disable=SC2329
  _cleanup_ydotool_service() {
    local status=$?
    trap - EXIT
    if [[ $started_service == true && $service_backend == systemd ]]; then
      systemctl --user stop ydotool.service ||
        printf 'WARNING: Could not stop the ydotool systemd user service.\n' >&2
    elif [[ $started_service == true && $service_backend == openrc ]]; then
      if [[ -s $pidfile ]]; then
        read -r pid < "$pidfile"
        sudo -A kill "$pid" ||
          printf 'WARNING: Could not stop the ydotoold process.\n' >&2
      fi
      sudo -A rm -f -- "$pidfile" "$socket" ||
        printf 'WARNING: Could not remove the ydotoold state.\n' >&2
    fi
    exit "$status"
  }
  trap _cleanup_ydotool_service EXIT
  _ydotool_ready() {
    [[ -S $socket ]] &&
      YDOTOOL_SOCKET="$socket" ydotool mousemove -x 0 -y 0 >/dev/null 2>&1
  }
  if ! _ydotool_ready; then
    if ! command -v ydotool >/dev/null 2>&1; then
      printf 'ERROR: Required tool not found: ydotool\n' >&2
      return 1
    fi
    if command -v systemctl >/dev/null 2>&1 && systemctl --version >/dev/null 2>&1; then
      service_backend=systemd
      if systemctl --user is-active --quiet ydotool.service; then
        systemctl --user restart ydotool.service || {
          printf 'ERROR: Could not restart the ydotool systemd user service.\n' >&2
          return 1
        }
        started_service=false
      else
        systemctl --user start ydotool.service || {
          printf 'ERROR: Could not start the ydotool systemd user service.\n' >&2
          return 1
        }
        started_service=true
      fi
    elif command -v rc-service >/dev/null 2>&1 && command -v ydotoold >/dev/null 2>&1; then
      service_backend=openrc
      if rc-service ydotool status >/dev/null 2>&1; then
        sudo -A rc-service ydotool stop ||
          printf 'WARNING: Could not stop the existing ydotool OpenRC service.\n' >&2
      fi
      sudo -A rm -f -- "$socket" "$pidfile" ||
        printf 'WARNING: Could not remove stale ydotoold state.\n' >&2
      uid_gid="$(id -u):$(id -g)"
      sudo -A -b sh -c \
        'printf "%s\n" "$$" > "$1"; exec ydotoold --socket-path="$2" --socket-own="$3"' \
        sh "$pidfile" "$socket" "$uid_gid" || {
          printf 'ERROR: Could not start ydotoold for OpenRC.\n' >&2
          return 1
        }
      started_service=true
      for (( attempt=0; attempt<50; attempt++ )); do
        [[ -s $pidfile && -S $socket ]] && break
        sleep 0.1
      done
      if [[ ! -s $pidfile || ! -S $socket ]]; then
        printf 'ERROR: ydotoold did not create its socket: %s\n' "$socket" >&2
        return 1
      fi
    else
      printf 'ERROR: No supported ydotool service manager found.\n' >&2
      return 1
    fi
  fi
  for (( attempt=0; attempt<50; attempt++ )); do
    _ydotool_ready && break
    sleep 0.1
  done
  if ! _ydotool_ready; then
    printf 'ERROR: ydotool service did not create a responsive socket: %s\n' "$socket" >&2
    return 1
  fi
  if [[ ${args[0]:-} == workloads ]]; then _run_workloads "${args[@]}"; else _run_autofdo "${args[@]}"; fi
)

source_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
autofdo_dir="${KERNEL_AUTOFDO_DIR:-$source_dir/../kernel-autofdo}"
if [[ ! -x $autofdo_dir/autofdo.sh ]]; then
  printf 'ERROR: Set KERNEL_AUTOFDO_DIR to an hC-AutoFDO checkout. See optimization/README.md.\n' >&2
  exit 1
fi

cd -- "$autofdo_dir"
export TKG_AUTOFDO_PERF_RECORD_ARGS="${PERF_RECORD_ARGS:--z -m 1024}"
case ${1:-} in
  --prepare|check|all|record|workloads)
    if (( EUID == 0 )); then
      printf 'ERROR: Run profiling workloads as your normal user.\n' >&2
      exit 1
    fi
    TKG_AUTOFDO_LLVM_DIR="${LLVM_DIR:-$(_find_llvm_prefix)}" || TKG_AUTOFDO_LLVM_DIR=""
    export TKG_AUTOFDO_LLVM_DIR TKG_AUTOFDO_VMLINUX="${VMLINUX:-}"
    _prepare_config
    [[ $1 != --prepare ]] || exit 0
    ;;
esac
if [[ ${1:-} == workloads ]]; then
  _run_with_ydotool_service "$@"
  exit
fi
if [[ ${1:-} == all ]]; then
  _run_with_ydotool_service "$@"
  exit $?
fi
if [[ ${1:-} == record ]]; then
  _run_autofdo "$@"
  exit $?
fi
exec ./autofdo.sh "$@"
