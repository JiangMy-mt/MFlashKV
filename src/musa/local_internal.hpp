#pragma once
#include "mflashkv/musa_local.hpp"
#include "mflashkv/nvme.hpp"
#include "mflashkv/target_uapi.h"
#include <cstdint>

namespace mflashkv::musa::detail {

struct alignas(64) LocalDeviceLink : public IoLinkDevice {
    // Geometry
    uint32_t nsid;
    uint32_t qid;
    uint32_t depth;
    uint32_t lba_bytes;
    uint32_t lbas_per_block;
    uint32_t ssd_id;
    uint32_t buffer_kind; // MFLASHKV_BUFFER_DRAM or MFLASHKV_BUFFER_HBM
    uint32_t max_polls;
    uint64_t first_block;
    uint64_t block_count;

    // Device-accessible mapped addresses
    uint64_t sq_addr;
    uint64_t cq_addr;
    uint64_t data_addr;
    uint64_t sqdb_addr;
    uint64_t cqdb_addr;

    // SSD-visible DMA addresses of each 4 KiB slot
    uint64_t data_dma[MFLASHKV_DEPTH];

    // Ring & in-flight wave state
    uint32_t sq_tail;
    uint32_t cq_head;
    uint16_t next_cid;
    uint8_t cq_phase;
    uint8_t wave_pending;

    uint32_t wave_op;
    uint32_t wave_count;
    uint32_t wave_total;
    uint16_t wave_base_cid;
    uint16_t pad0;
    uint32_t fault;
    uint32_t pad1;

    // For Layer-2 loopback UT (0 = real hardware doorbell, 1 = software mock CQE)
    uint32_t mock_mode;
    uint32_t mock_inject_err_slot;
    uint16_t mock_inject_nvme_st;
    uint16_t mock_inject_bad_qid;
    uint64_t mock_disk_addr; // device memory backing mock disk if mock_mode == 1

    LinkStatistics stats;
};

int launch_local_submit(const IoBatch* d_batches, uint32_t num_batches, musaStream_t stream, Operation op);
int launch_local_finish(const IoBatch* d_batches, uint32_t num_batches, musaStream_t stream, ReadPolicy policy);

} // namespace mflashkv::musa::detail
