#include "local_internal.hpp"
#include "mflashkv/local_uapi.h"
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#include <memory>
#include <musa_runtime.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>
#include <vector>

namespace mflashkv::musa {

struct LocalMapping {
    void* host = nullptr;
    size_t bytes = 0;
    bool registered = false;
};

struct LocalLink {
    int gpu = 0;
    int target_fd = -1;
    LinkLifecycle lifecycle = LinkLifecycle::Empty;
    uint32_t depth = 0;
    uint32_t ssd_id = 0;
    uint32_t buffer_kind = MFLASHKV_BUFFER_DRAM;
    void* hbm_ipc_ptr = nullptr;
    detail::LocalDeviceLink* device = nullptr;
    std::vector<LocalMapping> mappings;
};

namespace {

int map_musa_err(musaError_t e) {
    if (e == musaSuccess)
        return 0;
    if (e == musaErrorMemoryAllocation)
        return -ENOMEM;
    if (e == musaErrorNotSupported)
        return -ENOTSUP;
    if (e == musaErrorInvalidDevice)
        return -ENODEV;
    return -EIO;
}

int map_local_region(LocalLink& l, off_t offset, size_t bytes, unsigned int flags, uint64_t* out_dev) {
    void* host = mmap(nullptr, bytes, PROT_READ | PROT_WRITE, MAP_SHARED, l.target_fd, offset);
    if (host == MAP_FAILED)
        return -errno;
    l.mappings.push_back({host, bytes, false});
    musaError_t rc = musaHostRegister(host, bytes, musaHostRegisterMapped | flags);
    if (rc != musaSuccess)
        return map_musa_err(rc);
    l.mappings.back().registered = true;
    void* dev = nullptr;
    rc = musaHostGetDevicePointer(&dev, host, 0);
    if (rc != musaSuccess)
        return map_musa_err(rc);
    *out_dev = reinterpret_cast<uintptr_t>(dev);
    return 0;
}

} // namespace

int open_local_link(const LocalLinkOptions& o, LocalLink** out) {
    if (!out || !o.target_device || !o.qid || o.qid > MFLASHKV_QPS || !o.max_polls)
        return -EINVAL;
    *out = nullptr;

    if (int rc = map_musa_err(musaSetDevice(o.gpu)))
        return rc;
    musaDeviceProp prop{};
    if (int rc = map_musa_err(musaGetDeviceProperties(&prop, o.gpu)))
        return rc;

    auto owner = std::make_unique<LocalLink>();
    LocalLink* l = owner.get();
    l->gpu = o.gpu;
    l->ssd_id = o.ssd_id;
    l->mappings.reserve(3);

    l->target_fd = open(o.target_device, O_RDWR | O_CLOEXEC);
    if (l->target_fd < 0)
        return -errno;
    l->lifecycle = LinkLifecycle::Prepared;

    auto fail_cleanup = [&](int rc) {
        LocalLink* p = owner.release();
        int crc = close_local_link(&p);
        if (crc == kProcessExitRequired) {
            // Retain mappings/fd in-process and require process exit before target STOP.
            return kProcessExitRequired;
        }
        return rc;
    };

    mflashkv_local_claim claim{};
    claim.target.index = o.index;
    claim.target.qid = o.qid;
    if (ioctl(l->target_fd, MFLASHKV_LOCAL_QUERY, &claim) != 0)
        return fail_cleanup(-errno);

    const auto& qe = claim.target.endpoint;
    if (qe.abi != MFLASHKV_ABI || !valid_queue_depth(qe.depth) || qe.buffer_slots != qe.depth ||
        qe.buffer_kind > MFLASHKV_BUFFER_HBM ||
        (qe.lba_bytes != 512 && qe.lba_bytes != 1024 && qe.lba_bytes != 2048 && qe.lba_bytes != 4096))
        return fail_cleanup(-EINVAL);

    const uint32_t lbas = kBlockBytes / qe.lba_bytes;
    const uint64_t total_blocks = qe.ns_blocks / lbas;
    if (o.first_block >= total_blocks || o.block_count > total_blocks - o.first_block)
        return fail_cleanup(-EINVAL);

    if (qe.buffer_kind == MFLASHKV_BUFFER_HBM) {
        if (std::memcmp(prop.uuid.bytes, claim.ipc.gpu_uuid, sizeof(prop.uuid.bytes)) != 0)
            return fail_cleanup(-EXDEV);
    }

    // Consume the QID via CLAIM
    if (ioctl(l->target_fd, MFLASHKV_LOCAL_CLAIM, &claim) != 0)
        return fail_cleanup(-errno);

    const auto& e = claim.target.endpoint;
    l->depth = e.depth;
    l->buffer_kind = e.buffer_kind;

    detail::LocalDeviceLink init{};
    init.nsid = e.nsid;
    init.qid = e.qid;
    init.depth = e.depth;
    init.lba_bytes = e.lba_bytes;
    init.lbas_per_block = lbas;
    init.ssd_id = o.ssd_id;
    init.buffer_kind = e.buffer_kind;
    init.max_polls = o.max_polls;
    init.first_block = o.first_block;
    init.block_count = o.block_count ? o.block_count : (total_blocks - o.first_block);
    init.cq_phase = 1;

    for (uint32_t i = 0; i < e.depth; ++i) {
        if (!e.data_dma[i] || (e.data_dma[i] & (kBlockBytes - 1)))
            return fail_cleanup(-EINVAL);
        init.data_dma[i] = e.data_dma[i];
    }

    // Map BAR0 Doorbell page via musaHostRegisterIoMemory
    uint64_t db_base = 0;
    if (int rc = map_local_region(*l, MFLASHKV_LOCAL_DB_OFFSET, e.sqdb.bytes, musaHostRegisterIoMemory, &db_base))
        return fail_cleanup(rc);
    init.sqdb_addr = db_base + e.sqdb.addr;
    init.cqdb_addr = db_base + e.cqdb.addr;

    const size_t sq_bytes = size_t(e.depth) * sizeof(nvme::Command);
    const size_t cq_bytes = size_t(e.depth) * sizeof(nvme::Completion);
    const size_t pool_bytes = size_t(e.depth) * kBlockBytes;

    if (e.buffer_kind == MFLASHKV_BUFFER_HBM) {
        musaIpcMemHandle_t handle{};
        static_assert(sizeof(handle) == sizeof(claim.ipc.ipc_handle), "MUSA IPC handle size mismatch");
        std::memcpy(&handle, claim.ipc.ipc_handle, sizeof(handle));
        void* hbm_ptr = nullptr;
        if (int rc = map_musa_err(musaIpcOpenMemHandle(&hbm_ptr, handle, musaIpcMemLazyEnablePeerAccess)))
            return fail_cleanup(rc);
        l->hbm_ipc_ptr = hbm_ptr;
        auto base = reinterpret_cast<uintptr_t>(hbm_ptr);
        init.sq_addr = base;
        init.cq_addr = base + MFLASHKV_SQ_BYTES;
        init.data_addr = base + MFLASHKV_QUEUE_BYTES;
    } else {
        uint64_t q_dev = 0, d_dev = 0;
        if (int rc = map_local_region(*l, MFLASHKV_LOCAL_QUEUE_OFFSET, sq_bytes + cq_bytes, 0, &q_dev))
            return fail_cleanup(rc);
        if (int rc = map_local_region(*l, MFLASHKV_LOCAL_DATA_OFFSET, pool_bytes, 0, &d_dev))
            return fail_cleanup(rc);
        init.sq_addr = q_dev;
        init.cq_addr = q_dev + sq_bytes;
        init.data_addr = d_dev;
    }

    if (int rc = map_musa_err(musaMalloc(&l->device, sizeof(init))))
        return fail_cleanup(rc);
    if (int rc = map_musa_err(musaMemcpy(l->device, &init, sizeof(init), musaMemcpyHostToDevice)))
        return fail_cleanup(rc);
    if (int rc = map_musa_err(musaDeviceSynchronize()))
        return fail_cleanup(rc);

    l->lifecycle = LinkLifecycle::Ready;
    *out = owner.release();
    return 0;
}

IoLinkDevice* local_device_handle(LocalLink* link) {
    return link ? static_cast<IoLinkDevice*>(link->device) : nullptr;
}

int query_local_link_state(const LocalLink* link, LocalLinkState* out) {
    if (!link || !out)
        return -EINVAL;
    *out = {};
    out->lifecycle = link->lifecycle;
    out->depth = link->depth;
    out->buffer_kind = link->buffer_kind;
    out->ssd_id = link->ssd_id;
    if (link->device) {
        if (int rc = map_musa_err(musaSetDevice(link->gpu)))
            return rc;
        detail::LocalDeviceLink snap{};
        if (int rc = map_musa_err(musaMemcpy(&snap, link->device, sizeof(snap), musaMemcpyDeviceToHost)))
            return rc;
        out->fault = snap.fault;
        out->statistics = snap.stats;
        if (snap.fault)
            out->lifecycle = LinkLifecycle::RecoveryRequired;
    }
    return 0;
}

int close_local_link(LocalLink** plink) {
    if (!plink)
        return -EINVAL;
    LocalLink* l = *plink;
    if (!l)
        return 0;

    l->lifecycle = LinkLifecycle::Closing;

    // 1. Ensure all GPU work touching mapped doorbells/queues/slots has stopped.
    //    If device sync fails, mappings and target_fd MUST remain alive until process exit.
    if (l->device) {
        if (musaSetDevice(l->gpu) != musaSuccess || musaDeviceSynchronize() != musaSuccess) {
            l->lifecycle = LinkLifecycle::RecoveryRequired;
            return kProcessExitRequired;
        }
        if (musaFree(l->device) != musaSuccess) {
            l->lifecycle = LinkLifecycle::RecoveryRequired;
            return kProcessExitRequired;
        }
        l->device = nullptr;
    } else if (!l->mappings.empty() || l->hbm_ipc_ptr) {
        if (musaSetDevice(l->gpu) != musaSuccess || musaDeviceSynchronize() != musaSuccess) {
            l->lifecycle = LinkLifecycle::RecoveryRequired;
            return kProcessExitRequired;
        }
    }

    // 2. Unregister MUSA host mappings and unmap VMAs before closing target_fd.
    //    On failure, keep *plink populated so caller retains ownership or exits on -EOWNERDEAD.
    while (!l->mappings.empty()) {
        auto& m = l->mappings.back();
        if (m.registered) {
            if (musaHostUnregister(m.host) != musaSuccess) {
                l->lifecycle = LinkLifecycle::RecoveryRequired;
                return kProcessExitRequired;
            }
            m.registered = false;
        }
        if (m.host) {
            if (munmap(m.host, m.bytes) != 0) {
                l->lifecycle = LinkLifecycle::RecoveryRequired;
                return kProcessExitRequired;
            }
            m.host = nullptr;
        }
        l->mappings.pop_back();
    }

    if (l->hbm_ipc_ptr) {
        if (musaIpcCloseMemHandle(l->hbm_ipc_ptr) != musaSuccess) {
            l->lifecycle = LinkLifecycle::RecoveryRequired;
            return kProcessExitRequired;
        }
        l->hbm_ipc_ptr = nullptr;
    }

    if (l->target_fd >= 0) {
        if (close(l->target_fd) != 0) {
            int err = -errno;
            l->lifecycle = LinkLifecycle::RecoveryRequired;
            return err ? err : -EIO;
        }
        l->target_fd = -1;
    }

    *plink = nullptr;
    delete l;
    return 0;
}

int submit_local_batches(const IoBatch* d_batches, uint32_t num_batches, musaStream_t stream, Operation op) {
    return detail::launch_local_submit(d_batches, num_batches, stream, op);
}

int finish_local_batches(const IoBatch* d_batches, uint32_t num_batches, musaStream_t stream, ReadPolicy policy) {
    return detail::launch_local_finish(d_batches, num_batches, stream, policy);
}

} // namespace mflashkv::musa
