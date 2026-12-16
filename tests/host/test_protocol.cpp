#include "mflashkv/protocol.hpp"
#include <cassert>
#include <cstdio>
#include <cstring>
#include <vector>

using namespace mflashkv;
using namespace mflashkv::protocol;

namespace {

struct FakeCqe {
    uint16_t cid;
    uint16_t sq_id;
    uint8_t phase;
    uint16_t status; // raw NVMe status field (bit 0 = phase, bits 8:1 = SC, bits 11:9 = SCT)
};

struct FakeTransport {
    uint32_t depth = 256;
    uint32_t qid = 1;
    std::vector<std::vector<uint8_t>> disk;
    std::vector<std::vector<uint8_t>> slots;
    std::vector<FakeCqe> cq;
    uint32_t cq_write_pos = 0;
    uint8_t cq_write_phase = 1;
    uint32_t last_cqdb = 0;
    uint32_t sq_doorbells = 0;
    uint32_t cq_doorbells = 0;

    bool reverse_cqe_order = false;
    bool drop_cqe = false;
    bool inject_wrong_qid = false;
    bool inject_dup_cid = false;
    bool inject_oob_cid = false;
    bool inject_post_fail = false;
    int inject_nvme_err_slot = -1;
    uint8_t inject_nvme_sct = 0x02;
    uint8_t inject_nvme_sc = 0x81;

    FakeTransport(uint32_t blocks, uint32_t d = 256, uint32_t q = 1)
        : depth(d), qid(q), disk(blocks, std::vector<uint8_t>(kBlockBytes, 0)),
          slots(d, std::vector<uint8_t>(kBlockBytes, 0)),
          cq(d, FakeCqe{0, 0, 0, 0}) {
        for (uint32_t b = 0; b < blocks; ++b)
            for (uint32_t k = 0; k < kBlockBytes; ++k)
                disk[b][k] = static_cast<uint8_t>((b * 31u + k * 7u + 0x5Au) & 0xFFu);
    }

    bool post_wave(Operation op, const IoRequest* reqs, uint32_t count,
                   uint16_t base_cid, uint32_t /*sq_tail*/, uint32_t /*next_sq_tail*/) {
        if (inject_post_fail)
            return false;
        ++sq_doorbells;
        if (drop_cqe)
            return true;

        for (uint32_t idx = 0; idx < count; ++idx) {
            uint32_t i = reverse_cqe_order ? (count - 1 - idx) : idx;
            uint16_t cid = nvme::advance_cid(base_cid, i);
            uint16_t status = static_cast<uint16_t>(cq_write_phase);
            if (static_cast<int>(i) == inject_nvme_err_slot) {
                status |= static_cast<uint16_t>((uint16_t(inject_nvme_sct) << 9) | (uint16_t(inject_nvme_sc) << 1));
            } else if (op == Operation::Write) {
                std::memcpy(disk[reqs[i].block_id].data(), reqs[i].address, kBlockBytes);
            } else {
                std::memcpy(slots[i].data(), disk[reqs[i].block_id].data(), kBlockBytes);
            }

            uint16_t use_cid = cid;
            uint16_t use_qid = static_cast<uint16_t>(qid);
            if (inject_wrong_qid && idx == 0)
                use_qid = static_cast<uint16_t>(qid + 7);
            if (inject_dup_cid && idx == 1)
                use_cid = base_cid;
            if (inject_oob_cid && idx == 0)
                use_cid = nvme::advance_cid(base_cid, count + 5);

            cq[cq_write_pos] = {use_cid, use_qid, cq_write_phase, status};
            cq_write_pos = nvme::ring_advance(cq_write_pos, 1u, depth);
            if (cq_write_pos == 0)
                cq_write_phase ^= 1u;
        }
        return true;
    }

    bool poll_cqe(uint32_t cq_head, uint16_t* out_cid, uint16_t* out_sq_id,
                  uint8_t* out_phase, uint16_t* out_status) {
        const auto& e = cq[cq_head];
        *out_cid = e.cid;
        *out_sq_id = e.sq_id;
        *out_phase = e.phase;
        *out_status = e.status;
        return true;
    }

