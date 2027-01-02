#!/usr/bin/env bash

# Exercise both profile entry points without changing host perf permissions.
set -Eeuo pipefail

cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.."
recorder="$PWD/optimization/generate-profile.sh"
workload="$PWD/optimization/run-workload.sh"
test_dir="$(mktemp -d)"
trap 'rm -rf -- "$test_dir"' EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

unset LLVM_DIR PROPELLER_CMD PROPELLER_SECONDS RECORD_SECONDS BRAVE_BIN
export PATH="$test_dir/bin:$PATH"
export TKG_TEST_DIR="$test_dir"
export PROFILE_DIR="$test_dir/profile dir" PROFILE_LOG="$test_dir/training.log"
export TMPDIR="$test_dir/tmp" VMLINUX="$test_dir/vmlinux"
export READELF="$test_dir/bin/readelf" PROPELLER_PROFILER="$test_dir/bin/propeller"
export PROPELLER_EVENT=branches:k PROFILE_SAMPLE_PERIOD=12345 PROFILE_MIN_SAMPLES=3
export KERNEL_AUTOFDO_DIR="$test_dir/kernel autofdo"
export TEST_LLVM_PREFIX="$test_dir/usr"
llvm_slot="$test_dir/usr/lib/llvm/22"
mkdir -p "$test_dir"/{bin,tmp,usr/bin} "$llvm_slot/bin" "$KERNEL_AUTOFDO_DIR/scripts"
touch "$KERNEL_AUTOFDO_DIR/scripts/workloads.sh"
for prefix in "$TEST_LLVM_PREFIX" "$llvm_slot"; do
  for tool in llvm-profgen llvm-profdata; do
    printf '#!/bin/sh\nexit 0\n' > "$prefix/bin/$tool"
    chmod +x "$prefix/bin/$tool"
  done
done
touch "$VMLINUX"
printf 'CONFIG_AUTOFDO_CLANG=y\nCONFIG_PROPELLER_CLANG=y\n' > "$test_dir/.config"

