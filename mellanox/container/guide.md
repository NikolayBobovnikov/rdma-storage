Great — you've provided **critical details** that change everything:

### 🔍 Key Observations

1. **Your card is `MCX314A-BCCT`** (as shown in `lspci -k` output).
2. The sysfs path shows **both `mlx4_core.eth.0` and `mlx4_core.ib.0`**, and even **`infiniband/` and `infiniband_verbs/` directories**.
3. This strongly suggests your **MCX314A-BCCT already has InfiniBand capability in hardware** — it’s just **configured in Ethernet mode by firmware**.

> ✅ **Good news**: The **MCX314A-BCCT is a known cross-flashable card** to **MCX354A-FCCT** (InfiniBand/40Gbps dual-port). Many users have successfully done this.

However, your `mstflint` is **segfaulting**, which points to **MFT version incompatibility with kernel 6.15** — not a hardware issue.

---

### 🛠️ Solution: Use Pre-Built `mstflint` Binary (Avoid Compilation)

Since building MFT 4.22.1 fails on kernel 6.15, **use a working static binary** instead.

#### Option 1: Use `mstflint` from an older distro (Docker)

Run a **Fedora 38 or Ubuntu 20.04 container** with MFT 4.22.1 preinstalled:

```bash
# Install Docker if not present
sudo dnf install docker
sudo systemctl start docker

# Run container with PCI access
sudo docker run --rm -it \
  --privileged \
  --network=host \
  -v /dev:/dev \
  -v /sys:/sys \
  -v $(pwd):/work \
  ubuntu:20.04 /bin/bash
```

Inside the container:
```bash
apt update
apt install -y wget pciutils

# Download MFT 4.22.1 for Ubuntu
wget https://www.mellanox.com/downloads/MFT/mft_4.22.1-406-1_amd64.deb
dpkg -i mft_4.22.1-406-1_amd64.deb

# Unbind driver on host first (from host shell)
echo 0000:01:00.0 | sudo tee /sys/bus/pci/devices/0000:01:00.0/driver/unbind

# Now in container:
mstflint -d 0000:01:00.0 ri /work/backup_01.bin
```

> This avoids kernel 6.15 incompatibility entirely.

---