    bool copy_read_slot(uint32_t slot, uint8_t* dst) {
        std::memcpy(dst, slots[slot].data(), kBlockBytes);
        return true;
    }

    void ring_cq_doorbell(uint32_t cq_head) {
        last_cqdb = cq_head;
        ++cq_doorbells;
    }
};

void test_01_abi_layout() {
    static_assert(sizeof(IoRequest) == 24, "IoRequest ABI");
    static_assert(sizeof(IoStatus) == 64, "IoStatus ABI");
    static_assert(alignof(IoStatus) == 64, "IoStatus align");
    static_assert(sizeof(nvme::Command) == 64, "NVMe SQE ABI");
    static_assert(sizeof(nvme::Completion) == 16, "NVMe CQE ABI");
    printf("[PASS] 01_abi_layout\n");
}

void test_02_zero_count_and_single_read() {
    QueueGeometry g{1, 1, 256, 512, 0, 512};
    QueueState st{};
    FakeTransport tr(512, 256, 1);
    assert(execute_batch(g, st, tr, Operation::Read, nullptr, 0, nullptr, 100));
    assert(st.waves == 0 && st.submitted == 0);

    std::vector<uint8_t> buf(kBlockBytes, 0);
    IoRequest req{42, buf.data(), 0};
    IoStatus status{};
    assert(execute_batch(g, st, tr, Operation::Read, &req, 1, &status, 100));
    assert(status.code == IoCode::Success);
    assert(std::memcmp(buf.data(), tr.disk[42].data(), kBlockBytes) == 0);
    assert(st.waves == 1 && st.submitted == 1 && tr.cq_doorbells == 1);
    printf("[PASS] 02_zero_count_and_single_read\n");
}

void test_03_write_and_readback() {
    QueueGeometry g{1, 1, 256, 512, 0, 512};
    QueueState st{};
    FakeTransport tr(512, 256, 1);
    std::vector<uint8_t> wbuf(kBlockBytes, 0xCC), rbuf(kBlockBytes, 0);
    for (uint32_t i = 0; i < kBlockBytes; ++i) wbuf[i] = static_cast<uint8_t>((i ^ 0xA5) & 0xFF);
    IoRequest wreq{7, wbuf.data(), 0}, rreq{7, rbuf.data(), 0};
    IoStatus ws{}, rs{};
    assert(execute_batch(g, st, tr, Operation::Write, &wreq, 1, &ws, 100));
    assert(ws.code == IoCode::Success);
    assert(execute_batch(g, st, tr, Operation::Read, &rreq, 1, &rs, 100));
    assert(rs.code == IoCode::Success);
    assert(std::memcmp(wbuf.data(), rbuf.data(), kBlockBytes) == 0);
    printf("[PASS] 03_write_and_readback\n");
}

void test_04_multiwave_depth_minus_one_and_ring_wrap() {
    QueueGeometry g{1, 1, 256, 512, 0, 1024};
    QueueState st{};
    FakeTransport tr(1024, 256, 1);
    constexpr uint32_t N = 520;
    std::vector<uint8_t> bufs(N * kBlockBytes, 0);
    std::vector<IoRequest> reqs(N);
    std::vector<IoStatus> sts(N);
    for (uint32_t i = 0; i < N; ++i)
        reqs[i] = {i, bufs.data() + i * kBlockBytes, 0};
    assert(execute_batch(g, st, tr, Operation::Read, reqs.data(), N, sts.data(), 1000));
    assert(st.waves == 3 && st.submitted == N && tr.cq_doorbells == 3);
    for (uint32_t i = 0; i < N; ++i) {
        assert(sts[i].code == IoCode::Success);
        assert(std::memcmp(bufs.data() + i * kBlockBytes, tr.disk[i].data(), kBlockBytes) == 0);
    }
    printf("[PASS] 04_multiwave_depth_minus_one_and_ring_wrap\n");
}

void test_05_cid_wrap_and_out_of_order_cqe() {
    QueueGeometry g{1, 1, 256, 512, 0, 512};
    QueueState st{};
    st.next_cid = 65533;
    FakeTransport tr(512, 256, 1);
    tr.reverse_cqe_order = true;
    constexpr uint32_t N = 5;
    std::vector<uint8_t> bufs(N * kBlockBytes, 0);
    std::vector<IoRequest> reqs(N);
    std::vector<IoStatus> sts(N);
    for (uint32_t i = 0; i < N; ++i)
        reqs[i] = {10 + i, bufs.data() + i * kBlockBytes, 0};
    assert(execute_batch(g, st, tr, Operation::Read, reqs.data(), N, sts.data(), 100));
    assert(st.next_cid == 3);
    for (uint32_t i = 0; i < N; ++i) {
        assert(sts[i].code == IoCode::Success);
        assert(std::memcmp(bufs.data() + i * kBlockBytes, tr.disk[10 + i].data(), kBlockBytes) == 0);
    }
    printf("[PASS] 05_cid_wrap_and_out_of_order_cqe\n");
}

void test_06_invalid_block_rejected() {
    QueueGeometry g{1, 1, 256, 512, 0, 100};
    QueueState st{};
    FakeTransport tr(100, 256, 1);
    std::vector<uint8_t> buf(kBlockBytes, 0);
    IoRequest req{100, buf.data(), 0};
    IoStatus status{};
    assert(!execute_batch(g, st, tr, Operation::Read, &req, 1, &status, 100));
    assert(status.code == IoCode::NotCompleted);
    assert(st.fault == 0 && st.submitted == 0);
    printf("[PASS] 06_invalid_block_rejected\n");
}

void test_07_nvme_error_isolation() {
    QueueGeometry g{1, 1, 256, 512, 0, 512};
    QueueState st{};
    FakeTransport tr(512, 256, 1);
    tr.inject_nvme_err_slot = 2;
    std::vector<uint8_t> bufs(4 * kBlockBytes, 0);
    std::vector<IoRequest> reqs(4);
    std::vector<IoStatus> sts(4);
    for (uint32_t i = 0; i < 4; ++i) reqs[i] = {i, bufs.data() + i * kBlockBytes, 0};
    assert(execute_batch(g, st, tr, Operation::Read, reqs.data(), 4, sts.data(), 100));
    assert(st.fault == 0);
    assert(sts[0].code == IoCode::Success && sts[1].code == IoCode::Success && sts[3].code == IoCode::Success);
    assert(sts[2].code == IoCode::NvmeError && sts[2].nvme_sct == 0x02 && sts[2].nvme_sc == 0x81);
    printf("[PASS] 07_nvme_error_isolation\n");
}

void test_08_wrong_qid_sticky_fault() {
    QueueGeometry g{1, 1, 256, 512, 0, 512};
    QueueState st{};
    FakeTransport tr(512, 256, 1);
    tr.inject_wrong_qid = true;
    std::vector<uint8_t> buf(kBlockBytes, 0);
    IoRequest req{1, buf.data(), 0};
    IoStatus status{};
    assert(!execute_batch(g, st, tr, Operation::Read, &req, 1, &status, 100));
    assert(st.fault == 1 && status.code == IoCode::TransportError);
    tr.inject_wrong_qid = false;
    assert(!execute_batch(g, st, tr, Operation::Read, &req, 1, &status, 100));
    assert(status.code == IoCode::TransportError);
    printf("[PASS] 08_wrong_qid_sticky_fault\n");
}

void test_09_dup_cid_and_oob_cid_fault() {
    {
        QueueGeometry g{1, 1, 256, 512, 0, 512};
        QueueState st{};
        FakeTransport tr(512, 256, 1);
        tr.inject_dup_cid = true;
        std::vector<uint8_t> bufs(2 * kBlockBytes, 0);
        IoRequest reqs[2] = {{1, bufs.data(), 0}, {2, bufs.data() + kBlockBytes, 0}};
        IoStatus sts[2]{};
        assert(!execute_batch(g, st, tr, Operation::Read, reqs, 2, sts, 100));
        assert(st.fault == 1);
    }
    {
        QueueGeometry g{1, 1, 256, 512, 0, 512};
        QueueState st{};
        FakeTransport tr(512, 256, 1);
        tr.inject_oob_cid = true;
        std::vector<uint8_t> buf(kBlockBytes, 0);
        IoRequest req{1, buf.data(), 0};
        IoStatus st0{};
        assert(!execute_batch(g, st, tr, Operation::Read, &req, 1, &st0, 100));
        assert(st.fault == 1);
    }
    printf("[PASS] 09_dup_cid_and_oob_cid_fault\n");
}

void test_10_timeout_fault() {
    QueueGeometry g{1, 1, 256, 512, 0, 512};
    QueueState st{};
    FakeTransport tr(512, 256, 1);
    tr.drop_cqe = true;
    std::vector<uint8_t> buf(kBlockBytes, 0);
    IoRequest req{1, buf.data(), 0};
    IoStatus st0{};
    assert(!execute_batch(g, st, tr, Operation::Read, &req, 1, &st0, 20));
    assert(st.fault == 1 && st0.code == IoCode::TransportError);
    printf("[PASS] 10_timeout_fault\n");
}

void test_11_fused_vs_pipelined_and_multilink() {
    QueueGeometry g1{1, 1, 256, 512, 0, 512}, g2{1, 2, 512, 512, 0, 512};
    QueueState s1{}, s2{};
    FakeTransport t1(512, 256, 1), t2(512, 512, 2);
    std::vector<uint8_t> b1(16 * kBlockBytes), b2(16 * kBlockBytes);
    std::vector<IoRequest> r1(16), r2(16);
    std::vector<IoStatus> st1(16), st2(16);
    for (uint32_t i = 0; i < 16; ++i) {
        r1[i] = {20 + i, b1.data() + i * kBlockBytes, 0};
        r2[i] = {20 + i, b2.data() + i * kBlockBytes, 0};
    }
    assert(execute_batch(g1, s1, t1, Operation::Read, r1.data(), 16, st1.data(), 100, true));
    assert(execute_batch(g2, s2, t2, Operation::Read, r2.data(), 16, st2.data(), 100, false));
    assert(std::memcmp(b1.data(), b2.data(), 16 * kBlockBytes) == 0);
    printf("[PASS] 11_fused_vs_pipelined_and_multilink\n");
}

void test_12_post_failure_sticky() {
    QueueGeometry g{1, 1, 256, 512, 0, 512};
    QueueState st{};
    FakeTransport tr(512, 256, 1);
    tr.inject_post_fail = true;
    std::vector<uint8_t> buf(kBlockBytes, 0);
    IoRequest req{1, buf.data(), 0};
    IoStatus st0{};
    assert(!execute_batch(g, st, tr, Operation::Read, &req, 1, &st0, 100));
    assert(st.fault == 1 && st0.code == IoCode::TransportError);
    printf("[PASS] 12_post_failure_sticky\n");
}

void test_13_fused_midwave_dup_cid_no_uncopied_success() {
    for (bool pipelined : {true, false}) {
        QueueGeometry g{1, 1, 256, 512, 0, 512};
        QueueState st{};
        FakeTransport tr(512, 256, 1);
        tr.inject_dup_cid = true;
        std::vector<uint8_t> bufs(2 * kBlockBytes, 0xCC);
        IoRequest reqs[2] = {{1, bufs.data(), 0}, {2, bufs.data() + kBlockBytes, 0}};
        IoStatus sts[2] = {{IoCode::Success, 0, 0, 0}, {IoCode::Success, 0, 0, 0}};
        assert(!execute_batch(g, st, tr, Operation::Read, reqs, 2, sts, 100, pipelined));
        assert(st.fault == 1);
        if (pipelined) {
            assert(sts[0].code == IoCode::Success);
            assert(std::memcmp(bufs.data(), tr.disk[1].data(), kBlockBytes) == 0);
            assert(sts[1].code == IoCode::TransportError);
        } else {
            assert(sts[0].code == IoCode::TransportError);
            assert(sts[1].code == IoCode::TransportError);
            assert(bufs[0] == 0xCC && bufs[kBlockBytes] == 0xCC);
        }
    }
    printf("[PASS] 13_fused_midwave_dup_cid_no_uncopied_success\n");
}

void test_14_cross_wave_nvme_error_and_reused_results() {
    QueueGeometry g{1, 1, 256, 512, 0, 1024};
    QueueState st{};
    FakeTransport tr(1024, 256, 1);
    constexpr uint32_t kN = 260;
    std::vector<uint8_t> bufs(kN * kBlockBytes, 0x77);
    std::vector<IoRequest> reqs(kN);
    std::vector<IoStatus> sts(kN, {IoCode::Success, 0, 0, 0}); // stale Success from previous replay

    // (a) Invalid block in wave 0 clears trailing wave entries (255..259) to NotCompleted
    for (uint32_t i = 0; i < kN; ++i) reqs[i] = {i, bufs.data() + i * kBlockBytes, 0};
    reqs[0].block_id = 9999;
    assert(!execute_batch(g, st, tr, Operation::Read, reqs.data(), kN, sts.data(), 100));
    assert(st.fault == 0);
    for (uint32_t i = 0; i < kN; ++i)
        assert(sts[i].code == IoCode::NotCompleted);

    // (b) NvmeError in wave 0 stops wave 1 without faulting link; wave 1 remains NotCompleted and un-written
    for (uint32_t i = 0; i < kN; ++i) {
        reqs[i] = {i, bufs.data() + i * kBlockBytes, 0};
        sts[i] = {IoCode::Success, 0, 0, 0};
    }
    std::vector<std::vector<uint8_t>> orig_tail_disk(tr.disk.begin() + 255, tr.disk.begin() + kN);
    tr.inject_nvme_err_slot = 5;
    assert(execute_batch(g, st, tr, Operation::Write, reqs.data(), kN, sts.data(), 100));
    assert(st.fault == 0);
    assert(sts[5].code == IoCode::NvmeError);
    assert(sts[0].code == IoCode::Success && sts[254].code == IoCode::Success);
    for (uint32_t i = 255; i < kN; ++i) {
        assert(sts[i].code == IoCode::NotCompleted);
        assert(tr.disk[i] == orig_tail_disk[i - 255]);
    }

    // (c) Transport fault in wave 0 leaves unsubmitted wave 1 as NotCompleted (not TransportError)
    tr.inject_nvme_err_slot = -1;
    tr.inject_wrong_qid = true;
    for (uint32_t i = 0; i < kN; ++i) sts[i] = {IoCode::Success, 0, 0, 0};
    assert(!execute_batch(g, st, tr, Operation::Read, reqs.data(), kN, sts.data(), 100));
    assert(st.fault == 1);
    for (uint32_t i = 0; i < 255; ++i)
        assert(sts[i].code == IoCode::TransportError);
    for (uint32_t i = 255; i < kN; ++i)
        assert(sts[i].code == IoCode::NotCompleted);
    printf("[PASS] 14_cross_wave_nvme_error_and_reused_results\n");
}

} // namespace

int main() {
    test_01_abi_layout();
    test_02_zero_count_and_single_read();
    test_03_write_and_readback();
    test_04_multiwave_depth_minus_one_and_ring_wrap();
    test_05_cid_wrap_and_out_of_order_cqe();
    test_06_invalid_block_rejected();
    test_07_nvme_error_isolation();
    test_08_wrong_qid_sticky_fault();
    test_09_dup_cid_and_oob_cid_fault();
    test_10_timeout_fault();
    test_11_fused_vs_pipelined_and_multilink();
    test_12_post_failure_sticky();
    test_13_fused_midwave_dup_cid_no_uncopied_success();
    test_14_cross_wave_nvme_error_and_reused_results();
    printf("ALL 14/14 LAYER-1 HOST PROTOCOL TESTS PASSED!\n");
    return 0;
}
