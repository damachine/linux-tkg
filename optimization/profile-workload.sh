#!/usr/bin/env bash

# Optional training load for generate-profile.sh; does not collect profiles itself.
set -Eeuo pipefail

JOBS="${JOBS:-$(nproc)}"
WORKLOAD_DIR="${WORKLOAD_DIR:-${TMPDIR:-/tmp}}"
KERNEL_SOURCE="${KERNEL_SOURCE:-}"

work_dir=""
source_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"

_msg() {
  printf '==> %s\n' "$*"
}

_die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

_cleanup() {
  [[ -z $work_dir ]] || rm -rf -- "$work_dir"
}
trap _cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [[ ${1:-} == -h || ${1:-} == --help ]]; then
  cat <<EOF
Usage: $0

Run Git, source searches and sequential I/O training loads.
Install sysbench for CPU, memory and random I/O, python3 for TCP/UDP loopback,
and stress-ng for async I/O, IPC, scheduling and virtual memory workloads.
Set KERNEL_SOURCE to a clean kernel source tree to also build vmlinux with LLVM.
JOBS defaults to $(nproc); WORKLOAD_DIR defaults to ${TMPDIR:-/tmp}.
All generated files are removed on exit. Nothing is installed or downloaded.
EOF
  exit 0
fi

(( $# == 0 )) || _die "Unexpected arguments. See --help."
(( EUID != 0 )) || _die "Run this script as your normal user, not with sudo."
[[ $JOBS =~ ^[1-9][0-9]*$ ]] || _die "JOBS must be a positive number."
command -v git >/dev/null 2>&1 || _die "Required tool not found: git"
git -C "$source_dir" rev-parse --git-dir >/dev/null

if [[ -n $KERNEL_SOURCE ]]; then
  KERNEL_SOURCE="$(realpath "$KERNEL_SOURCE")"
  [[ -f $KERNEL_SOURCE/Makefile && -d $KERNEL_SOURCE/kernel ]] ||
    _die "KERNEL_SOURCE must point to a kernel source tree."
  [[ ! -e $KERNEL_SOURCE/.config && ! -d $KERNEL_SOURCE/include/config ]] ||
    _die "KERNEL_SOURCE must be clean for an out-of-tree build. Use a separate source tree."
  for tool in make clang ld.lld; do
    command -v "$tool" >/dev/null 2>&1 || _die "Required tool not found: $tool"
  done
fi

mkdir -p -- "$WORKLOAD_DIR"
WORKLOAD_DIR="$(cd -- "$WORKLOAD_DIR" && pwd -P)"
work_dir="$(mktemp -d "$WORKLOAD_DIR/tkg-workload.XXXXXX")"

_msg "Running kernel: $(uname -r)"
_msg "Running Git and recursive source searches"
git -C "$source_dir" log -n 200 --format=medium > "$work_dir/git.log"
git -C "$source_dir" diff --no-ext-diff --stat HEAD > "$work_dir/git.diff"
git -C "$source_dir" archive HEAD | tar -x -C "$work_dir"
grep -rIE 'CONFIG_|sched|KERNEL' -- "$work_dir" > /dev/null || [[ $? == 1 ]]

_msg "Writing and reading a 256 MiB test file"
dd if=/dev/zero of="$work_dir/io.data" bs=1M count=256 conv=fsync status=none
dd if="$work_dir/io.data" of=/dev/null bs=1M status=none

if command -v python3 >/dev/null 2>&1; then
  _msg "Running TCP and UDP loopback workloads"
  python3 - "$work_dir/io.data" <<'PY'
import socket
import sys
import time

loopback = ("127.0.0.1", 0)
block_size = 16 * 1024

with open(sys.argv[1], "rb") as data, socket.create_server(loopback) as listener, \
     socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as receiver, \
     socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sender:
    listener.settimeout(2)
    receiver.bind(loopback)
    receiver.settimeout(2)
    sender.connect(receiver.getsockname())
    deadline = time.monotonic() + 20
    while time.monotonic() < deadline:
        with socket.create_connection(listener.getsockname(), timeout=2) as client:
            peer, _ = listener.accept()
            with peer, client.makefile("rb") as stream:
                peer.settimeout(2)
                for _ in range(8):
                    client.sendall(b"x")
                    if peer.recv(1) != b"x":
                        raise RuntimeError("Incomplete TCP request")
                    if peer.sendfile(data, count=block_size) != block_size:
                        raise RuntimeError("Incomplete sendfile transfer")
                    if len(stream.read(block_size)) != block_size:
                        raise RuntimeError("Incomplete TCP response")
        sender.send(b"x")
        if receiver.recv(1) != b"x":
            raise RuntimeError("Incomplete UDP datagram")
PY
else
  _msg "python3 is not installed; skipping TCP and UDP loopback workloads"
fi

rm -- "$work_dir/io.data"

if command -v sysbench >/dev/null 2>&1; then
  _msg "Running Sysbench CPU and memory workloads"
  sysbench --time=60 --threads="$JOBS" cpu --cpu-max-prime=50000 run
  sysbench --threads="$JOBS" memory --memory-block-size=1M --memory-total-size=1G run
  sysbench --threads="$JOBS" memory --memory-block-size=1M --memory-total-size=1G \
    --memory-oper=read run

  _msg "Running Sysbench random read/write workload"
  (
    cd -- "$work_dir"
    fileio_args=(--file-num=4 --file-total-size=256M)
    sysbench "${fileio_args[@]}" fileio prepare
    sysbench "${fileio_args[@]}" --threads="$JOBS" --time=30 fileio \
      --file-test-mode=rndrw --file-block-size=4K run
    sysbench "${fileio_args[@]}" fileio cleanup
  )
else
  _msg "Sysbench is not installed; skipping CPU, memory and random I/O workloads"
fi

if command -v stress-ng >/dev/null 2>&1; then
  stress_args=(--temp-path "$work_dir" --timeout 60s --metrics-brief)
  _msg "Running Linux AIO, io_uring and splice workloads"
  stress-ng "${stress_args[@]}" --aiol 1 --io-uring 1 --io-uring-rand --splice 1

  _msg "Running local socket, IPC, scheduling and virtual memory workloads"
  stress-ng "${stress_args[@]}" --sockpair 1 --epoll 1 --epoll-domain unix \
    --pipe 1 --futex 1 --eventfd 1 --timerfd 1 --switch 1 --poll 1 \
    --mmap 1 --mmap-bytes 64M --fault 1 --vm 1 --vm-bytes 64M
else
  _msg "stress-ng is not installed; skipping async I/O, IPC, scheduling and virtual memory workloads"
fi

if [[ -n $KERNEL_SOURCE ]]; then
  _msg "Building a defconfig kernel from $KERNEL_SOURCE with $JOBS jobs"
  make -C "$KERNEL_SOURCE" O="$work_dir/kernel-build" LLVM=1 defconfig
  make -C "$KERNEL_SOURCE" O="$work_dir/kernel-build" LLVM=1 -j"$JOBS" vmlinux
else
  _msg "KERNEL_SOURCE is unset; skipping the kernel build"
fi

_msg "Training load finished"