cat > "$KERNEL_AUTOFDO_DIR/autofdo.sh" <<'STUB'
#!/usr/bin/env bash
set -eu
if [[ ${1:-} == _preset_weights ]]; then
  [[ $# == 2 ]]
  if [[ $2 == cachyos ]]; then
    printf '%s\n' 'cachyos kernel=0 llvm=0 schbench=10 desktop=20 gaming=0 benchmarker=25 kbuild=15 fs=5 fio=5 network=2 nginx=3 ipc=3 mm=2 supertuxkart=10'
  else
    printf '%s 0 0 30 70 0\n' "$2"
  fi
  exit
fi
[[ $PWD == "$KERNEL_AUTOFDO_DIR" && $2 == --preset && $# == 3 ]]
VMLINUX="$PWD/vmlinux.unstripped"
LLVM_DIR="$HOME/clang24"
source ./config.conf
printf '%s\n' "$VMLINUX" "$LLVM_DIR" > "$TKG_TEST_DIR/autofdo-settings"
[[ $1 == check ]] && exit 0
if [[ $1 == workloads ]]; then
  [[ -f $TKG_AUTOFDO_OVERLAY/scripts/workloads.sh ]]
  [[ $BRAVE_BIN == "$TKG_TEST_DIR/bin/brave" ]]
  printf '%s\n' "$3" >> "$TKG_TEST_DIR/propeller-presets"
  exit
fi
[[ $1 == all ]]
if [[ $3 == cachyos ]]; then
  [[ $BRAVE_BIN == "$TKG_TEST_DIR/bin/brave" && -z ${TKG_AUTOFDO_PERF:-} ]] || exit 1
fi
if [[ ${TEST_PERF_WRAPPER:-} == 1 ]]; then
  perf record -e test -a -c 1 -o "$TKG_TEST_DIR/test.data" -- true
fi
printf '%s\n' "$3" >> "$TKG_TEST_DIR/presets"
[[ ${TEST_FAIL_UPSTREAM:-} != 1 ]] || exit 1
run=$(mktemp -d "$PWD/run path.XXXXXX")
label=$3
if [[ $label == development-release ]]; then
  label=development
  printf 'balanced\n' > "$run/hC-balanced.afdo"
fi
printf 'upstream metadata\n' > "$run/metadata.txt"
printf 'resolved settings\n' > "$run/config.conf"
printf 'weighted profile summary\n' > "$run/summary-$label.txt"
if [[ ${TEST_MISSING_PROFILE:-} != 1 ]]; then
  printf 'AutoFDO profile %s\n' "$label" > "$run/hC-$label.afdo"
fi
printf 'Run: %s\n' "$run"
[[ ${TEST_FAIL_BEFORE_FINISHED:-} != 1 ]] || exit 1
printf 'Finished: %s\n' "$run"
[[ ${TEST_FAIL_AFTER_PROFILE:-} != 1 ]] || exit 1
STUB
cat > "$test_dir/bin/uname" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "${TEST_KERNEL_RELEASE:-linux-tkg-training-test}"
STUB
cat > "$test_dir/bin/llvm-config" <<'STUB'
#!/usr/bin/env bash
[[ $1 == --prefix ]] && printf '%s\n' "$TEST_LLVM_PREFIX"
STUB
cat > "$test_dir/bin/sudo" <<'STUB'
#!/usr/bin/env bash
if [[ $1 == -A ]]; then
  shift
  if [[ $1 == -b ]]; then
    shift
    "$@" &
    exit
  fi
  exec "$@"
fi
printf '%s\n' "$*" >> "$TKG_TEST_DIR/sysctls"
STUB
cat > "$test_dir/bin/brave" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
cat > "$test_dir/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
exit 1
STUB
cat > "$test_dir/bin/rc-service" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$2" >> "$TKG_TEST_DIR/openrc-service"
exit 1
STUB
cat > "$test_dir/bin/ydotoold" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$TKG_TEST_DIR/ydotoold-args"
socket=
for arg; do
  case "$arg" in
    --socket-path=*) socket=${arg#*=} ;;
  esac
done
exec python3 - "$socket" <<'PY'
import socket
import sys
import time

sock = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
sock.bind(sys.argv[1])
time.sleep(30)
PY
STUB
cat > "$test_dir/bin/ydotool" <<'STUB'
#!/usr/bin/env bash
python3 - "$YDOTOOL_SOCKET" <<'PY'
import socket
import sys

sock = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
sock.connect(sys.argv[1])
PY
STUB
cat > "$test_dir/bin/git" <<'STUB'
#!/usr/bin/env bash
# The upstream adapter itself is exercised against hC-AutoFDO.
[[ $# == 5 && $1 == -C && -f $2/autofdo.sh && $3 == apply && $4 == --no-index && -f $5 ]]
STUB
cat > "$test_dir/bin/readelf" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  -n) printf 'Build ID: %s\n' "${TEST_BUILD_ID:-abcd}" ;;
  -SW) printf '  [ 8] .llvm_bb_addr_map PROGBITS 0000 000200 %s 00 L 1 0 1\n' "${TEST_MAP_SIZE:-000001}" ;;
  *) exit 1 ;;
esac
STUB
cat > "$test_dir/bin/perf" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  --version) echo 'test perf' ;;
  buildid-list) echo abcd ;;
  record)
    printf '%s\n' "$*" >> "$TKG_TEST_DIR/perf-record-args"
    while [[ $1 != -- ]]; do
      if [[ $1 == -o ]]; then
        datafile="$2"; shift
      elif [[ $1 == -c ]]; then
        period="$2"; shift
      fi
      shift
    done
    shift
    name="${datafile##*/}"
    printf '%s %s\n' "$name" "$period" >> "$TKG_TEST_DIR/recordings"
    printf 'test data\n' > "$datafile"
    if [[ $name == propeller.data ]]; then
      # perf can succeed even when a recorded workload exits unsuccessfully.
      "$@" || exit 0
    fi
    ;;
  script)
    if [[ ${3##*/} != "${TEST_EMPTY_RECORD:-}" ]]; then
      for _ in {1..4}; do
        printf '  K     ffffffff8888  0xffffffff1234/0xffffffff4567/P/-/-/0/COND/-\n'
      done
    fi
    ;;
  *) exit 1 ;;
esac
STUB
cat > "$test_dir/bin/propeller" <<'STUB'
#!/usr/bin/env bash
if [[ $1 == --helpfull ]]; then
  if [[ ${TEST_LEGACY:-} == 1 ]]; then
    echo '--format --out --propeller_symorder'
  else
    echo '--cc_profile --ld_profile'
  fi
  exit 1
fi
printf '%s\n' "$*" >> "$TKG_TEST_DIR/conversions"
for arg; do
  case $arg in
    --cc_profile=*|--out=*) printf '%s\n' "${TEST_CC_PROFILE:-!example}" > "${arg#*=}" ;;
    --ld_profile=*|--propeller_symorder=*) printf 'example\n' > "${arg#*=}" ;;
  esac
