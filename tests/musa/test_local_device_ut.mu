// Layer-2 MUSA Device UT for unified mflashkv::musa local backend (no real SSD needed).
#ifndef MFLASHKV_MUSA_LOCAL_MOCK
#define MFLASHKV_MUSA_LOCAL_MOCK
#endif
#include "local.muh"
#include <cassert>
#include <cstdio>
#include <cstring>
#include <musa_runtime.h>
#include <vector>

using namespace mflashkv;
using namespace mflashkv::musa;
using namespace mflashkv::musa::detail;

#define MCHECK(x)                                                                                            \
    do {                                                                                                     \
        musaError_t _e = (x);                                                                                \
        if (_e != musaSuccess) {                                                                             \
            fprintf(stderr, "MUSA error %d (%s) at line %d\n", (int)_e, musaGetErrorString(_e), __LINE__);   \
            return 1;                                                                                        \
        }                                                                                                    \
    } while (0)

struct MockEnv {
    MockDeviceLink* d_link = nullptr;
    void* d_sq = nullptr;
    void* d_cq = nullptr;
    void* d_slots = nullptr;
    void* d_disk = nullptr;
    uint64_t* d_dma = nullptr;
    uint32_t depth = 256;
    uint32_t blocks = 1024;

    int init(uint32_t qid, uint32_t d = 256) {
        depth = d;
        MCHECK(musaMalloc(&d_sq, size_t(depth) * 64));
        MCHECK(musaMalloc(&d_cq, size_t(depth) * 16));
        MCHECK(musaMalloc(&d_slots, size_t(depth) * kBlockBytes));
        MCHECK(musaMalloc(&d_disk, size_t(blocks) * kBlockBytes));
        MCHECK(musaMalloc(&d_dma, size_t(depth) * sizeof(uint64_t)));
        MCHECK(musaMemset(d_sq, 0, size_t(depth) * 64));
        MCHECK(musaMemset(d_cq, 0, size_t(depth) * 16));
        MCHECK(musaMemset(d_slots, 0, size_t(depth) * kBlockBytes));

        std::vector<uint8_t> h_disk(size_t(blocks) * kBlockBytes);
        for (uint32_t b = 0; b < blocks; ++b)
            for (uint32_t k = 0; k < kBlockBytes; ++k)
                h_disk[size_t(b) * kBlockBytes + k] =
                    uint8_t((b * 29u + k * 11u + qid * 3u + 0x37u) & 0xFFu);
        MCHECK(musaMemcpy(d_disk, h_disk.data(), h_disk.size(), musaMemcpyHostToDevice));

        std::vector<uint64_t> h_dma(depth);
        for (uint32_t i = 0; i < depth; ++i)
            h_dma[i] = 0x100000000ULL + i * kBlockBytes;
        MCHECK(musaMemcpy(d_dma, h_dma.data(), size_t(depth) * sizeof(uint64_t), musaMemcpyHostToDevice));

        MockDeviceLink init{};
        init.transport = LinkTransport::Local;
        init.nsid = 1;
        init.qid = qid;
        init.depth = depth;
        init.lbas = 8;
        init.blocks = blocks;
        init.max_polls = 100000;
        init.sq = {reinterpret_cast<uintptr_t>(d_sq), 0, depth * 64u};
        init.cq = {reinterpret_cast<uintptr_t>(d_cq), 0, depth * 16u};
        init.data = {reinterpret_cast<uintptr_t>(d_slots), 0, depth * kBlockBytes};
        init.phase = 1;
        init.mock_mode = 1;
        init.mock_disk_addr = reinterpret_cast<uintptr_t>(d_disk);
        init.dma = d_dma;

        MCHECK(musaMalloc(&d_link, sizeof(init)));
        MCHECK(musaMemcpy(d_link, &init, sizeof(init), musaMemcpyHostToDevice));
        return 0;
    }

    void destroy() {
        if (d_link)
            musaFree(d_link);
        if (d_dma)
            musaFree(d_dma);
        if (d_disk)
            musaFree(d_disk);
        if (d_slots)
            musaFree(d_slots);
        if (d_cq)
            musaFree(d_cq);
        if (d_sq)
            musaFree(d_sq);
    }
};

__global__ void dummy_compute_kernel(uint32_t* p) {
    if (threadIdx.x == 0 && blockIdx.x == 0)
        *p = *p + 1u;
}

