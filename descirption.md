# Distributed RAM-over-InfiniBand (RoIB) Storage Architecture

_High-Performance, Volatile Tier-0 Block Storage for Virtualized and HPC Workloads_

---

## 1. Executive Summary

This document describes a **distributed, volatile block storage system** that aggregates DRAM from multiple commodity servers over a **dedicated InfiniBand (IB) network** using **RDMA** and **NVMe over Fabrics (NVMe-oF)**. The resulting storage volume appears as a local NVMe device to a master hypervisor or application server, delivering **microsecond-scale latency**, **multi-million IOPS**, and **tens of GB/s of aggregate bandwidth**—significantly outperforming even the fastest local Gen5 NVMe SSDs for random I/O workloads.

> **Primary Use Case**: Hosting **QCOW2 virtual machine disks** for performance-sensitive applications (databases, CI/CD runners, HPC tasks) where flash-based storage bottlenecks arise from random I/O amplification.

> **Key Limitation**: **Volatile by design**—data is lost on power loss, reboot, or network partition. Only suitable for ephemeral or runtime data.

---

## 2. System Architecture Overview

### 2.1 Logical Data Flow

```plaintext
+----------------+       +----------------+       +----------------+
|                |       |                |       |                |
|   VM (QEMU)    | ----> |  XFS on LVM    | ----> | /dev/nvmeXn1   |
|                |       |  (Striped LV)  |       | (Remote NVMe)  |
+----------------+       +----------------+       +----------------+
                                                           │
                                                           ▼
                                             +--------------------------+
                                             | NVMe-oF over RDMA (IB)   |
                                             +--------------------------+
                                                           │
                                                           ▼
                                   +---------------------------------------+
                                   | Slave 1      Slave 2      Slave 3 ... |
                                   | devdax → SPDK → IB HCA                |
                                   +---------------------------------------+
```

### 2.2 Physical Topology (Switchless, Point-to-Point)

For up to 5 slave nodes, a **switchless design** is cost-effective and low-latency:

```plaintext
        ┌─────────────┐
        │   Slave 1   │
        │  (256GB RAM)│
        └──────┬──────┘
               │ FDR IB (56Gbps)
               ▼
        ┌─────────────┐
        │   Slave 2   │          ┌───────────────────────┐
        │  (256GB RAM)│ ◄───────►│      MASTER NODE      │◄───────► ...
        └──────┬──────┘          │ (Hypervisor / Initiator)│
               │                 └───────────────────────┘
               ▼                         ▲
        ┌─────────────┐                  │ FDR IB (56Gbps)
        │   Slave 3   │                  │
        │  (256GB RAM)│                  │
        └─────────────┘                  │
                                         ▼
                                 ┌─────────────┐
                                 │   Slave N   │
                                 │  (256GB RAM)│
                                 └─────────────┘
```

> **Note**: Each slave connects **directly** to the master via a dedicated IB HCA and DAC/AOC cable. No IB switch is required for ≤5 slaves.

---

## 3. Hardware Specifications

| Component              | Recommendation                                                                      |
| ---------------------- | ----------------------------------------------------------------------------------- |
| **Master (Initiator)** | Dual-socket Xeon (e.g., E5 v3/v4 or newer), ≥512GB RAM, 1× ConnectX-3/4/5 per slave |
| **Slaves (Targets)**   | Single-socket Xeon, ≥256GB RAM, 1× ConnectX-3/4/5 HCA                               |
| **Network**            | InfiniBand FDR (56Gbps) or EDR (100Gbps); QSFP+ DAC (<5m) or AOC (>5m)              |
| **OS**                 | Linux with low-latency kernel                                                       |

---

## 4. Software Stack & Protocol Choices

The full stack is optimized for **kernel bypass** and **zero-copy I/O**:

