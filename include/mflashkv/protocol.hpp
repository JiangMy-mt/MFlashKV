#pragma once
#include "batch.hpp"
#include "nvme.hpp"
#include <cstdint>

namespace mflashkv::protocol {

#if defined(__CUDACC__) || defined(__MUSACC__)
#define MFLASH_PROTO_FN __host__ __device__ inline
#else
#define MFLASH_PROTO_FN inline
#endif

struct QueueGeometry {
    uint32_t nsid = 1;
    uint32_t qid = 1;
    uint32_t depth = 256;
    uint32_t lba_bytes = 512;
    uint64_t first_block = 0;
    uint64_t block_count = 0;
};

struct QueueState {
    uint32_t sq_tail = 0;
    uint32_t cq_head = 0;
    uint16_t next_cid = 0;
    uint8_t cq_phase = 1;
    uint32_t fault = 0;
    uint64_t waves = 0;
    uint64_t submitted = 0;
    uint64_t failures = 0;
};

MFLASH_PROTO_FN bool validate_requests(const QueueGeometry& g, const IoRequest* reqs, uint32_t count) {
    for (uint32_t i = 0; i < count; ++i) {
        if (reqs[i].block_id >= g.block_count || !reqs[i].address)
            return false;
    }
    return true;
}

template <typename Transport>
MFLASH_PROTO_FN bool execute_batch(const QueueGeometry& g, QueueState& st, Transport& tr,
                                   Operation op, const IoRequest* reqs, uint32_t count,
                                   IoStatus* statuses, uint32_t max_polls, bool pipelined = true) {
    if (count == 0)
        return st.fault == 0;
    if (st.fault) {
        for (uint32_t i = 0; i < count; ++i)
            statuses[i] = {IoCode::TransportError, 0, 0, 0};
        return false;
    }
    if (!validate_requests(g, reqs, count)) {
        for (uint32_t i = 0; i < count; ++i)
            statuses[i] = {IoCode::NotCompleted, 0, 0, 0};
        return false;
    }

    uint32_t done_total = 0;
    while (done_total < count) {
        const uint32_t n = nvme::wave_size(count - done_total, g.depth);
        if (n == 0)
            return false;
        const uint16_t base_cid = st.next_cid;
        const uint32_t next_tail = nvme::ring_advance(st.sq_tail, n, g.depth);

        for (uint32_t i = 0; i < n; ++i)
            statuses[done_total + i] = {IoCode::Pending, 0, 0, 0};

        if (!tr.post_wave(op, reqs + done_total, n, base_cid, st.sq_tail, next_tail)) {
            st.fault = 1;
            ++st.failures;
            for (uint32_t i = done_total; i < count; ++i)
                statuses[i] = {IoCode::TransportError, 0, 0, 0};
            return false;
        }
        st.sq_tail = next_tail;
        st.next_cid = nvme::advance_cid(base_cid, n);
        st.submitted += n;
        ++st.waves;

        uint32_t seen[64] = {};
        uint32_t completed = 0;
        uint32_t polls = max_polls;

        while (completed < n) {
            uint16_t cid = 0, sq_id = 0, nvme_st = 0;
            uint8_t phase = 0;
            if (!tr.poll_cqe(st.cq_head, &cid, &sq_id, &phase, &nvme_st) || phase != st.cq_phase) {
                if (polls == 0) {
                    st.fault = 1;
                    ++st.failures;
                    for (uint32_t i = done_total; i < count; ++i)
                        if (statuses[i].code == IoCode::Pending)
                            statuses[i] = {IoCode::TransportError, 0, 0, 0};
                    return false;
                }
                --polls;
                continue;
            }

            const uint32_t slot = nvme::cid_slot(cid, base_cid);
            if (sq_id != g.qid || slot >= n || (seen[slot >> 5] & (1u << (slot & 31u)))) {
                st.fault = 1;
                ++st.failures;
                for (uint32_t i = done_total; i < count; ++i)
                    if (statuses[i].code == IoCode::Pending)
                        statuses[i] = {IoCode::TransportError, 0, 0, 0};
                return false;
            }

            seen[slot >> 5] |= (1u << (slot & 31u));
            st.cq_head = nvme::ring_advance(st.cq_head, 1u, g.depth);
            if (st.cq_head == 0)
                st.cq_phase ^= 1u;
            ++completed;

            const uint16_t code_bits = static_cast<uint16_t>(nvme_st >> 1);
            const uint8_t sc = static_cast<uint8_t>(code_bits & 0xFFu);
            const uint8_t sct = static_cast<uint8_t>((code_bits >> 8) & 0x07u);
            if (sc != 0 || sct != 0) {
                statuses[done_total + slot] = {IoCode::NvmeError, sct, sc, 0};
            } else {
                if (op == Operation::Read && pipelined) {
                    if (!tr.copy_read_slot(slot, reqs[done_total + slot].address)) {
                        st.fault = 1;
                        ++st.failures;
                        statuses[done_total + slot] = {IoCode::TransportError, 0, 0, 0};
                        return false;
                    }
                }
                statuses[done_total + slot] = {IoCode::Success, 0, 0, 0};
            }
        }

        if (op == Operation::Read && !pipelined) {
            for (uint32_t i = 0; i < n; ++i) {
                if (statuses[done_total + i].code == IoCode::Success) {
                    if (!tr.copy_read_slot(i, reqs[done_total + i].address)) {
                        st.fault = 1;
                        ++st.failures;
                        statuses[done_total + i] = {IoCode::TransportError, 0, 0, 0};
                        return false;
                    }
                }
            }
        }

        tr.ring_cq_doorbell(st.cq_head);
        done_total += n;
    }
    return true;
}

} // namespace mflashkv::protocol
