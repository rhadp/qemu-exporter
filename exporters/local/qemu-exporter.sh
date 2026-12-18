#!/usr/bin/env bash
#
# Run the qemu exporter on an Apple Silicon Mac: the local counterpart of
# exporters/qemu-exporter/stateful-set.yaml. The VM is the same (aarch64,
# 2 vCPUs, 4G, UEFI, ssh forwarded to 9022); QEMU runs with HVF instead of
# KVM/TCG. See README.md in this folder.
#
#   qemu-exporter.sh setup           build the venv (jumpstarter, rhas drivers, fls)
#   qemu-exporter.sh local [-- CMD]  run the VM with no cluster, in a `jmp shell`
#   qemu-exporter.sh run             register with the cluster and serve leases
#   qemu-exporter.sh delete          remove the exporter from the cluster

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../.." && pwd)

# Package sources, as in containers/qemu-exporter/Containerfile. With
# QEMU_EXPORTER_VERSION unset the rhas drivers are installed editable from
# this checkout; set it (e.g. to main) to install them from QEMU_EXPORTER_REPO.
JUMPSTARTER_REPO=${JUMPSTARTER_REPO:-https://github.com/mickume/jumpstarter}
JUMPSTARTER_VERSION=${JUMPSTARTER_VERSION:-develop}
QEMU_EXPORTER_REPO=${QEMU_EXPORTER_REPO:-https://github.com/rhadp/qemu-exporter}
QEMU_EXPORTER_VERSION=${QEMU_EXPORTER_VERSION:-}
FLASHER_VERSION=${FLASHER_VERSION:-0.4.1}
PYTHON_VERSION=${PYTHON_VERSION:-3.14}

# venv and generated exporter configs (which hold the exporter token)
WORK_DIR=${QEMU_EXPORTER_WORK_DIR:-$SCRIPT_DIR/.work}
VENV=$WORK_DIR/venv

JMP_NAMESPACE=${JMP_NAMESPACE:-auto-jumpstarter}
HOST_NAME=$(hostname -s | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9-' '-' | sed 's/-*$//')
EXPORTER_NAME=${EXPORTER_NAME:-qemu-local-$HOST_NAME}
# board-type=local, not the cluster's emulated/metal, so leases selecting
# cluster exporters never land on a laptop by accident
EXPORTER_LABELS=${EXPORTER_LABELS:-type=virtual device=qemu board-type=local host=$HOST_NAME}

QEMU_SMP=${QEMU_SMP:-2}
QEMU_MEM=${QEMU_MEM:-4G}
SSH_PORT=${SSH_PORT:-9022}

die() { echo "error: $*" >&2; exit 1; }
info() { echo "==> $*" >&2; }

usage() {
  sed -n '3,12s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"
  exit "${1:-0}"
}

check_host() {
  [ "$(uname -s)" = "Darwin" ] || die "this is the macOS exporter; on Linux use the container image"
  [ "$(uname -m)" = "arm64" ] || echo "warning: not Apple Silicon, the aarch64 VM will be emulated (TCG) and slow" >&2

  command -v qemu-system-aarch64 >/dev/null || die "qemu-system-aarch64 not found: brew install qemu"
  command -v qemu-img >/dev/null || die "qemu-img not found: brew install qemu"
  command -v xorriso >/dev/null || command -v mkisofs >/dev/null || command -v genisoimage >/dev/null ||
    die "no ISO tool for the cloud-init disk: brew install xorriso"

  # before anything touches the cluster, so a missing file never leaves a
  # half-made registration behind
  find_firmware
}

# Sets FW_CODE and FW_VARS to the EDK2 UEFI image and its NVRAM template.
# The dir is kept as <prefix>/share/qemu, not resolved into the versioned
# Cellar path. QEMU 11.2 renamed the template from edk2-arm-vars.fd to
# edk2-aarch64-vars.fd, so either name is accepted.
find_firmware() {
  local want=${QEMU_FIRMWARE_DIR:-$(dirname "$(command -v qemu-system-aarch64)")/../share/qemu} dir
  dir=$(cd "$want" 2>/dev/null && pwd) || die "QEMU data dir $want not found; set QEMU_FIRMWARE_DIR"

  FW_CODE=$dir/edk2-aarch64-code.fd
  [ -f "$FW_CODE" ] || die "UEFI firmware edk2-aarch64-code.fd not found in $dir; set QEMU_FIRMWARE_DIR"

  local vars
  for vars in edk2-aarch64-vars.fd edk2-arm-vars.fd; do
    if [ -f "$dir/$vars" ]; then
      FW_VARS=$dir/$vars
      return
    fi
  done
  die "UEFI NVRAM template (edk2-aarch64-vars.fd or edk2-arm-vars.fd) not found in $dir; set QEMU_FIRMWARE_DIR"
}

cmd_setup() {
  check_host
  command -v uv >/dev/null || die "uv not found: brew install uv"

  info "Creating $VENV (python $PYTHON_VERSION)"
  mkdir -p "$WORK_DIR"
  uv venv --clear --python "$PYTHON_VERSION" "$VENV"

  local drivers=()
  local pkg
  for pkg in rhas-driver-qemu rhas-driver-opendal rhas-driver-power; do
    if [ -n "$QEMU_EXPORTER_VERSION" ]; then
      drivers+=("git+${QEMU_EXPORTER_REPO}@${QEMU_EXPORTER_VERSION}#subdirectory=packages/$pkg")
    else
      drivers+=(-e "$REPO_ROOT/packages/$pkg")
    fi
  done

  info "Installing jumpstarter ($JUMPSTARTER_REPO@$JUMPSTARTER_VERSION) and the rhas drivers"
  VIRTUAL_ENV=$VENV uv pip install \
    "git+${JUMPSTARTER_REPO}@${JUMPSTARTER_VERSION}#subdirectory=python/packages/jumpstarter-all" \
    "${drivers[@]}"

  # the flasher runs `fls` from PATH; jmp is started with $VENV/bin first
  info "Installing fls $FLASHER_VERSION"
  local url=https://github.com/jumpstarter-dev/fls/releases/download/$FLASHER_VERSION/fls-aarch64-darwin
  local tmp=$WORK_DIR/fls-download
  rm -rf "$tmp" && mkdir -p "$tmp"
  curl -fsSL -o "$tmp/fls-aarch64-darwin" "$url"
  curl -fsSL -o "$tmp/fls-aarch64-darwin.sha256" "$url.sha256"
  (cd "$tmp" && shasum -a 256 -c fls-aarch64-darwin.sha256 >/dev/null) || die "fls checksum mismatch"
  install -m 0755 "$tmp/fls-aarch64-darwin" "$VENV/bin/fls"
  rm -rf "$tmp"

  info "Done: $VENV"
}

require_venv() {
  [ -x "$VENV/bin/jmp" ] || die "no venv at $VENV: run '$0 setup' first"
  export PATH="$VENV/bin:$PATH"

  # `jmp run` serves from a forked child (os.fork without exec). On macOS
  # gRPC's default c-ares resolver cannot reach a DNS server in that child
  # ("Could not contact DNS servers"); the native resolver (getaddrinfo, the
  # macOS system resolver) works there.
  export GRPC_DNS_RESOLVER=${GRPC_DNS_RESOLVER:-native}
}

require_cluster() {
  command -v oc >/dev/null || die "oc not found: brew install openshift-cli"
  oc whoami >/dev/null 2>&1 || die "not logged in to the cluster: oc login ..."
}

# write_config FILE [ENDPOINT TOKEN]: the exporter config from the
# StatefulSet, with macOS firmware paths. Without ENDPOINT/TOKEN it is a
# local-only config for `jmp shell --exporter-config`.
write_config() {
  local file=$1 endpoint=${2:-} token=${3:-}

  (
    umask 077
    {
      cat <<EOF
apiVersion: jumpstarter.dev/v1alpha1
kind: ExporterConfig
metadata:
  namespace: $JMP_NAMESPACE
  name: $EXPORTER_NAME
EOF
      if [ -n "$endpoint" ]; then
        cat <<EOF
endpoint: $endpoint
tls:
  ca: ''
  insecure: true
token: $token
EOF
      fi
      cat <<EOF
export:
  console:
    ref: qemu.console
  flasher:
    ref: qemu.flasher
  power:
    ref: qemu.power
  qemu:
    type: rhas_driver_qemu.driver.Qemu
    config:
      smp: $QEMU_SMP
      mem: $QEMU_MEM
      arch: aarch64
      default_partitions:
        OVMF_CODE.fd: $FW_CODE
        OVMF_VARS.fd: $FW_VARS
      hostfwd:
        ssh:
          hostport: $SSH_PORT
          guestport: 22
EOF
    } >"$file"
  )
}

cmd_local() {
  check_host
  require_venv
  [ "${1:-}" = "--" ] && shift

  local config=$WORK_DIR/$EXPORTER_NAME-local.yaml
  write_config "$config"
  info "Starting a local exporter shell (no cluster): $config"
  if [ "$#" -gt 0 ]; then
    exec jmp shell --exporter-config "$config" -- "$@"
  fi
  exec jmp shell --exporter-config "$config"
}

delete_exporter() {
  info "Deleting exporter '$EXPORTER_NAME' from namespace '$JMP_NAMESPACE'"
  oc delete exporters.jumpstarter.dev "$EXPORTER_NAME" -n "$JMP_NAMESPACE" \
    --ignore-not-found --request-timeout=20s || true
}

cmd_run() {
  check_host
  require_venv
  require_cluster
  mkdir -p "$WORK_DIR"

  local config=$WORK_DIR/$EXPORTER_NAME.yaml
  local created=$WORK_DIR/$EXPORTER_NAME.created.yaml

  # like the pod's start: drop a stale registration, then register afresh
  delete_exporter
  local label labels=()
  for label in $EXPORTER_LABELS; do labels+=(--label "$label"); done

  info "Creating exporter '$EXPORTER_NAME' ($EXPORTER_LABELS)"
  (umask 077 && jmp admin create exporter "$EXPORTER_NAME" -n "$JMP_NAMESPACE" "${labels[@]}" \
    --save --insecure-tls --nointeractive --out "$created")

  # like the pod's preStop: unregister when the exporter stops
  trap 'delete_exporter; rm -f "$config" "$created"' EXIT

  local token
  token=$(python -c 'import sys, yaml; print(yaml.safe_load(open(sys.argv[1]))["token"])' "$created")
  rm -f "$created"

  local endpoint="" tries=60
  while [ -z "$endpoint" ]; do
    [ "$tries" -gt 0 ] || die "exporter '$EXPORTER_NAME' got no endpoint within 60s"
    endpoint=$(oc get exporters.jumpstarter.dev "$EXPORTER_NAME" -n "$JMP_NAMESPACE" \
      -o jsonpath='{.status.endpoint}' 2>/dev/null || true)
    [ -n "$endpoint" ] || { sleep 1; tries=$((tries - 1)); }
  done

  write_config "$config" "$endpoint" "$token"

  info "Starting the exporter (endpoint $endpoint); Ctrl-C to stop and unregister"
  local rc=0
  jmp run --exporter-config "$config" || rc=$?
  exit "$rc"
}

cmd_delete() {
  require_cluster
  delete_exporter
  rm -f "$WORK_DIR/$EXPORTER_NAME.yaml" "$WORK_DIR/$EXPORTER_NAME.created.yaml"
}

case "${1:-}" in
  setup) shift; cmd_setup "$@" ;;
  local) shift; cmd_local "$@" ;;
  run) shift; cmd_run "$@" ;;
  delete) shift; cmd_delete "$@" ;;
  -h | --help | help) usage 0 ;;
  *) usage 1 ;;
esac