```plaintext
[ Application: QEMU/KVM, DB, AI Framework ]
            │
[ Filesystem: XFS (mounted on striped LV) ]
            │
[ Volume Manager: LVM or mdadm RAID 0 ]
            │
[ NVMe Initiator: Linux kernel NVMe-oF (nvme-rdma) ]
            │
[ RDMA Transport: InfiniBand Verbs + RDMA CM ]
            │
[ HCA Driver: mlx5_core + OFED ]
            │
[ Network: InfiniBand FDR/EDR ]
            │
[ Slave: SPDK NVMe-oF Target → devdax → DRAM ]
```

---

## 5. Performance-Ordered Configuration Options

All options are ranked **from highest to lowest performance** based on latency, throughput, and CPU overhead.

### 5.1 Slave RAM Backend (How RAM is exposed)

| Rank  | Option              | Mechanism                         | Latency | Throughput | Notes                                                                                               |
| ----- | ------------------- | --------------------------------- | ------- | ---------- | --------------------------------------------------------------------------------------------------- |
| **1** | **`devdax` + SPDK** | `libnvdimm` → raw char dev → SPDK | ★★★     | ★★★        | **Best**. Direct memory mapping, no kernel block layer. Requires DAX-capable kernel and huge pages. |
| **2** | **`brd` ramdisk**   | Kernel `brd` module → `/dev/ramX` | ★★☆     | ★★☆        | Simpler. Still uses kernel block layer—adds ~1–2 μs overhead.                                       |
| **3** | **`tmpfs` + loop**  | File on tmpfs → loop device       | ★☆☆     | ★☆☆        | **Avoid in production**. Filesystem + loop overhead adds 5–10 μs. Only for prototyping.             |

> ✅ **Recommendation**: Use **`devdax` + SPDK** for production. Example:
>
> ```bash
> # On slave: create 256GB devdax device
> ndctl create-namespace --mode=devdax --size=256G --region=0
> # SPDK maps /dev/dax0.0 as NVMe namespace
> ```

---

### 5.2 NVMe-oF Target Implementation

| Rank  | Option                  | Type                   | Latency | CPU Use  | Notes                                                                             |
| ----- | ----------------------- | ---------------------- | ------- | -------- | --------------------------------------------------------------------------------- |
| **1** | **SPDK NVMe-oF Target** | Userspace, polled-mode | ★★★     | Very Low | **Best for performance**. Bypasses kernel entirely. Requires dedicated CPU cores. |
| **2** | **Kernel `nvmet`**      | In-kernel              | ★★☆     | Moderate | Simpler setup. Use for PoC or if SPDK is too complex.                             |

> ✅ **Recommendation**: **SPDK** for Tier-0 workloads.

---

### 5.3 Master-Side Aggregation (Combining Remote Devices)

| Rank  | Option             | Mechanism                  | Performance | Manageability | Notes                                                                |
| ----- | ------------------ | -------------------------- | ----------- | ------------- | -------------------------------------------------------------------- |
| **1** | **LVM Striping**   | `lvcreate --stripes=N`     | ★★★         | ★★★           | **Best balance**. High performance + live resize, snapshots.         |
| **2** | **`mdadm` RAID 0** | `mdadm --create --level=0` | ★★★         | ★★☆           | Slightly faster raw I/O in some benchmarks, but less flexible.       |
| **3** | **`mergerfs`**     | FUSE union filesystem      | ★☆☆         | ★★★           | **Not recommended**—no I/O parallelism; each file lives on one node. |

> ✅ **Recommendation**: **LVM striping** for production VM storage.

---

## 6. Performance Characteristics (Realistic Estimates)

| Metric                     | RoIB (5× slaves, SPDK + devdax) | Local Gen5 NVMe SSD | Local RAM Disk |
| -------------------------- | ------------------------------- | ------------------- | -------------- |
| **4K Random Read Latency** | **1.8 – 3.5 μs**                | 80 – 100 μs         | 0.5 – 0.8 μs   |
| **Sequential Bandwidth**   | **~32 GB/s (aggregate)**        | ~14 GB/s            | ~35 GB/s       |
| **4K Random Read IOPS**    | **6.0 – 7.5M**                  | 1.5 – 2.2M          | 1.8 – 2.1M     |
| **CPU Utilization**        | **<5%** (dedicated polling)     | 15–25%              | <5%            |
| **Max Capacity (Example)** | **1.28 TB** (5 × 256GB)         | 4 TB                | 160 GB         |