done
STUB
cat > "$test_dir/external workload" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$@" >> "$TKG_TEST_DIR/workload"
STUB
chmod +x "$KERNEL_AUTOFDO_DIR/autofdo.sh" "$test_dir/bin/"* "$test_dir/external workload"

run() {
  "$recorder" "$@" > "$test_dir/output" 2>&1 || { cat "$test_dir/output"; fail "$*"; }
  [[ -z $(ls -A "$TMPDIR") ]] || fail "recorder left temporary files"
}
run_fail() {
  local error="$1"
  shift
  if "$recorder" "$@" > "$test_dir/output" 2>&1; then
    fail "expected failure: $error"
  fi
  grep -qF "$error" "$test_dir/output" || { cat "$test_dir/output"; fail "$error"; }
  [[ -z $(ls -A "$TMPDIR") ]] || fail "failed recorder left temporary files"
}

VMLINUX="" "$workload" --prepare
config="$KERNEL_AUTOFDO_DIR/config.conf"
[[ -s $config && ! -e $test_dir/autofdo-settings ]] || fail "AutoFDO preparation invoked the recorder"
config_before=$(cksum < "$config")
grep -qF 'DISABLE_IDLE_POLLING=true' "$config" ||
  fail "AutoFDO idle POLL setting"
VMLINUX="" TEST_KERNEL_RELEASE=booted-training "$workload" check --preset balanced
[[ $(< "$test_dir/autofdo-settings") == $'/lib/modules/booted-training/build/vmlinux\n'"$TEST_LLVM_PREFIX" ]] ||
  fail "AutoFDO default image or system LLVM prefix"

mkdir -p "$test_dir/runtime"
python3 - "$test_dir/runtime/.ydotool_socket" <<'PY'
import socket
import sys

sock = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
sock.bind(sys.argv[1])
sock.close()
PY
XDG_RUNTIME_DIR="$test_dir/runtime" YDOTOOL_SOCKET="$test_dir/runtime/.ydotool_socket" \
  "$workload" workloads --preset balanced
[[ $(< "$test_dir/openrc-service") == status ]] ||
  fail "OpenRC ydotool status check"
grep -qE -- '--socket-own=[0-9]+:[0-9]+' "$test_dir/ydotoold-args" ||
  fail "ydotoold socket ownership"
[[ ! -S "$test_dir/runtime/.ydotool_socket" ]] || fail "OpenRC ydotool socket was left behind"
[[ ! -e "$test_dir/runtime/.ydotoold.pid" ]] || fail "ydotoold pid file was left behind"
: > "$test_dir/propeller-presets"

export TEST_PERF_WRAPPER=1
run autofdo
unset TEST_PERF_WRAPPER
grep -qF 'record -z -m 1024' "$test_dir/perf-record-args" ||
  fail "AutoFDO perf record arguments"
[[ $(< "$test_dir/autofdo-settings") == "$VMLINUX"$'\n'"$TEST_LLVM_PREFIX" ]] ||
  fail "AutoFDO image override"
[[ $(< "$PROFILE_DIR/tkg.afdo") == 'AutoFDO profile balanced' ]] || fail "default profile"
[[ ! -e $test_dir/sysctls ]] || fail "AutoFDO invoked the TkG recorder"
[[ $(< "$test_dir/recordings") == 'test.data 1' ]] || fail "AutoFDO perf wrapper"
: > "$test_dir/recordings"
[[ ! -e $PROFILE_DIR/tkg.afdo.meta ]] || fail "AutoFDO created metadata"
[[ ! -e $PROFILE_DIR/autofdo ]] || fail "AutoFDO created a backup archive"

TEST_LLVM_PREFIX="$llvm_slot" run autofdo development-release
[[ $(< "$test_dir/autofdo-settings") == "$VMLINUX"$'\n'"$llvm_slot" ]] ||
  fail "AutoFDO selected LLVM slot"
[[ $(cksum < "$config") == "$config_before" ]] || fail "AutoFDO rewrote the config"
[[ $(< "$PROFILE_DIR/tkg.afdo") == 'AutoFDO profile development' ]] || fail "release profile"
[[ $(< "$test_dir/presets") == $'balanced\ndevelopment-release' ]]

run autofdo cachyos
[[ $(< "$PROFILE_DIR/tkg.afdo") == 'AutoFDO profile cachyos' ]] || fail "CachyOS profile"

TEST_FAIL_AFTER_PROFILE=1 run autofdo balanced
[[ $(< "$PROFILE_DIR/tkg.afdo") == 'AutoFDO profile balanced' ]] ||
  fail "completed profile was not installed after upstream error"
