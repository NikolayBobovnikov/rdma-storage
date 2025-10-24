## Mellanox MFT on Fedora (kernel 6.15) — working setup

This document describes how we brought up Mellanox/NVIDIA MFT (Mellanox Firmware Tools) on a new Fedora system with a recent kernel when the stock installer failed to build its kernel module RPM.

### Context
- **OS**: Fedora (kernel `6.15.7-200.fc42.x86_64`)
- **Goal**: Use MFT tools (e.g., `mst`, `mstflint`) with working kernel access modules
- **Upstream packages**: `mft-4.22.1-526-x86_64-rpm.tgz`
- **Open-source drivers used**: `NNT-Linux-driver` and `mstflint` sources

### Problem symptoms
Running the vendor `install.sh` from the MFT RPM tarball failed while rebuilding the kernel SRPM:

```text
-I- Building the MFT kernel binary RPM...
-E- Failed to build the kernel MFT binary RPM from the sources RPM.
```

The build log showed:

```text
mst_pci_bc.c:6:10: fatal error: nnt_ioctl.h: No such file or directory
```

### Root cause
The installer rebuilds a kernel SRPM into a binary `kernel-mft` RPM using its own copy of sources. That copy expects internal headers like `nnt_ioctl.h` to be found via relative include paths. On newer kernels/build systems, the SRPM’s in-tree Makefiles don’t propagate the include path for `nnt_driver/` to the backward-compat modules (`mst_pci`, `mst_pciconf`), so the header isn’t found. Local fixes to our own checkout don’t affect the SRPM build.

### Solution overview (works on Fedora kernel 6.15)
1. Build the kernel modules directly from the open-source `NNT-Linux-driver` sources and install/load them.
2. Install only the MFT userland from the vendor tarball (skip its kernel build).

This avoids patching the vendor SRPM while producing compatible, working modules.

### Steps

#### 1) Build kernel modules from NNT-Linux-driver
- Path: `mellanox/tools/src/NNT-Linux-driver`
- Minor Makefile tweak: add an explicit include for the in-tree `nnt_driver` headers using compiler flags (we used `ccflags-y += -I$(src)/$(NNT_DRIVER_LOCATION)`).
- Build:

```bash
cd /home/nick/home/projects/my/ram-storage/mellanox/tools/src/NNT-Linux-driver
make
```

Expected artifacts:
- `mst_backward_compatibility/mst_pci/mst_pci.ko`
- `mst_backward_compatibility/mst_pciconf/mst_pciconf.ko`

Install and load the modules:

```bash
sudo install -D -m 0644 \
  /home/nick/home/projects/my/ram-storage/mellanox/tools/src/NNT-Linux-driver/mst_backward_compatibility/mst_pci/mst_pci.ko \
  /lib/modules/$(uname -r)/extra/mst_pci.ko

sudo install -D -m 0644 \
  /home/nick/home/projects/my/ram-storage/mellanox/tools/src/NNT-Linux-driver/mst_backward_compatibility/mst_pciconf/mst_pciconf.ko \
  /lib/modules/$(uname -r)/extra/mst_pciconf.ko

sudo depmod -a
sudo modprobe mst_pci
sudo modprobe mst_pciconf
```

Note on Secure Boot: if you get “Required key not available”, disable Secure Boot or sign the modules (MOK) before `modprobe`.

Optional: persist module loading across reboots

```bash
printf "mst_pci\nmst_pciconf\n" | sudo tee /etc/modules-load.d/mellanox-mst.conf
```

#### 2) Install MFT userland only

```bash
cd /home/nick/home/projects/my/ram-storage/mellanox/tools/bin/mft-4.22.1-526-x86_64-rpm
sudo ./install.sh --without-kernel
# fallback if needed:
# sudo dnf install -y ./RPMS/mft-4.22.1-526.x86_64.rpm ./RPMS/mft-autocomplete-4.22.1-526.x86_64.rpm
```

#### 3) Validate

```bash
sudo mst start
mstflint --version
sudo mst status
```

Example of a healthy `mst status`:

```text
MST modules:
------------
    MST PCI module loaded
    MST PCI configuration module loaded

MST devices:
------------
/dev/mst/mt4103_pciconf0         - PCI configuration cycles access.
... (one entry per device) ...
```

### Notes and tips
- The MFT userland version shown by `mstflint --version` may come from the system or from the vendor RPMs; if you need a specific binary, check `which mstflint` or use a full path.
- The vendor installer’s kernel SRPM rebuild is not required when you provide compatible modules yourself.
- Ensure kernel headers are installed for your running kernel: `sudo dnf install -y kernel-devel-$(uname -r) gcc make`

### Optional: Docker userland only
We prepared a container that installs MFT userland on Ubuntu 20.04 and exposes host devices. This is useful for isolated tooling, but kernel modules still need to be loaded on the host.

Build/run:

```bash
cd /home/nick/home/projects/my/ram-storage/mellanox/container
docker compose up -d --build
docker compose exec mellanox-mft bash
```

Inside the container:

```bash
/opt/mellanox/mft/bin/mstflint --version
mstflint -d <pci-addr> q
```

### Outcome
- `mst_pci` and `mst_pciconf` are loaded and device nodes are created under `/dev/mst/*`.
- `mstflint` and related tools operate normally on the adapters.
- No need to patch or rebuild the vendor SRPM on Fedora’s newer kernel.