static uint8_t expected_byte(uint32_t b, uint32_t k, uint32_t qid) {
    return uint8_t((b * 29u + k * 11u + qid * 3u + 0x37u) & 0xFFu);
}

int main() {
    MCHECK(musaSetDevice(0));
    musaStream_t stream = nullptr;
    MCHECK(musaStreamCreate(&stream));

    MockEnv e1, e2;
    assert(e1.init(1, 256) == 0);
    assert(e2.init(2, 256) == 0);

    constexpr uint32_t kCap = 540;
    uint8_t *d_buf1 = nullptr, *d_buf2 = nullptr, *d_alt = nullptr;
    IoRequest *d_reqs1 = nullptr, *d_reqs2 = nullptr;
    IoStatus *d_st1 = nullptr, *d_st2 = nullptr;
    uint32_t *d_cnt1 = nullptr, *d_cnt2 = nullptr, *d_dummy = nullptr;
    IoBatch* d_batches = nullptr;

    MCHECK(musaMalloc(&d_buf1, size_t(kCap) * kBlockBytes));
    MCHECK(musaMalloc(&d_buf2, size_t(kCap) * kBlockBytes));
    MCHECK(musaMalloc(&d_alt, size_t(kCap) * kBlockBytes));
    MCHECK(musaMalloc(&d_reqs1, kCap * sizeof(IoRequest)));
    MCHECK(musaMalloc(&d_reqs2, kCap * sizeof(IoRequest)));
    MCHECK(musaMalloc(&d_st1, kCap * sizeof(IoStatus)));
    MCHECK(musaMalloc(&d_st2, kCap * sizeof(IoStatus)));
    MCHECK(musaMalloc(&d_cnt1, sizeof(uint32_t)));
    MCHECK(musaMalloc(&d_cnt2, sizeof(uint32_t)));
    MCHECK(musaMalloc(&d_dummy, sizeof(uint32_t)));
    MCHECK(musaMalloc(&d_batches, 2 * sizeof(IoBatch)));
    MCHECK(musaMemset(d_dummy, 0, sizeof(uint32_t)));

    IoBatch hb[2]{};
    hb[0] = {static_cast<IoLinkDevice*>(e1.d_link), {d_reqs1, d_cnt1, kCap}, d_st1};
    hb[1] = {static_cast<IoLinkDevice*>(e2.d_link), {d_reqs2, d_cnt2, kCap}, d_st2};
    MCHECK(musaMemcpy(d_batches, hb, sizeof(hb), musaMemcpyHostToDevice));

    // 1. Gradient 0, 1, 16, 255, 256, 257 with Pipelined & Fused
    const uint32_t counts[] = {0, 1, 16, 255, 256, 257};
    std::vector<IoRequest> h_reqs(kCap);
    std::vector<IoStatus> h_st(kCap);
    std::vector<uint8_t> h_out(size_t(kCap) * kBlockBytes);

    for (int pol = 0; pol < 2; ++pol) {
        ReadPolicy policy = pol == 0 ? ReadPolicy::Pipelined : ReadPolicy::Fused;
        for (uint32_t cnt : counts) {
            for (uint32_t i = 0; i < cnt; ++i)
                h_reqs[i] = {uint64_t((i * 3u + 5u) % 900u), d_buf1 + size_t(i) * kBlockBytes, 0};
            MCHECK(musaMemcpy(d_reqs1, h_reqs.data(), cnt * sizeof(IoRequest), musaMemcpyHostToDevice));
            MCHECK(musaMemcpy(d_cnt1, &cnt, sizeof(cnt), musaMemcpyHostToDevice));
            MCHECK(musaMemset(d_buf1, 0, size_t(cnt) * kBlockBytes));

            assert(submit_batches(d_batches, 1, stream, Operation::Read) == 0);
            dummy_compute_kernel<<<1, 32, 0, stream>>>(d_dummy);
            assert(finish_batches(d_batches, 1, stream, policy) == 0);
            MCHECK(musaStreamSynchronize(stream));

            if (cnt > 0) {
                MCHECK(musaMemcpy(h_st.data(), d_st1, cnt * sizeof(IoStatus), musaMemcpyDeviceToHost));
                MCHECK(musaMemcpy(h_out.data(), d_buf1, size_t(cnt) * kBlockBytes, musaMemcpyDeviceToHost));
                for (uint32_t i = 0; i < cnt; ++i) {
                    assert(h_st[i].code == IoCode::Success);
                    uint32_t blk = uint32_t(h_reqs[i].block_id);
                    for (uint32_t k = 0; k < kBlockBytes; k += 257)
                        assert(h_out[size_t(i) * kBlockBytes + k] == expected_byte(blk, k, 1));
                }
            }
        }
        printf("[PASS] L2_gradient_0..257_%s\n", pol == 0 ? "Pipelined" : "Fused");
    }

    // 2. Dynamic MUSA Graph replay changing BOTH d_count AND scattered IoRequest::address
    musaGraph_t g = nullptr;
    musaGraphExec_t exec = nullptr;
    MCHECK(musaStreamBeginCapture(stream, musaStreamCaptureModeThreadLocal));
    assert(submit_batches(d_batches, 1, stream, Operation::Read) == 0);
    dummy_compute_kernel<<<1, 32, 0, stream>>>(d_dummy);
    assert(finish_batches(d_batches, 1, stream, ReadPolicy::Pipelined) == 0);
    MCHECK(musaStreamEndCapture(stream, &g));
    MCHECK(musaGraphInstantiate(&exec, g, nullptr, nullptr, 0));
    MCHECK(musaGraphDestroy(g));

    const uint32_t gcounts[] = {0, 16, 257, 1};
    for (int r = 0; r < 4; ++r) {
        uint32_t cnt = gcounts[r];
        uint8_t* base = (r % 2 == 0) ? d_buf1 : d_alt;
        for (uint32_t i = 0; i < cnt; ++i) {
            uint32_t dst_slot = (cnt - 1 - i);
            h_reqs[i] = {uint64_t(100 + i), base + size_t(dst_slot) * kBlockBytes, 0};
        }
        MCHECK(musaMemcpy(d_reqs1, h_reqs.data(), cnt * sizeof(IoRequest), musaMemcpyHostToDevice));
        MCHECK(musaMemcpy(d_cnt1, &cnt, sizeof(cnt), musaMemcpyHostToDevice));
        MCHECK(musaMemset(base, 0xEE, size_t(cnt) * kBlockBytes));

        MCHECK(musaGraphLaunch(exec, stream));
        MCHECK(musaStreamSynchronize(stream));

        if (cnt > 0) {
            MCHECK(musaMemcpy(h_st.data(), d_st1, cnt * sizeof(IoStatus), musaMemcpyDeviceToHost));
            MCHECK(musaMemcpy(h_out.data(), base, size_t(cnt) * kBlockBytes, musaMemcpyDeviceToHost));
            for (uint32_t i = 0; i < cnt; ++i) {
                assert(h_st[i].code == IoCode::Success);
                uint32_t dst_slot = (cnt - 1 - i);
                assert(h_out[size_t(dst_slot) * kBlockBytes + 123] == expected_byte(100 + i, 123, 1));
            }
        }
    }
    MCHECK(musaGraphExecDestroy(exec));
    printf("[PASS] L2_dynamic_musa_graph_replay_count_and_scattered_addrs\n");

    // 3. Multi-link single launch isolation (2 links concurrently in 1 launch)
    {
        uint32_t c1 = 37, c2 = 64;
        std::vector<IoRequest> hr2(c2);
        for (uint32_t i = 0; i < c1; ++i)
            h_reqs[i] = {i, d_buf1 + size_t(i) * kBlockBytes, 0};
        for (uint32_t i = 0; i < c2; ++i)
            hr2[i] = {i, d_buf2 + size_t(i) * kBlockBytes, 0};
        MCHECK(musaMemcpy(d_reqs1, h_reqs.data(), c1 * sizeof(IoRequest), musaMemcpyHostToDevice));
        MCHECK(musaMemcpy(d_reqs2, hr2.data(), c2 * sizeof(IoRequest), musaMemcpyHostToDevice));
        MCHECK(musaMemcpy(d_cnt1, &c1, sizeof(c1), musaMemcpyHostToDevice));
        MCHECK(musaMemcpy(d_cnt2, &c2, sizeof(c2), musaMemcpyHostToDevice));

        assert(submit_batches(d_batches, 2, stream, Operation::Read) == 0);
        assert(finish_batches(d_batches, 2, stream, ReadPolicy::Fused) == 0);
        MCHECK(musaStreamSynchronize(stream));

        MCHECK(musaMemcpy(h_out.data(), d_buf2, size_t(c2) * kBlockBytes, musaMemcpyDeviceToHost));
        for (uint32_t i = 0; i < c2; ++i)
            assert(h_out[size_t(i) * kBlockBytes + 77] == expected_byte(i, 77, 2));
        printf("[PASS] L2_multilink_single_launch_isolation\n");
    }

    // 4. Write + Readback verification
    {
        uint32_t cnt = 19;
        std::vector<uint8_t> h_pat(size_t(cnt) * kBlockBytes);
        for (size_t i = 0; i < h_pat.size(); ++i)
            h_pat[i] = uint8_t((i * 13u + 0xABu) & 0xFFu);
        MCHECK(musaMemcpy(d_buf1, h_pat.data(), h_pat.size(), musaMemcpyHostToDevice));
        for (uint32_t i = 0; i < cnt; ++i)
            h_reqs[i] = {500 + i, d_buf1 + size_t(i) * kBlockBytes, 0};
        MCHECK(musaMemcpy(d_reqs1, h_reqs.data(), cnt * sizeof(IoRequest), musaMemcpyHostToDevice));
        MCHECK(musaMemcpy(d_cnt1, &cnt, sizeof(cnt), musaMemcpyHostToDevice));
        assert(submit_batches(d_batches, 1, stream, Operation::Write) == 0);
        assert(finish_batches(d_batches, 1, stream, ReadPolicy::Fused) == 0);
        MCHECK(musaStreamSynchronize(stream));

        for (uint32_t i = 0; i < cnt; ++i)
            h_reqs[i] = {500 + i, d_alt + size_t(i) * kBlockBytes, 0};
        MCHECK(musaMemcpy(d_reqs1, h_reqs.data(), cnt * sizeof(IoRequest), musaMemcpyHostToDevice));
        assert(submit_batches(d_batches, 1, stream, Operation::Read) == 0);
        assert(finish_batches(d_batches, 1, stream, ReadPolicy::Pipelined) == 0);
        MCHECK(musaStreamSynchronize(stream));

        MCHECK(musaMemcpy(h_out.data(), d_alt, h_pat.size(), musaMemcpyDeviceToHost));
        assert(std::memcmp(h_out.data(), h_pat.data(), h_pat.size()) == 0);
        printf("[PASS] L2_write_and_readback_19_pages\n");
    }

    // 5. NVMe error isolation + sticky fault injection
    {
        MockDeviceLink snap{};
        MCHECK(musaMemcpy(&snap, e2.d_link, sizeof(snap), musaMemcpyDeviceToHost));
        snap.mock_inject_err_slot = 2; // slot 1 gets NVMe error
        snap.mock_inject_nvme_st = uint16_t((0x02u << 9) | (0x81u << 1));
        MCHECK(musaMemcpy(e2.d_link, &snap, sizeof(snap), musaMemcpyHostToDevice));

        uint32_t cnt = 4;
        for (uint32_t i = 0; i < cnt; ++i)
            h_reqs[i] = {i, d_buf2 + size_t(i) * kBlockBytes, 0};
        MCHECK(musaMemcpy(d_reqs2, h_reqs.data(), cnt * sizeof(IoRequest), musaMemcpyHostToDevice));
        MCHECK(musaMemcpy(d_cnt2, &cnt, sizeof(cnt), musaMemcpyHostToDevice));
        assert(submit_batches(d_batches + 1, 1, stream, Operation::Read) == 0);
        assert(finish_batches(d_batches + 1, 1, stream, ReadPolicy::Pipelined) == 0);
        MCHECK(musaStreamSynchronize(stream));
        MCHECK(musaMemcpy(h_st.data(), d_st2, cnt * sizeof(IoStatus), musaMemcpyDeviceToHost));
        assert(h_st[0].code == IoCode::Success && h_st[2].code == IoCode::Success &&
               h_st[3].code == IoCode::Success);
        assert(h_st[1].code == IoCode::NvmeError && h_st[1].nvme_sct == 0x02 && h_st[1].nvme_sc == 0x81);

        // Inject wrong QID -> sticky fault
        MCHECK(musaMemcpy(&snap, e2.d_link, sizeof(snap), musaMemcpyDeviceToHost));
        snap.mock_inject_err_slot = 0;
        snap.mock_inject_bad_qid = 1;
        MCHECK(musaMemcpy(e2.d_link, &snap, sizeof(snap), musaMemcpyHostToDevice));
        assert(submit_batches(d_batches + 1, 1, stream, Operation::Read) == 0);
        assert(finish_batches(d_batches + 1, 1, stream, ReadPolicy::Pipelined) == 0);
        MCHECK(musaStreamSynchronize(stream));
        MCHECK(musaMemcpy(&snap, e2.d_link, sizeof(snap), musaMemcpyDeviceToHost));
        assert(snap.state.fault == 1);
        printf("[PASS] L2_nvme_error_isolation_and_sticky_fault\n");
    }

    // 6. Mid-wave fault safety: never report IoCode::Success for an uncopied Read page
    for (int pol = 0; pol < 2; ++pol) {
        MockEnv ef;
        assert(ef.init(3 + uint32_t(pol), 256) == 0);
        MockDeviceLink snap{};
        MCHECK(musaMemcpy(&snap, ef.d_link, sizeof(snap), musaMemcpyDeviceToHost));
        snap.mock_inject_bad_qid = 3; // 1-based CQE index 3 => idx == 2
        MCHECK(musaMemcpy(ef.d_link, &snap, sizeof(snap), musaMemcpyHostToDevice));

        uint32_t cnt = 4;
        for (uint32_t i = 0; i < cnt; ++i)
            h_reqs[i] = {10u + i, d_buf2 + size_t(i) * kBlockBytes, 0};
        MCHECK(musaMemset(d_buf2, 0xCC, size_t(cnt) * kBlockBytes));
        MCHECK(musaMemcpy(d_reqs2, h_reqs.data(), cnt * sizeof(IoRequest), musaMemcpyHostToDevice));
        MCHECK(musaMemcpy(d_cnt2, &cnt, sizeof(cnt), musaMemcpyHostToDevice));

        IoBatch fb{static_cast<IoLinkDevice*>(ef.d_link), {d_reqs2, d_cnt2, kCap}, d_st2};
        MCHECK(musaMemcpy(d_batches + 1, &fb, sizeof(fb), musaMemcpyHostToDevice));

        ReadPolicy policy = (pol == 0) ? ReadPolicy::Pipelined : ReadPolicy::Fused;
        assert(submit_batches(d_batches + 1, 1, stream, Operation::Read) == 0);
        assert(finish_batches(d_batches + 1, 1, stream, policy) == 0);
        MCHECK(musaStreamSynchronize(stream));

        MCHECK(musaMemcpy(&snap, ef.d_link, sizeof(snap), musaMemcpyDeviceToHost));
        MCHECK(musaMemcpy(h_st.data(), d_st2, cnt * sizeof(IoStatus), musaMemcpyDeviceToHost));
        MCHECK(musaMemcpy(h_out.data(), d_buf2, size_t(cnt) * kBlockBytes, musaMemcpyDeviceToHost));
        assert(snap.state.fault == 1);

        if (pol == 0) {
            assert(h_st[3].code == IoCode::Success && h_st[2].code == IoCode::Success);
            assert(h_st[1].code == IoCode::TransportError && h_st[0].code == IoCode::TransportError);
            for (uint32_t s : {2u, 3u})
                for (uint32_t k = 0; k < kBlockBytes; k += 257)
                    assert(h_out[size_t(s) * kBlockBytes + k] == expected_byte(10u + s, k, 3));
        } else {
            for (uint32_t i = 0; i < cnt; ++i) {
                assert(h_st[i].code == IoCode::TransportError);
                assert(h_out[size_t(i) * kBlockBytes] == 0xCC);
            }
        }
        ef.destroy();
        printf("[PASS] L2_midwave_fault_no_uncopied_success_%s\n", pol == 0 ? "Pipelined" : "Fused");
    }

    // 7. Cross-wave contract on reused results array (count=257 & 520, depth=256)
    {
        MockEnv ec;
        assert(ec.init(5, 256) == 0);
        IoBatch cb{static_cast<IoLinkDevice*>(ec.d_link), {d_reqs2, d_cnt2, kCap}, d_st2};
        MCHECK(musaMemcpy(d_batches + 1, &cb, sizeof(cb), musaMemcpyHostToDevice));

        uint32_t n520 = 520;
        for (uint32_t i = 0; i < n520; ++i)
            h_reqs[i] = {i % 900u, d_buf2 + size_t(i % 260u) * kBlockBytes, 0};
        IoStatus sentinel{IoCode::NvmeError, 7, 9, 0};
        MCHECK(musaMemcpy(d_st2 + n520, &sentinel, sizeof(sentinel), musaMemcpyHostToDevice));
        MCHECK(musaMemcpy(d_reqs2, h_reqs.data(), n520 * sizeof(IoRequest), musaMemcpyHostToDevice));
        MCHECK(musaMemcpy(d_cnt2, &n520, sizeof(n520), musaMemcpyHostToDevice));
        assert(submit_batches(d_batches + 1, 1, stream, Operation::Read) == 0);
        assert(finish_batches(d_batches + 1, 1, stream, ReadPolicy::Pipelined) == 0);
        MCHECK(musaStreamSynchronize(stream));
        MCHECK(musaMemcpy(h_st.data(), d_st2, (n520 + 1) * sizeof(IoStatus), musaMemcpyDeviceToHost));
        for (uint32_t i = 0; i < n520; ++i)
            assert(h_st[i].code == IoCode::Success);
        assert(h_st[n520].code == IoCode::NvmeError && h_st[n520].nvme_sct == 7 && h_st[n520].nvme_sc == 9);

        // (a1) Invalid block_id in wave 0 -> all 0..256 must be NotCompleted
        uint32_t n257 = 257;
        for (uint32_t i = 0; i < n257; ++i)
            h_reqs[i] = {i, d_buf2 + size_t(i) * kBlockBytes, 0};
        h_reqs[0].block_id = 999999;
        MCHECK(musaMemcpy(d_reqs2, h_reqs.data(), n257 * sizeof(IoRequest), musaMemcpyHostToDevice));
        MCHECK(musaMemcpy(d_cnt2, &n257, sizeof(n257), musaMemcpyHostToDevice));
        assert(submit_batches(d_batches + 1, 1, stream, Operation::Read) == 0);
        assert(finish_batches(d_batches + 1, 1, stream, ReadPolicy::Pipelined) == 0);
        MCHECK(musaStreamSynchronize(stream));
        MCHECK(musaMemcpy(h_st.data(), d_st2, n257 * sizeof(IoStatus), musaMemcpyDeviceToHost));
        for (uint32_t i = 0; i < n257; ++i)
            assert(h_st[i].code == IoCode::NotCompleted);

        // (a2) Invalid address in wave 1 (index 256) -> wave 0 succeeds, waves 1+2 NotCompleted
        for (uint32_t i = 0; i < n520; ++i)
            h_reqs[i] = {i % 900u, d_buf2 + size_t(i % 260u) * kBlockBytes, 0};
        h_reqs[256].address = nullptr;
        MCHECK(musaMemcpy(d_reqs2, h_reqs.data(), n520 * sizeof(IoRequest), musaMemcpyHostToDevice));
        MCHECK(musaMemcpy(d_cnt2, &n520, sizeof(n520), musaMemcpyHostToDevice));
        assert(submit_batches(d_batches + 1, 1, stream, Operation::Read) == 0);
        assert(finish_batches(d_batches + 1, 1, stream, ReadPolicy::Pipelined) == 0);
        MCHECK(musaStreamSynchronize(stream));
        MCHECK(musaMemcpy(h_st.data(), d_st2, (n520 + 1) * sizeof(IoStatus), musaMemcpyDeviceToHost));
        for (uint32_t i = 0; i < 255; ++i)
            assert(h_st[i].code == IoCode::Success);
        for (uint32_t i = 255; i < n520; ++i)
            assert(h_st[i].code == IoCode::NotCompleted);
        assert(h_st[n520].code == IoCode::NvmeError && h_st[n520].nvme_sct == 7 && h_st[n520].nvme_sc == 9);

        // (b) Write count=257 with wave-0 NvmeError -> wave 0 drains, link healthy, wave 1 NotCompleted
        std::vector<uint8_t> disk_before(2 * kBlockBytes), disk_after(2 * kBlockBytes);
        MCHECK(musaMemcpy(disk_before.data(), static_cast<uint8_t*>(ec.d_disk) + 255 * kBlockBytes,
                          2 * kBlockBytes, musaMemcpyDeviceToHost));
        MCHECK(musaMemset(d_buf2, 0x33, size_t(n257) * kBlockBytes));
        for (uint32_t i = 0; i < n257; ++i)
            h_reqs[i] = {i, d_buf2 + size_t(i) * kBlockBytes, 0};
        MockDeviceLink snap{};
        MCHECK(musaMemcpy(&snap, ec.d_link, sizeof(snap), musaMemcpyDeviceToHost));
        snap.mock_inject_err_slot = 3; // slot 2 in wave 0 gets NvmeError
        snap.mock_inject_nvme_st = uint16_t((0x02u << 9) | (0x81u << 1));
        MCHECK(musaMemcpy(ec.d_link, &snap, sizeof(snap), musaMemcpyHostToDevice));
        MCHECK(musaMemcpy(d_reqs2, h_reqs.data(), n257 * sizeof(IoRequest), musaMemcpyHostToDevice));
        MCHECK(musaMemcpy(d_cnt2, &n257, sizeof(n257), musaMemcpyHostToDevice));
        assert(submit_batches(d_batches + 1, 1, stream, Operation::Write) == 0);
        assert(finish_batches(d_batches + 1, 1, stream, ReadPolicy::Fused) == 0);
        MCHECK(musaStreamSynchronize(stream));
        MCHECK(musaMemcpy(&snap, ec.d_link, sizeof(snap), musaMemcpyDeviceToHost));
        MCHECK(musaMemcpy(h_st.data(), d_st2, n257 * sizeof(IoStatus), musaMemcpyDeviceToHost));
        MCHECK(musaMemcpy(disk_after.data(), static_cast<uint8_t*>(ec.d_disk) + 255 * kBlockBytes,
                          2 * kBlockBytes, musaMemcpyDeviceToHost));
        assert(snap.state.fault == 0);
        assert(h_st[2].code == IoCode::NvmeError && h_st[0].code == IoCode::Success &&
               h_st[254].code == IoCode::Success);
        assert(h_st[255].code == IoCode::NotCompleted && h_st[256].code == IoCode::NotCompleted);
        assert(std::memcmp(disk_before.data(), disk_after.data(), 2 * kBlockBytes) == 0);

        // (c) Wave-0 TransportError with count=257 -> wave 0 TransportError, wave 1 stays NotCompleted
        snap.mock_inject_err_slot = 0;
        snap.mock_inject_bad_qid = 1;
        MCHECK(musaMemcpy(ec.d_link, &snap, sizeof(snap), musaMemcpyHostToDevice));
        assert(submit_batches(d_batches + 1, 1, stream, Operation::Read) == 0);
        assert(finish_batches(d_batches + 1, 1, stream, ReadPolicy::Fused) == 0);
        MCHECK(musaStreamSynchronize(stream));
        MCHECK(musaMemcpy(&snap, ec.d_link, sizeof(snap), musaMemcpyDeviceToHost));
        MCHECK(musaMemcpy(h_st.data(), d_st2, n257 * sizeof(IoStatus), musaMemcpyDeviceToHost));
        assert(snap.state.fault == 1);
        for (uint32_t i = 0; i < 255; ++i)
            assert(h_st[i].code == IoCode::TransportError);
        assert(h_st[255].code == IoCode::NotCompleted && h_st[256].code == IoCode::NotCompleted);

        ec.destroy();
        printf("[PASS] L2_cross_wave_reused_results_and_nvme_error_stop\n");
    }

    musaStreamDestroy(stream);
    e1.destroy();
    e2.destroy();
    musaFree(d_buf1);
    musaFree(d_buf2);
    musaFree(d_alt);
    musaFree(d_reqs1);
    musaFree(d_reqs2);
    musaFree(d_st1);
    musaFree(d_st2);
    musaFree(d_cnt1);
    musaFree(d_cnt2);
    musaFree(d_dummy);
    musaFree(d_batches);
    printf("ALL LAYER-2 MUSA DEVICE UT PASSED!\n");
    return 0;
}
