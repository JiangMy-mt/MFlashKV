# SSD target configuration

By default, `mflashkv_target.ko` manages the NVMe controller directly and needs exclusive access to an offline device. Before takeover, run `getconf PAGESIZE` on the SSD host and confirm it reports 4096. Verify the PCI bus, device and function (BDF), serial number and all namespaces on the controller. Check for active mounts, swap and other users, and record the native driver binding. Unbinding the native driver removes filesystem access through this controller. For [Shared mode](#shared-mode), leave the native driver bound.

The root README walks through target setup, endpoint exchange, block I/O and shutdown for the [CUDA](../README.md#cuda), [HIP](../README.md#hip), [MUSA](../README.md#musa) and [Ascend](../README.md#ascend) examples.

## Exclusive controller parameters

| Parameter | Behavior |
|---|---|
| `bdfs`, `serials` | Entries at the same index identify one controller. The module accepts up to eight PCIe NVMe controllers and uses namespace ID (NSID) 1. |
| `vendor_ids` | Optional filter for all selected controllers. Omit it to allow any NVMe vendor, or supply up to 16 comma-separated PCI vendor IDs at module load. For example, `vendor_ids=0x144d,0x1cc4` allows only those two vendors. |
| `queue_depth`, `queue_depths` | The default depth is 256. Use the per-QID list to override individual depths. `queue_count` selects 1–160 NVMe I/O queue pairs per controller (default 160). The controller must support that count and the maximum configured depth. |

Each NVMe QID serves one initiator. The default verbs build supports local CUDA or MUSA access and RoCE from CUDA, HIP or MUSA. `TRANSPORT=local` omits the verbs dependency. All builds use `target_ctl stop INDEX` after the initiators exit. Endpoint files contain access keys and must stay private.

All transports allocate DRAM data slots in physically contiguous chunks of up to 1 MiB, preferring the SSD's NUMA node. Each chunk has one SSD DMA mapping and holds up to 256 consecutive 4 KiB slots. Queue memory is sized separately for each QID. Setup returns `ENOMEM` if a contiguous allocation fails and `EOPNOTSUPP` if the SSD mapping requires host synchronization.

| | CUDA, HIP and MUSA / verbs | Ascend / URMA |
|---|---|---|
| Build | `make target TRANSPORT=verbs` | `make target TRANSPORT=urma` |
| `hca` | `mlx5` RoCEv2 NIC on the SSD host | CPU URMA device that exports all target segments on the Ascend host |
| Endpoint selector | `gid_index` and `port` on that NIC | `urma_eid` on that CPU device |
| Queues and data slots | DRAM or GPU HBM. MUSA RoCE defaults to DRAM; HBM is experimental. | DRAM at queue depth 256 for the AIV initiator |
| Connect | `target_ctl prepare`, exchange peer files, `target_ctl connect` | `target_ctl prepare-urma`, open the exported endpoint on the same host |

## CUDA / local

A trusted initiator with `CAP_SYS_RAWIO` claims one QID per open file. In Exclusive mode with verbs enabled, another QID on the same controller can serve a RoCE initiator. Close all local links before stopping the target. The doorbell mapping covers whole PCI BAR pages, which may include neighboring QIDs. The target owns the SSD DMA mappings for its DRAM or HBM slots. See the [local SSD example](../README.md#local-ssd) for setup and teardown.

With DRAM staging, the target maps all data slots in order into one virtual address range. CUDA registers that range once per link and maps the queues separately.

### Shared mode

This experimental option supports CUDA Local with DRAM slots on one PCIe NVMe controller. See the [Shared example](../README.md#shared-local-ssd). Build the module and CUDA library from the same revision. Use `SHARED=1` and `TRANSPORT=local` or `TRANSPORT=verbs` for the module. Loading with `shared=/dev/nvme0n1p2` selects Shared mode. Loading with `bdfs` and `serials` retains Exclusive mode.

- Build on the target host with x86-64 Linux 5.15 or 6.8, matching headers and the native `nvme` module loaded. The build uses `bpftool` and `/sys/kernel/btf/nvme` to obtain the driver's private queue layout. Rebuild after changing the kernel or driver.
- Provide a dedicated, unmounted NVMe partition with a 4 KiB-aligned start. The module opens the partition exclusively and uses its start and size to define the available range. Keep other raw users off that partition and leave the partition table unchanged during the session.
- Use a disposable test controller and trusted clients only. MFlashKV enforces partition bounds in software. Direct access to the queues and BAR grants controller-wide privileges.
- Set `nvme.poll_queues=N` at boot. Shared borrows all poll queues Linux creates on the selected controller (1–160). The controller's namespaces share these queues. IRQ queues remain available for ordinary filesystem I/O.
- Stop other polling clients across all namespaces before loading the module. Shared disables block-layer polling until STOP. On Linux 6.8, NVMe `io_uring` passthrough with `IOPOLL` can still select a borrowed queue. Keep the namespace layout, driver binding and `io_poll` settings unchanged during the session.
- Use ordinary 64-byte SQ entries, host-memory queues and MMIO doorbells. CMB queues and doorbell buffers are unsupported.
- Shared reads the native queue count and depth from Linux. The CUDA build's `DEPTH` must cover the actual depth, up to 2048. At depth 1024, each link can issue 1023 requests per wave and uses 4 MiB of DRAM slots.

Finish every batch and close each link before `target_ctl stop 0`. STOP restores the original polling flags and releases the block device. If a client exits without returning the queue, STOP retains DMA memory and reports `EIO`. Avoid suspend, controller reset and device removal during a session. There is no automatic recovery. After a reset or lost queue, stop using the device and reboot the test host before reuse.

## CUDA, HIP and MUSA / verbs

The target uses OFED headers by default. Set `OFED=` to build against in-tree verbs headers. Supply `hca` (or `ssd_hcas`) and `gid_index` at module load for RoCE. Local access also works with both parameters omitted. `port` defaults to 1. On the initiator, CUDA and MUSA callers select the HCA and GID index. HIP callers select the HCA and rocm-xio chooses the GID on port 1.

| Parameter | Behavior |
|---|---|
| `path_mtu`, `traffic_class` | Set an MTU limit of 256, 512, 1024, 2048 or 4096 bytes. The default, 0, uses the local active MTU. CUDA and MUSA use the smaller of the initiator and target limits. HIP uses the initiator port's active MTU and rejects a lower target limit. Traffic class defaults to 0. |
| `rd_atomic` | Number of outstanding RDMA Read or Atomic operations per queue pair, from 1 to 16. Configure the same value on both ends. |
| `hbm` | The default, 0, places queues and data slots in DRAM. With `hbm=1`, import GPU DMA-BUFs on the SSD host for each QID in use. The SSD, NIC and GPU must support PCIe peer DMA on that platform. |

ABI version 6 carries the path MTU in a previously reserved field. Update both ends together and export fresh endpoint files. These files contain RDMA addresses and access keys for the connection. Transfer them over a controlled channel between the two hosts participating in the handshake. [Endpoint format](../include/mflashkv/target_uapi.h)

The verbs target maps each DRAM chunk for the RNIC and registers the chunks together as one data memory region.

For the verbs target, both `target_ctl prepare` and `target_ctl query` create endpoint files with mode 0600. If the QID was successfully prepared but the file write failed, export its current endpoint with `target_ctl query INDEX QID NEW_FILE`.

### Verbs target with HBM

For GPU-backed queues and slots, build with `make target-hbm` (CUDA) or `make target-hbm-musa` (MUSA) and add `hbm=1` when loading the module. Run `target/target_hbm "$TARGET_GPU" 0 1` (or `target/target_hbm_musa "$TARGET_GPU" 0 1` for MUSA local HBM) for QID 1 or omit the QID list to select all initialized queues on controller 0. Wait for `HBM READY` before opening the links. Local HBM access uses CUDA or MUSA IPC on that GPU. A DMA-BUF supplied without an IPC handle can serve a RoCE QID. If HBM queue creation times out or receives a mismatched admin completion, stop and reinitialize that controller before creating another queue on it.

### Experimental MUSA RoCE HBM

Run from the repository root. The target needs an S5000 GPU on a different PCIe root port from the SSD. Same-switch SSD-to-HBM writes have exhibited periodic corruption. The helper checks the runtime GPU BDF and the SSD against the topology gate; this does not certify the three-device data path.

1. On the target, build and run the **non-storage probe** while the native NVMe driver is still bound:

   ```sh
   make target-hbm-musa TRANSPORT=verbs
   tools/mflashkv_m4_two_node.sh probe-hbm "$SSD_BDF" "$HCA" "$GID_INDEX" "$TARGET_GPU"
   ```

   The probe exports one 8,552,448-byte allocation and registers three userspace DMA-BUF MRs on the NIC. It does not open the target, perform SSD DMA or exercise the kernel FastReg path. The target helper requires an active mlx5 port 1 and a RoCE v2 GID.

2. Only during an approved maintenance window, use a dedicated offline test SSD. For read verification, obtain a private, non-uniform reference of exactly 257 consecutive 4 KiB pages from namespace 1 starting at `BLOCK` **before** takeover. Keep that range unchanged. Verify the BDF and serial, then use `tools/mflashkv_safe_nvme.sh unbind` as root. The helper below never unbinds automatically. Give it a **nonexistent** directory under a trusted parent:

   ```sh
   sudo tools/mflashkv_m4_two_node.sh target-hbm "$SSD_BDF" "$SSD_SERIAL" "$HCA" "$GID_INDEX" "$TARGET_DIR" "$TARGET_GPU" 256
   ```

   This loads `hbm=1` for one QID and starts `target_hbm_musa --verbs` (DMA-BUF only, no IPC). Keep the target shell open. `HBM READY` only confirms the owner binding. PREPARE creates the NVMe queues and maps the same buffer for the NIC. Copy the newly exported `target.bin` securely to a fresh private initiator directory. Never publish endpoint files or reference data.

3. On the initiator use its own GPU, HCA and GID. Choose one operation per connection. For a single page replace `verify "$REFERENCE"` with `read`. Only `write "$INPUT_FILE"` overwrites a block; it requires a disposable block and exactly 4096 bytes of input.

   ```sh
   make -j4 musa musa-tests DEPTH=256
   tools/mflashkv_m4_two_node.sh init-hbm "$RUN_DIRECTORY" "$GPU" "$HCA" "$GID_INDEX" "$BLOCK" 256 verify "$REFERENCE"
   ```

   Transfer `peer.bin` back within 300 seconds, publishing it by rename after the copy. Check `state=2`, `buffer=hbm` and `registered_mrs=5` on the target (SQ, CQ, data and two doorbells) before pressing Enter on the initiator. `verify` is read-only: Pipelined and Fused graphs replay counts `0, 1, 16, 257, 1`, with reversed destinations, byte comparisons and checks on untouched pages. At depth 256 this includes a multi-wave read. Single-launch timings are diagnostics, not benchmark results. Use `target` and `init` without the target GPU argument for a fresh DRAM control run.

4. After the initiator exits, run `sudo target/target_ctl stop 0` in a second target shell. Wait for the owner to exit before `sudo rmmod mflashkv_target` and `sudo tools/mflashkv_safe_nvme.sh rebind "$SSD_BDF"`. If STOP fails, retain the owner and module and retry; do not force-unload. Check binding and serial after recovery. A setup error can leave the SSD unbound even when module cleanup succeeded.

## Ascend / URMA

Build against the UBCORE and UDMA headers and symbols from the running kernel. Configure `hca=UDMA_DEVICE urma_eid=EID`. Each queue uses the same CPU device and EID. This backend accepts DRAM allocations and rejects `hbm=1` and per-SSD `ssd_hcas`.

Export each QID to a new file with `target/target_ctl prepare-urma INDEX QID endpoint.bin`. The endpoint carries NVMe geometry, SSD DMA addresses and a UDMA segment EID, extent, token ID and token value. If the file write fails after the queue is prepared, stop and reinitialize the target before preparing that QID again. [URMA endpoint format](../include/mflashkv/urma_uapi.h)

The driver registers the DRAM buffers and `pci_iomap` mappings with UBCORE `non_pin=1` and a kernel context. SQ and payload segments allow reads and writes. CQ allows reads. Each doorbell has a logical extent of four bytes and allows reads and writes. **The hardware grant covers an entire page, including adjacent doorbells.** Give these tokens only to the trusted queue owner. STOP revokes segments before freeing queues or unmapping BAR. If revocation fails, the mappings stay live for recovery.