if compgen -G "$PROFILE_DIR/tkg.afdo.bak.*" >/dev/null; then
  fail "AutoFDO created a backup"
fi

TEST_FAIL_BEFORE_FINISHED=1 run autofdo balanced
[[ $(< "$PROFILE_DIR/tkg.afdo") == 'AutoFDO profile balanced' ]] ||
  fail "completed profile was not installed without Finished line"

custom_dir="$test_dir/custom autofdo"
mkdir -p "$custom_dir"
cp -- "$KERNEL_AUTOFDO_DIR/autofdo.sh" "$custom_dir/"
printf 'VMLINUX=/custom/vmlinux\nLLVM_DIR=/custom/llvm\n' > "$custom_dir/config.conf"
custom_before=$(cksum < "$custom_dir/config.conf")
KERNEL_AUTOFDO_DIR="$custom_dir" "$workload" --prepare
KERNEL_AUTOFDO_DIR="$custom_dir" "$workload" check --preset balanced
[[ $(< "$test_dir/autofdo-settings") == $'/custom/vmlinux\n/custom/llvm' ]] ||
  fail "AutoFDO custom settings"
[[ $(cksum < "$custom_dir/config.conf") == "$custom_before" ]] || fail "custom config was overwritten"

before=$(cksum < "$PROFILE_DIR/tkg.afdo")
TEST_FAIL_UPSTREAM=1 run_fail 'hC-AutoFDO failed' autofdo
TEST_MISSING_PROFILE=1 run_fail 'did not produce the merged profile' autofdo
KERNEL_AUTOFDO_DIR="$test_dir/missing" run_fail 'Set KERNEL_AUTOFDO_DIR' autofdo
[[ $(cksum < "$PROFILE_DIR/tkg.afdo") == "$before" ]] || fail "failure replaced installed profile"

run propeller
run propeller --preset interactive
run propeller --preset cachyos
[[ $(< "$test_dir/propeller-presets") == $'balanced\ninteractive\ncachyos' ]] || fail "Propeller preset selection"
[[ $(< "$test_dir/recordings") == $'preflight.data 12345\npropeller.data 12345\npreflight.data 12345\npropeller.data 12345\npreflight.data 12345\npropeller.data 12345' ]] ||
  fail "unexpected preset recordings"
: > "$test_dir/recordings"

# The Propeller entry point runs just the workload, with one recording plus preflight.
KERNEL_AUTOFDO_DIR="$test_dir/missing" run propeller -- "$test_dir/external workload" "argument with spaces"
[[ $(< "$test_dir/workload") == 'argument with spaces' ]] || fail "lost workload arguments"
[[ $(< "$test_dir/recordings") == $'preflight.data 12345\npropeller.data 12345' ]] || fail "unexpected recordings"
cc="$PROFILE_DIR/tkg-propeller_cc_profile.txt"
ld="$PROFILE_DIR/tkg-propeller_ld_profile.txt"
meta="$PROFILE_DIR/tkg-propeller.meta"
[[ -s $cc && -s $ld ]] || fail "missing Propeller output"
grep -qx 'vmlinux_build_id=abcd' "$meta"
grep -q 'propeller duration_seconds=.*branch_stack_samples=4' "$meta"
(cd -- "$PROFILE_DIR" && tail -n2 "$meta" | sha256sum -c - >/dev/null)
[[ $(tail -n1 "$test_dir/sysctls") == *kernel.kptr_restrict=*kernel.perf_event_paranoid=* ]] ||
  fail "perf sysctls were not restored"

TEST_LEGACY=1 PROPELLER_CMD='true' run propeller
grep -q -- '--format=propeller .*--propeller_symorder=' "$test_dir/conversions"
before=$(cksum < "$cc")
TEST_BUILD_ID=bad run_fail 'VMLINUX does not match' propeller -- true
TEST_MAP_SIZE=000000 run_fail 'non-empty .llvm_bb_addr_map' propeller -- true
TEST_EMPTY_RECORD=propeller.data run_fail 'need at least 3' propeller -- true
run_fail 'The Propeller workload did not complete' propeller -- false
TEST_CC_PROFILE='malformed' run_fail 'must produce usable' propeller -- true
printf 'CONFIG_AUTOFDO_CLANG=y\n' > "$test_dir/.config"
run_fail 'Boot the Propeller training kernel' propeller -- true
[[ $(cksum < "$cc") == "$before" ]] || fail "failure replaced installed Propeller profile"

printf 'Training integration tests passed.\n'
