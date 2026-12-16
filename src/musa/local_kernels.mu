#include "local_internal.hpp"
#include "musa_arch.muh"
#include <cerrno>
#include <musa_runtime.h>

namespace mflashkv::musa::detail {
namespace {

constexpr uint32_t kCtaThreads = 256; // 256 * 16B (uint4) = 4096B (1 coalesced pass per page!)

// Vectorized 4 KiB page copy using all 256 CTA threads.
__device__ __forceinline__ void copy_page_cta(uint8_t* dst, const uint8_t* src) {
    if (((reinterpret_cast<uintptr_t>(dst) | reinterpret_cast<uintptr_t>(src)) & 15u) == 0u) {
        reinterpret_cast<uint4*>(dst)[threadIdx.x] = reinterpret_cast<const uint4*>(src)[threadIdx.x];
    } else {
        for (uint32_t i = threadIdx.x; i < kBlockBytes; i += kCtaThreads)
            dst[i] = src[i];
    }
}

// Software loopback simulator for Layer-2 Device UT (zero real NVMe needed).
__device__ void mock_complete_wave(LocalDeviceLink* d, Operation op, const IoRequest* reqs,
                                   uint32_t n, uint16_t base_cid) {
    auto* cq = reinterpret_cast<nvme::Completion*>(d->cq_addr);
    auto* slots = reinterpret_cast<uint8_t*>(d->data_addr);
    auto* disk = reinterpret_cast<uint8_t*>(d->mock_disk_addr);
    for (uint32_t i = 0; i < n; ++i) {
        if (op == Operation::Write) {
            copy_page_cta(disk + reqs[i].block_id * kBlockBytes, slots + i * kBlockBytes);
        } else {
            copy_page_cta(slots + i * kBlockBytes, disk + reqs[i].block_id * kBlockBytes);
        }
    }
    __syncthreads();
    if (threadIdx.x == 0) {
        uint32_t pos = d->cq_head;
        uint8_t ph = d->cq_phase;
        for (uint32_t idx = 0; idx < n; ++idx) {
            uint32_t i = n - 1 - idx; // out-of-order completion stress!
            uint16_t cid = nvme::advance_cid(base_cid, i);
            uint16_t st = uint16_t(ph);
            if (d->mock_inject_err_slot == i + 1u)
                st |= d->mock_inject_nvme_st;
            bool bad_qid = (d->mock_inject_bad_qid == 1u) ||
                           (d->mock_inject_bad_qid > 1u && idx == d->mock_inject_bad_qid - 1u);
            uint16_t qid = bad_qid ? uint16_t(d->qid + 9) : uint16_t(d->qid);
            nvme::Completion c{};
            c.sq_head = uint16_t(nvme::ring_advance(pos, 1u, d->depth));
            c.sq_id = qid;
            c.cid = cid;
            c.status = st;
            cq[pos] = c;
            pos = nvme::ring_advance(pos, 1u, d->depth);
            if (pos == 0)
                ph ^= 1u;
        }
        arch::system_fence();
    }
    __syncthreads();
}

__device__ bool submit_wave_cta(LocalDeviceLink* d, Operation op, const IoRequest* reqs,
                                IoStatus* results, uint32_t n, uint16_t* out_base_cid) {
    __shared__ uint32_t s_bad;
    if (threadIdx.x == 0)
        s_bad = 0;
    __syncthreads();

    for (uint32_t i = threadIdx.x; i < n; i += kCtaThreads) {
        if (reqs[i].block_id >= d->block_count || !reqs[i].address)
            atomicOr(&s_bad, 1u);
    }
    __syncthreads();
    if (s_bad) {
        for (uint32_t i = threadIdx.x; i < n; i += kCtaThreads)
            results[i] = {IoCode::NotCompleted, 0, 0, 0};
        return false;
    }

    auto* slots = reinterpret_cast<uint8_t*>(d->data_addr);
    if (op == Operation::Write) {
        for (uint32_t i = 0; i < n; ++i)
            copy_page_cta(slots + i * kBlockBytes, reqs[i].address);
    }

    auto* sq = reinterpret_cast<nvme::Command*>(d->sq_addr);
    const uint16_t base_cid = d->next_cid;
    const uint32_t tail0 = d->sq_tail;
    const uint32_t depth = d->depth;
    const uint8_t opcode = (op == Operation::Write) ? nvme::kWrite : nvme::kRead;

    for (uint32_t i = threadIdx.x; i < n; i += kCtaThreads) {
        const uint32_t pos = nvme::ring_advance(tail0, i, depth);
        nvme::Command cmd{};
        nvme::fill_rw(cmd, opcode, nvme::advance_cid(base_cid, i), d->nsid,
                      d->data_dma[i], d->first_block + reqs[i].block_id, d->lbas_per_block);
        sq[pos] = cmd;
        results[i] = {IoCode::Pending, 0, 0, 0};
    }
    __syncthreads();

    const uint32_t next_tail = nvme::ring_advance(tail0, n, depth);
    if (d->mock_mode) {
        if (threadIdx.x == 0) {
            d->sq_tail = next_tail;
            d->next_cid = nvme::advance_cid(base_cid, n);
            d->stats.nvme_submitted += n;
            ++d->stats.batches;
            ++d->stats.sq_doorbells;
        }
        __syncthreads();
        mock_complete_wave(d, op, reqs, n, base_cid);
    } else if (threadIdx.x == 0) {
        const uint32_t last_pos = nvme::ring_advance(tail0, n - 1u, depth);
        (void)arch::sq_readback_fence(sq + last_pos);
        arch::nvme_doorbell_32(d->sqdb_addr, next_tail);
        d->sq_tail = next_tail;
        d->next_cid = nvme::advance_cid(base_cid, n);
        d->stats.nvme_submitted += n;
        ++d->stats.batches;
        ++d->stats.sq_doorbells;
    }
    __syncthreads();
    *out_base_cid = base_cid;
    return true;
}

enum class WaveOutcome : uint32_t {
    Success = 0,
    NvmeError = 1,
    TransportError = 2,
};

template <bool Pipelined>
__device__ WaveOutcome drain_wave_cta(LocalDeviceLink* d, Operation op, const IoRequest* reqs,
                                      IoStatus* results, uint32_t n, uint16_t base_cid) {
    __shared__ uint32_t s_seen[64]; // 2048 bits
    __shared__ uint32_t s_ok[64];   // 2048 bits (confirmed Read slots awaiting Fused copy)
    __shared__ uint32_t s_ready_slots[256];
    __shared__ uint32_t s_ready_cnt;
    __shared__ uint32_t s_completed;
    __shared__ uint32_t s_nvme_err;
    __shared__ uint32_t s_fault;

    for (uint32_t i = threadIdx.x; i < 64u; i += kCtaThreads) {
        s_seen[i] = 0;
        s_ok[i] = 0;
    }
    if (threadIdx.x == 0) {
        s_completed = 0;
        s_nvme_err = 0;
        s_fault = 0;
    }
    __syncthreads();

    const auto* cq = reinterpret_cast<const nvme::Completion*>(d->cq_addr);
    const auto* slots = reinterpret_cast<const uint8_t*>(d->data_addr);
    const uint32_t depth = d->depth;
    const uint32_t qid = d->qid;
    const uint32_t max_polls = d->max_polls;
    uint32_t polls = max_polls;

    while (s_completed < n && !s_fault) {
        if (threadIdx.x == 0) {
            uint32_t batch_ready = 0;
            uint32_t head = d->cq_head;
            uint8_t phase = d->cq_phase;
            ++d->stats.cq_reads;

            while (s_completed < n && batch_ready < 256u) {
                const uint64_t hi = arch::cqe_load_hi64(cq + head);
                const uint16_t st = static_cast<uint16_t>(hi >> 48);
                if (static_cast<uint8_t>(st & 1u) != phase) {
                    if (batch_ready > 0)
                        break;
                    if (polls == 0) {
                        s_fault = 1;
                        break;
                    }
                    --polls;
                    continue;
                }
                polls = max_polls;
                const uint16_t sq_id = static_cast<uint16_t>((hi >> 16) & 0xFFFFu);
                const uint16_t cid = static_cast<uint16_t>((hi >> 32) & 0xFFFFu);
                const uint32_t slot = nvme::cid_slot(cid, base_cid);

                if (sq_id != qid || slot >= n || (s_seen[slot >> 5] & (1u << (slot & 31u)))) {
                    s_fault = 1;
                    break;
                }
                s_seen[slot >> 5] |= (1u << (slot & 31u));
                head = nvme::ring_advance(head, 1u, depth);
                if (head == 0)
                    phase ^= 1u;
                ++s_completed;

                const uint16_t code_bits = static_cast<uint16_t>(st >> 1);
                const uint8_t sc = static_cast<uint8_t>(code_bits & 0xFFu);
                const uint8_t sct = static_cast<uint8_t>((code_bits >> 8) & 0x07u);
                if (sc != 0 || sct != 0) {
                    results[slot] = {IoCode::NvmeError, sct, sc, 0};
                    s_nvme_err = 1;
                } else if (op == Operation::Read) {
                    // Never publish IoCode::Success until the 4 KiB page has been copied.
                    if constexpr (Pipelined)
                        s_ready_slots[batch_ready++] = slot;
                    else
                        s_ok[slot >> 5] |= (1u << (slot & 31u));
                } else {
                    results[slot] = {IoCode::Success, 0, 0, 0};
                }
            }
            d->cq_head = head;
            d->cq_phase = phase;
            s_ready_cnt = batch_ready;
        }
        __syncthreads();

        if constexpr (Pipelined) {
            if (op == Operation::Read && s_ready_cnt > 0) {
                for (uint32_t k = 0; k < s_ready_cnt; ++k) {
                    const uint32_t slot = s_ready_slots[k];
                    copy_page_cta(reqs[slot].address, slots + slot * kBlockBytes);
                }
                __syncthreads();
                for (uint32_t k = threadIdx.x; k < s_ready_cnt; k += kCtaThreads)
                    results[s_ready_slots[k]] = {IoCode::Success, 0, 0, 0};
                if (threadIdx.x == 0)
                    d->stats.data_reads += s_ready_cnt;
                __syncthreads();
            }
        }

        if (s_fault)
            break;
    }

    if (s_fault) {
        if (threadIdx.x == 0) {
            d->fault = 1;
            ++d->stats.failures;
        }
        for (uint32_t i = threadIdx.x; i < n; i += kCtaThreads) {
            if (results[i].code == IoCode::Pending)
                results[i] = {IoCode::TransportError, 0, 0, 0};
        }
        __syncthreads();
        return WaveOutcome::TransportError;
    }

    if constexpr (!Pipelined) {
        if (op == Operation::Read) {
            uint32_t copied = 0;
            for (uint32_t i = 0; i < n; ++i) {
                if (s_ok[i >> 5] & (1u << (i & 31u))) {
                    copy_page_cta(reqs[i].address, slots + i * kBlockBytes);
                    ++copied;
                }
            }
            __syncthreads();
            for (uint32_t i = threadIdx.x; i < n; i += kCtaThreads) {
                if (s_ok[i >> 5] & (1u << (i & 31u)))
                    results[i] = {IoCode::Success, 0, 0, 0};
            }
            if (threadIdx.x == 0)
                d->stats.data_reads += copied;
            __syncthreads();
        }
    }

    if (threadIdx.x == 0) {
        if (!d->mock_mode)
            arch::nvme_doorbell_32(d->cqdb_addr, d->cq_head);
        ++d->stats.cq_doorbells;
    }
    __syncthreads();
    return s_nvme_err ? WaveOutcome::NvmeError : WaveOutcome::Success;
}

__global__ void submit_local_kernel(const IoBatch* batches, uint32_t num_batches, Operation op) {
    if (blockIdx.x >= num_batches)
        return;
    const IoBatch b = batches[blockIdx.x];
    auto* d = static_cast<LocalDeviceLink*>(b.link);
    if (!d)
        return;

    const uint32_t count = b.requests.count ? *b.requests.count : 0u;
    const uint32_t limit = (count < b.requests.capacity) ? count : b.requests.capacity;
    const IoCode init_code = d->fault ? IoCode::TransportError : IoCode::NotCompleted;
    for (uint32_t i = threadIdx.x; i < limit; i += kCtaThreads)
        b.results[i] = {init_code, 0, 0, 0};
    __syncthreads();

    if (count == 0 || count > b.requests.capacity || d->fault) {
        if (threadIdx.x == 0) {
            d->wave_pending = 0;
            d->wave_total = 0;
        }
        return;
    }

    const uint32_t n = nvme::wave_size(count, d->depth);
    uint16_t base_cid = 0;
    if (!submit_wave_cta(d, op, b.requests.items, b.results, n, &base_cid)) {
        if (threadIdx.x == 0) {
            d->wave_pending = 0;
            d->wave_total = 0;
        }
        return;
    }
    if (threadIdx.x == 0) {
        d->wave_op = static_cast<uint32_t>(op);
        d->wave_count = n;
        d->wave_total = count;
        d->wave_base_cid = base_cid;
        d->wave_pending = 1;
    }
}

template <bool Pipelined>
__global__ void finish_local_kernel(const IoBatch* batches, uint32_t num_batches) {
    if (blockIdx.x >= num_batches)
        return;
    const IoBatch b = batches[blockIdx.x];
    auto* d = static_cast<LocalDeviceLink*>(b.link);
    if (!d || !d->wave_pending)
        return;

    const Operation op = static_cast<Operation>(d->wave_op);
    const uint32_t total = d->wave_total;
    uint32_t done = 0;

    // 1. Drain the first wave launched during submit_local_batches.
    //    Per API_IOLINK contract, any wave-level NvmeError or TransportError
    //    stops subsequent waves; unsubmitted trailing requests stay NotCompleted.
    const uint32_t first_n = d->wave_count;
    const uint16_t first_cid = d->wave_base_cid;
    if (drain_wave_cta<Pipelined>(d, op, b.requests.items, b.results, first_n, first_cid) != WaveOutcome::Success) {
        if (threadIdx.x == 0)
            d->wave_pending = 0;
        return;
    }
    done = first_n;

    // 2. Submit and drain any remaining waves for batches larger than depth - 1
    while (done < total) {
        const uint32_t n = nvme::wave_size(total - done, d->depth);
        uint16_t base_cid = 0;
        if (!submit_wave_cta(d, op, b.requests.items + done, b.results + done, n, &base_cid)) {
            if (threadIdx.x == 0)
                d->wave_pending = 0;
            return;
        }
        if (drain_wave_cta<Pipelined>(d, op, b.requests.items + done, b.results + done, n, base_cid) !=
            WaveOutcome::Success) {
            if (threadIdx.x == 0)
                d->wave_pending = 0;
            return;
        }
        done += n;
    }

    if (threadIdx.x == 0)
        d->wave_pending = 0;
}

} // namespace

int launch_local_submit(const IoBatch* d_batches, uint32_t num_batches, musaStream_t stream, Operation op) {
    if (!num_batches)
        return 0;
    if (!d_batches)
        return -EINVAL;
    submit_local_kernel<<<num_batches, kCtaThreads, 0, stream>>>(d_batches, num_batches, op);
    return musaGetLastError() == musaSuccess ? 0 : -EIO;
}

int launch_local_finish(const IoBatch* d_batches, uint32_t num_batches, musaStream_t stream, ReadPolicy policy) {
    if (!num_batches)
        return 0;
    if (!d_batches)
        return -EINVAL;
    if (policy == ReadPolicy::Pipelined)
        finish_local_kernel<true><<<num_batches, kCtaThreads, 0, stream>>>(d_batches, num_batches);
    else
        finish_local_kernel<false><<<num_batches, kCtaThreads, 0, stream>>>(d_batches, num_batches);
    return musaGetLastError() == musaSuccess ? 0 : -EIO;
}

} // namespace mflashkv::musa::detail