> 📌 **Latency Breakdown (RoIB)**:
>
> - Local RDMA stack: 200–300 ns
> - FDR network: 1,300–1,800 ns
> - Remote processing: 200–300 ns
> - DRAM access: 50–60 ns  
>   **Total: 1,800–3,500 ns**

---

## 7. Setup Workflow (Production-Grade)

### On Each Slave:

1. Allocate RAM as `devdax`:
   ```bash
   ndctl create-namespace --mode=devdax --size=256G
   ```
2. Configure SPDK NVMe-oF target to export `/dev/dax0.0`.
3. Bind SPDK to dedicated CPU cores; disable IRQ balancing.

### On Master:

1. Connect to all targets:
   ```bash
   nvme connect-all -t rdma
   ```
2. Create striped LVM:
   ```bash
   vgcreate vg_ram /dev/nvme[0-4]n1
   lvcreate -l 100%FREE -i 5 -I 1M vg_ram -n lv_striped
   ```
3. Format and mount:
   ```bash
   mkfs.xfs /dev/vg_ram/lv_striped
   mount -o nobarrier /dev/vg_ram/lv_striped /vmstore
   ```
4. Configure QEMU to use `/vmstore/*.qcow2`.

---

## 8. Failure Handling & Operational Notes

| Failure Mode         | Impact                           | Mitigation                                                    |
| -------------------- | -------------------------------- | ------------------------------------------------------------- |
| **Slave node crash** | ~20% capacity/IOPS loss (5-node) | Use **multipath I/O** for automatic failover (see `qwen.md`). |
| **IB link failure**  | Loss of one path                 | Multipath I/O reroutes traffic.                               |
| **Master crash**     | **Total service loss**           | Not recoverable—requires external HA (e.g., Pacemaker).       |
| **Power loss**       | **All data lost**                | Only store ephemeral data. Persist base images elsewhere.     |

> 🔧 **Critical Tuning**:
>
> - Disable transparent huge pages: `echo never > /sys/kernel/mm/transparent_hugepage/enabled`
> - Use NUMA binding for RAM disks
> - Tune `net.core.busy_poll`, `rq_affinity`, and IB MTU

---

## 9. When to Use This Architecture

| Workload Type            | Recommendation    | Why                                         |
| ------------------------ | ----------------- | ------------------------------------------- |
| **HFT / Sub-μs latency** | ❌ Local RAM disk | RoIB latency (1.8–3.5 μs) too high          |
| **Large VM clusters**    | ✅ **RoIB**       | Massive IOPS, scales beyond single-node RAM |
| **Enterprise DB (OLTP)** | ⚠️ Gen5 NVMe SSD  | Better persistence, adequate IOPS           |
| **AI/ML training data**  | ✅ **RoIB**       | High bandwidth, large capacity, volatile OK |

---

## 10. Conclusion

The **Distributed RAM-over-InfiniBand** architecture delivers **near-local RAM performance at scale**, making it ideal for **volatile, high-IOPS workloads** that exceed single-node memory capacity. By combining **SPDK**, **`devdax`**, **NVMe-oF over RDMA**, and **LVM striping**, it achieves a unique balance of performance, scalability, and manageability—while remaining cost-effective using commodity hardware.

> **Final Advice**: Start with a 2-node PoC using `brd` + `nvmet` for validation, then migrate to `devdax` + SPDK + LVM for production. Always pair with persistent storage for VM templates and backups.

## Links

- primary: <https://www.starwindsoftware.com/blog/nvme-part-1-linux-nvme-initiator-linux-spdk-nvmf-target/>
- <https://www.aarohlabs.com/blog/a-comprehensive-guide-to-spdk-installation-and-nvme-of-target-setup-3>
- <https://medium.com/@israelgeoffrey/step-by-step-guide-building-high-performance-software-defined-storage-with-spdk-nvme-of-and-spdk-743671404156>
