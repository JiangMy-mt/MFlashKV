#pragma once
#include "musa.hpp"
#include <cstdint>
#include <musa_runtime_api.h>
#include <type_traits>

namespace mflashkv::musa {

struct LocalLinkState {
    LinkLifecycle lifecycle = LinkLifecycle::Empty;
    uint32_t fault = 0;
    uint32_t depth = 0;
    uint32_t buffer_kind = 0;
    uint32_t ssd_id = 0;
    LinkStatistics statistics{};
};
static_assert(std::is_trivially_copyable_v<LocalLinkState>);

struct LocalLink;

struct LocalLinkOptions {
    const char* target_device = "/dev/mflashkv_target";
    int gpu = 0;
    uint32_t index = 0;
    uint32_t qid = 1;
    uint64_t first_block = 0;
    uint64_t block_count = 0; // 0 => full remaining namespace capacity
    uint32_t ssd_id = 0;
    uint32_t max_polls = 20000000;
};

// Claim a local TRANSPORT=local NVMe queue pair (supports both DRAM and HBM IPC targets).
// Local requests use application GPU addresses directly with IoRequest::lkey == 0.
[[nodiscard]] int open_local_link(const LocalLinkOptions& opts, LocalLink** out);
[[nodiscard]] IoLinkDevice* local_device_handle(LocalLink* link);
[[nodiscard]] int query_local_link_state(const LocalLink* link, LocalLinkState* out);

// Caller must retire/destroy any external MUSA Graphs referencing this link and
// wait for all in-flight stream submissions to complete before calling close_local_link.
[[nodiscard]] int close_local_link(LocalLink** link);

[[nodiscard]] int submit_local_batches(const IoBatch* d_batches, uint32_t num_batches,
                                       musaStream_t stream, Operation op);
[[nodiscard]] int finish_local_batches(const IoBatch* d_batches, uint32_t num_batches,
                                       musaStream_t stream, ReadPolicy policy = ReadPolicy::Fused);

} // namespace mflashkv::musa
