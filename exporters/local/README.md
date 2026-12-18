# Local qemu exporter (Apple Silicon Mac)

Runs the same QEMU VM as the OpenShift exporters
(`exporters/qemu-exporter/stateful-set.yaml`) on an Apple Silicon Mac: aarch64,
2 vCPUs, 4G memory, UEFI, guest ssh forwarded to `127.0.0.1:9022`, with the
`qemu`, `power`, `flasher` and `console` drivers. On the Mac, QEMU uses Apple's
Hypervisor.framework (`-accel hvf -cpu host`), so the VM runs at near-native
speed rather than under TCG emulation.

`qemu-exporter.sh` takes the place of the pod's scripts and image. It sets up a
venv in place of the container image, registers the exporter the way the pod's
start script does, and unregisters it on exit the way the `preStop` hook does.

## Prerequisites

```console
brew install qemu xorriso uv openshift-cli
```

- `qemu` provides `qemu-system-aarch64`, `qemu-img` and the EDK2 UEFI firmware
  (`share/qemu/edk2-aarch64-code.fd`, and `edk2-aarch64-vars.fd`, named
  `edk2-arm-vars.fd` before QEMU 11.2).
- `xorriso` builds the cloud-init disk (`mkisofs` or `genisoimage` also work).
- `uv` builds the venv; `oc` is needed only to register with a cluster.

## Setup

```console
exporters/local/qemu-exporter.sh setup
```

This creates `exporters/local/.work/venv` (git-ignored) with the same packages
as the container image. jumpstarter is installed from
`JUMPSTARTER_REPO@JUMPSTARTER_VERSION`, the `rhas-driver-*` packages are
installed editable from this checkout, and `fls` (the OCI flasher) is fetched
for `aarch64-darwin` and checked against its published checksum. Run `setup`
again to update. To install the drivers from git as the image does, set
`QEMU_EXPORTER_VERSION`, e.g. `QEMU_EXPORTER_VERSION=main`.

## Run without a cluster

```console
exporters/local/qemu-exporter.sh local
```

This serves the exporter in-process and opens a `jmp shell` against it, with
no controller or lease. Inside the shell:

```console
j flasher flash ./disk.qcow2   # or an oci:// image
j power on
j console                      # serial console
j qemu ssh                     # the guest's port 22, forwarded to SSH_PORT
j power off
```

Pass a command to run it instead of a shell:
`qemu-exporter.sh local -- python my_test.py`.

## Register with the cluster

```console
oc login ...
exporters/local/qemu-exporter.sh run
```

The current `oc` context must be allowed to create exporters in
`auto-jumpstarter`. `run` follows the pod's steps:

1. It deletes any stale exporter with this name.
2. It runs `jmp admin create exporter` with the labels.
3. It waits for `.status.endpoint`.
4. It writes the exporter config to `.work/<name>.yaml`, mode 600, since the
   config holds the token.
5. It runs `jmp run`.

When it stops (Ctrl-C), it deletes the exporter and the config again. If it
was killed before it could clean up, run
`exporters/local/qemu-exporter.sh delete`.

The exporter is labelled `type=virtual device=qemu board-type=local
host=<hostname>`. The cluster exporters use `board-type=emulated` or `metal`,
so a lease meant for them never lands on your Mac. To use this exporter, ask
for it by label, e.g. `jmp shell --selector board-type=local,host=<hostname>`.

## Configuration

Environment variables, with their defaults:

| Variable | Default | |
|---|---|---|
| `EXPORTER_NAME` | `qemu-local-<hostname>` | exporter name in the cluster |
| `EXPORTER_LABELS` | `type=virtual device=qemu board-type=local host=<hostname>` | space-separated `key=value` |
| `JMP_NAMESPACE` | `auto-jumpstarter` | namespace of the exporter objects |
| `QEMU_SMP` / `QEMU_MEM` | `2` / `4G` | VM size |
| `SSH_PORT` | `9022` | host port forwarded to the guest's port 22 |
| `QEMU_FIRMWARE_DIR` | `<qemu prefix>/share/qemu` | where the EDK2 `.fd` files are |
| `QEMU_EXPORTER_WORK_DIR` | `exporters/local/.work` | venv and generated configs |
| `JUMPSTARTER_REPO` / `JUMPSTARTER_VERSION` | `https://github.com/mickume/jumpstarter` / `develop` | as in the Containerfile |
| `QEMU_EXPORTER_REPO` / `QEMU_EXPORTER_VERSION` | `https://github.com/rhadp/qemu-exporter` / unset | unset: drivers from this checkout |
| `FLASHER_VERSION` | `0.4.1` | `fls` release |
| `PYTHON_VERSION` | `3.14` | venv Python |

To run several exporters on one Mac, give each its own `EXPORTER_NAME` and
`SSH_PORT`.

## Differences from the cluster exporters

- **Accelerator:** HVF on the Mac; KVM or TCG in the pod. A guest of another
  arch (e.g. `x86_64`) still runs under TCG.
- **DNS resolver:** the script sets `GRPC_DNS_RESOLVER=native`. `jmp run`
  serves from a forked child process, and on macOS gRPC's default c-ares
  resolver fails there with "Could not contact DNS servers", so the exporter
  never reaches the controller. Run `jmp` by hand on a Mac only with that
  variable set.
- **No vsock:** `vhost-vsock` is Linux-only. Nothing changes for clients:
  `j qemu ssh` uses the forwarded port, as it does with the cluster config.
- **No TPM by default:** same as the cluster config. For `tpm: true`, also
  `brew install swtpm`.
- **OCI credentials:** the pod authenticates to the cluster's internal
  registry with its service-account token. Locally, export `OCI_USERNAME` and
  `OCI_PASSWORD` for the registry you flash from. The internal registry's
  service address is not reachable from the Mac; use its external route.
