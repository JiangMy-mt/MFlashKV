// Layer-3 Real NVMe Verification, Dynamic Graph, Stress & 4 GPU x 4 NVMe Benchmark
// Works transparently for BOTH hbm=0 (DRAM) and hbm=1 (HBM IPC) on TRANSPORT=local!
#include "mflashkv/musa_local.hpp"
#include <algorithm>
#include <atomic>
#include <cassert>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <musa_runtime.h>
#include <thread>
#include <vector>

using namespace mflashkv;
using namespace mflashkv::musa;

#define MCHECK(x) do { musaError_t _e = (x); if (_e != musaSuccess) { \
    fprintf(stderr, "[GPU %d] MUSA error %d (%s) at line %d\n", gpu_id, (int)_e, musaGetErrorString(_e), __LINE__); \
    return 1; } } while (0)

static void fill_pattern(uint8_t* buf, uint64_t blk, uint32_t seed) {
    for (uint32_t k = 0; k < kBlockBytes; ++k)
        buf[k] = uint8_t((blk * 37u + k * 13u + seed * 17u + 0x5Au) & 0xFFu);
}

static int run_single_suite(int gpu_id, uint32_t index, uint32_t qid, int bench_iters, uint64_t fua_block) {
    MCHECK(musaSetDevice(gpu_id));
    musaStream_t stream = nullptr;
    MCHECK(musaStreamCreate(&stream));

    LocalLinkOptions opt{};
    opt.gpu = gpu_id;
    opt.index = index;
    opt.qid = qid;
    opt.ssd_id = index;
    LocalLink* link = nullptr;
    int rc = open_local_link(opt, &link);
    if (rc != 0) {
        fprintf(stderr, "[FAIL] open_local_link(gpu=%d, idx=%u, qid=%u) rc=%d\n", gpu_id, index, qid, rc);
        return 1;
    }
    LocalLinkState st0{};
    assert(query_local_link_state(link, &st0) == 0);
    printf("[OPEN] gpu=%d idx=%u qid=%u depth=%u lifecycle=%u\n",
           gpu_id, index, qid, st0.depth, (unsigned)st0.lifecycle);

    constexpr uint32_t kCap = 300;
    uint8_t *d_wbuf = nullptr, *d_rbuf = nullptr;
    IoRequest* d_reqs = nullptr;
    IoStatus* d_sts = nullptr;
    uint32_t* d_cnt = nullptr;
    IoBatch* d_batch = nullptr;

    MCHECK(musaMalloc(&d_wbuf, size_t(kCap) * kBlockBytes));
    MCHECK(musaMalloc(&d_rbuf, size_t(kCap) * kBlockBytes));
    MCHECK(musaMalloc(&d_reqs, kCap * sizeof(IoRequest)));
    MCHECK(musaMalloc(&d_sts, kCap * sizeof(IoStatus)));
    MCHECK(musaMalloc(&d_cnt, sizeof(uint32_t)));
    MCHECK(musaMalloc(&d_batch, sizeof(IoBatch)));

    IoBatch hb{local_device_handle(link), {d_reqs, d_cnt, kCap}, d_sts};
    MCHECK(musaMemcpy(d_batch, &hb, sizeof(hb), musaMemcpyHostToDevice));

    std::vector<uint8_t> h_w(size_t(kCap) * kBlockBytes), h_r(size_t(kCap) * kBlockBytes);
    std::vector<IoRequest> h_reqs(kCap);
    std::vector<IoStatus> h_sts(kCap);

    // 1. Gradient Write(FUA) + Readback: 0, 1, 16, 255, 256, 257
    const uint32_t counts[] = {0, 1, 16, 255, 256, 257};
    for (uint32_t cnt : counts) {
        uint64_t base_blk = 2000 + uint64_t(cnt) * 512;
        for (uint32_t i = 0; i < cnt; ++i) {
            fill_pattern(h_w.data() + size_t(i) * kBlockBytes, base_blk + i, 1 + index);
            h_reqs[i] = {base_blk + i, d_wbuf + size_t(i) * kBlockBytes, 0};
        }
        if (cnt > 0) {
            MCHECK(musaMemcpy(d_wbuf, h_w.data(), size_t(cnt) * kBlockBytes, musaMemcpyHostToDevice));
            MCHECK(musaMemcpy(d_reqs, h_reqs.data(), cnt * sizeof(IoRequest), musaMemcpyHostToDevice));
        }
        MCHECK(musaMemcpy(d_cnt, &cnt, sizeof(cnt), musaMemcpyHostToDevice));
        assert(submit_local_batches(d_batch, 1, stream, Operation::Write) == 0);
        assert(finish_local_batches(d_batch, 1, stream, ReadPolicy::Fused) == 0);

        for (uint32_t i = 0; i < cnt; ++i)
            h_reqs[i] = {base_blk + i, d_rbuf + size_t(i) * kBlockBytes, 0};
        if (cnt > 0) {
            MCHECK(musaMemset(d_rbuf, 0xAA, size_t(cnt) * kBlockBytes));
            MCHECK(musaMemcpy(d_reqs, h_reqs.data(), cnt * sizeof(IoRequest), musaMemcpyHostToDevice));
        }
        assert(submit_local_batches(d_batch, 1, stream, Operation::Read) == 0);
        assert(finish_local_batches(d_batch, 1, stream, ReadPolicy::Pipelined) == 0);
        MCHECK(musaStreamSynchronize(stream));

        if (cnt > 0) {
            MCHECK(musaMemcpy(h_sts.data(), d_sts, cnt * sizeof(IoStatus), musaMemcpyDeviceToHost));
            MCHECK(musaMemcpy(h_r.data(), d_rbuf, size_t(cnt) * kBlockBytes, musaMemcpyDeviceToHost));
            for (uint32_t i = 0; i < cnt; ++i) {
                if (h_sts[i].code != IoCode::Success) {
                    fprintf(stderr, "[FAIL] cnt=%u slot=%u code=%u\n", cnt, i, (unsigned)h_sts[i].code);
                    return 1;
                }
            }
            if (std::memcmp(h_w.data(), h_r.data(), size_t(cnt) * kBlockBytes) != 0) {
                size_t errs = 0;
                for (size_t b = 0; b < size_t(cnt) * kBlockBytes; ++b)
                    if (h_w[b] != h_r[b]) ++errs;
                fprintf(stderr, "[FAIL] cnt=%u DATA MISMATCH: %zu / %zu bytes wrong!\n",
                        cnt, errs, size_t(cnt) * kBlockBytes);
                return 1;
            }
        }
        printf("[PASS] gradient Write+Read cnt=%3u (0 byte errors)\n", cnt);
    }

    // 2. Dynamic MUSA Graph Replay (0 / 16 / 257 with scattered addresses)
    {
        musaGraph_t g = nullptr;
        musaGraphExec_t exec = nullptr;
        MCHECK(musaStreamBeginCapture(stream, musaStreamCaptureModeThreadLocal));
        assert(submit_local_batches(d_batch, 1, stream, Operation::Read) == 0);
        assert(finish_local_batches(d_batch, 1, stream, ReadPolicy::Pipelined) == 0);
        MCHECK(musaStreamEndCapture(stream, &g));
        MCHECK(musaGraphInstantiate(&exec, g, nullptr, nullptr, 0));
        MCHECK(musaGraphDestroy(g));

        const uint32_t gcnts[] = {0, 16, 257};
        for (uint32_t cnt : gcnts) {
            uint64_t base_blk = 2000 + uint64_t(cnt) * 512;
            for (uint32_t i = 0; i < cnt; ++i) {
                fill_pattern(h_w.data() + size_t(i) * kBlockBytes, base_blk + i, 1 + index);
                uint32_t dst_slot = cnt - 1 - i; // scattered reverse order
                h_reqs[i] = {base_blk + i, d_rbuf + size_t(dst_slot) * kBlockBytes, 0};
            }
            if (cnt > 0) {
                MCHECK(musaMemset(d_rbuf, 0xDD, size_t(cnt) * kBlockBytes));
                MCHECK(musaMemcpy(d_reqs, h_reqs.data(), cnt * sizeof(IoRequest), musaMemcpyHostToDevice));
            }
            MCHECK(musaMemcpy(d_cnt, &cnt, sizeof(cnt), musaMemcpyHostToDevice));
            MCHECK(musaGraphLaunch(exec, stream));
            MCHECK(musaStreamSynchronize(stream));
            if (cnt > 0) {
                MCHECK(musaMemcpy(h_r.data(), d_rbuf, size_t(cnt) * kBlockBytes, musaMemcpyDeviceToHost));
                for (uint32_t i = 0; i < cnt; ++i) {
                    uint32_t dst_slot = cnt - 1 - i;
                    assert(std::memcmp(h_r.data() + size_t(dst_slot) * kBlockBytes,
                                       h_w.data() + size_t(i) * kBlockBytes, kBlockBytes) == 0);
                }
            }
        }
        MCHECK(musaGraphExecDestroy(exec));
        printf("[PASS] Dynamic MUSA Graph replay (0 / 16 / 257 scattered) on real NVMe!\n");
    }

    // 3. Dedicated FUA Write block for post-rebind CPU verify
    if (fua_block > 0) {
        fill_pattern(h_w.data(), fua_block, 99);
        uint32_t one = 1;
        h_reqs[0] = {fua_block, d_wbuf, 0};
        MCHECK(musaMemcpy(d_wbuf, h_w.data(), kBlockBytes, musaMemcpyHostToDevice));
        MCHECK(musaMemcpy(d_reqs, h_reqs.data(), sizeof(IoRequest), musaMemcpyHostToDevice));
        MCHECK(musaMemcpy(d_cnt, &one, sizeof(one), musaMemcpyHostToDevice));
        assert(submit_local_batches(d_batch, 1, stream, Operation::Write) == 0);
        assert(finish_local_batches(d_batch, 1, stream, ReadPolicy::Fused) == 0);
        MCHECK(musaStreamSynchronize(stream));
        printf("[PASS] FUA wrote verification block %llu (seed=99)\n", (unsigned long long)fua_block);
    }

    // 4. Performance Benchmark (bs = 1, 16, 64, 255)
    printf("\n=== Single-Disk Performance (gpu=%d idx=%u qid=%u, iters=%d) ===\n", gpu_id, index, qid, bench_iters);
    const uint32_t bss[] = {1, 16, 64, 255};
    for (uint32_t bs : bss) {
        uint64_t base_blk = 2000 + 255ULL * 512;
        for (uint32_t i = 0; i < bs; ++i)
            h_reqs[i] = {base_blk + i, d_rbuf + size_t(i) * kBlockBytes, 0};
        MCHECK(musaMemcpy(d_reqs, h_reqs.data(), bs * sizeof(IoRequest), musaMemcpyHostToDevice));
        MCHECK(musaMemcpy(d_cnt, &bs, sizeof(bs), musaMemcpyHostToDevice));

        // Warmup
        for (int w = 0; w < 5; ++w) {
            assert(submit_local_batches(d_batch, 1, stream, Operation::Read) == 0);
            assert(finish_local_batches(d_batch, 1, stream, ReadPolicy::Pipelined) == 0);
        }
        MCHECK(musaStreamSynchronize(stream));

        std::vector<double> lats(bench_iters);
        auto t_start = std::chrono::steady_clock::now();
        for (int it = 0; it < bench_iters; ++it) {
            auto t0 = std::chrono::steady_clock::now();
            assert(submit_local_batches(d_batch, 1, stream, Operation::Read) == 0);
            assert(finish_local_batches(d_batch, 1, stream, ReadPolicy::Pipelined) == 0);
            MCHECK(musaStreamSynchronize(stream));
            lats[it] = std::chrono::duration<double, std::micro>(std::chrono::steady_clock::now() - t0).count();
        }
        double total_s = std::chrono::duration<double>(std::chrono::steady_clock::now() - t_start).count();
        std::sort(lats.begin(), lats.end());
        double p50 = lats[bench_iters / 2];
        double p99 = lats[(bench_iters * 99) / 100];
        double iops = (double(bench_iters) * bs) / total_s;
        double gibs = (iops * 4096.0) / (1024.0 * 1024.0 * 1024.0);
        printf("bs=%3u: P50=%7.1f us  P99=%7.1f us  IOPS=%9.0f  BW=%.3f GiB/s\n",
               bs, p50, p99, iops, gibs);
    }

    LocalLinkState st1{};
    assert(query_local_link_state(link, &st1) == 0);
    printf("[STATS] batches=%llu submitted=%llu data_reads=%llu failures=%llu fault=%u\n",
           (unsigned long long)st1.statistics.batches, (unsigned long long)st1.statistics.nvme_submitted,
           (unsigned long long)st1.statistics.data_reads, (unsigned long long)st1.statistics.failures, st1.fault);
    assert(st1.fault == 0 && st1.statistics.failures == 0);

    assert(close_local_link(&link) == 0);
    musaStreamDestroy(stream);
    musaFree(d_wbuf); musaFree(d_rbuf); musaFree(d_reqs); musaFree(d_sts); musaFree(d_cnt); musaFree(d_batch);
    return 0;
}

static int run_4x4_stress(int seconds) {
    const int gpus[4] = {0, 2, 4, 6};
    std::atomic<int> ready{0}, go{0}, failed{0};
    std::atomic<uint64_t> total_ios{0};
    double per_gpu_iops[4] = {};
    double per_gpu_p50[4] = {};
    double per_gpu_p99[4] = {};
    uint64_t per_gpu_ios[4] = {};

    std::vector<std::thread> ths;
    for (int t = 0; t < 4; ++t) {
        ths.emplace_back([&, t]() {
            int gpu_id = gpus[t];
            if (musaSetDevice(gpu_id) != musaSuccess) { failed = 1; return; }
            musaStream_t stream = nullptr;
            if (musaStreamCreate(&stream) != musaSuccess) { failed = 1; return; }

            LocalLinkOptions opt{};
            opt.gpu = gpu_id;
            opt.index = uint32_t(t);
            opt.qid = 1;
            opt.ssd_id = uint32_t(t);
            LocalLink* link = nullptr;
            if (open_local_link(opt, &link) != 0) { failed = 1; return; }

            constexpr uint32_t kBs = 255;
            uint8_t *d_w = nullptr, *d_r = nullptr;
            IoRequest* d_reqs = nullptr;
            IoStatus* d_sts = nullptr;
            uint32_t* d_cnt = nullptr;
            IoBatch* d_batch = nullptr;
            musaMalloc(&d_w, size_t(kBs) * kBlockBytes);
            musaMalloc(&d_r, size_t(kBs) * kBlockBytes);
            musaMalloc(&d_reqs, kBs * sizeof(IoRequest));
            musaMalloc(&d_sts, kBs * sizeof(IoStatus));
            musaMalloc(&d_cnt, sizeof(uint32_t));
            musaMalloc(&d_batch, sizeof(IoBatch));
            IoBatch hb{local_device_handle(link), {d_reqs, d_cnt, kBs}, d_sts};
            musaMemcpy(d_batch, &hb, sizeof(hb), musaMemcpyHostToDevice);

            // Preseed 255 blocks on this disk
            std::vector<uint8_t> h_w(size_t(kBs) * kBlockBytes), h_r(size_t(kBs) * kBlockBytes);
            std::vector<IoRequest> h_reqs(kBs);
            uint64_t base_blk = 4000;
            for (uint32_t i = 0; i < kBs; ++i) {
                fill_pattern(h_w.data() + size_t(i) * kBlockBytes, base_blk + i, 10 + t);
                h_reqs[i] = {base_blk + i, d_w + size_t(i) * kBlockBytes, 0};
            }
            musaMemcpy(d_w, h_w.data(), h_w.size(), musaMemcpyHostToDevice);
            musaMemcpy(d_reqs, h_reqs.data(), kBs * sizeof(IoRequest), musaMemcpyHostToDevice);
            musaMemcpy(d_cnt, &kBs, sizeof(kBs), musaMemcpyHostToDevice);
            if (submit_local_batches(d_batch, 1, stream, Operation::Write) != 0 ||
                finish_local_batches(d_batch, 1, stream, ReadPolicy::Fused) != 0 ||
                musaStreamSynchronize(stream) != musaSuccess) { failed = 1; return; }

            // Point requests to d_r for read stress
            for (uint32_t i = 0; i < kBs; ++i)
                h_reqs[i] = {base_blk + i, d_r + size_t(i) * kBlockBytes, 0};
            musaMemcpy(d_reqs, h_reqs.data(), kBs * sizeof(IoRequest), musaMemcpyHostToDevice);

            // Capture MUSA Graph for stress loop!
            musaGraph_t g = nullptr;
            musaGraphExec_t exec = nullptr;
            musaStreamBeginCapture(stream, musaStreamCaptureModeThreadLocal);
            if (submit_local_batches(d_batch, 1, stream, Operation::Read) != 0 ||
                finish_local_batches(d_batch, 1, stream, ReadPolicy::Pipelined) != 0) {
                failed = 1; return;
            }
            musaStreamEndCapture(stream, &g);
            musaGraphInstantiate(&exec, g, nullptr, nullptr, 0);
            musaGraphDestroy(g);

            ready.fetch_add(1);
            while (!go.load()) std::this_thread::yield();

            std::vector<double> lats;
            lats.reserve(40000);
            auto t_begin = std::chrono::steady_clock::now();
            auto t_end = t_begin + std::chrono::seconds(seconds);
            uint64_t waves = 0;
            while (std::chrono::steady_clock::now() < t_end && !failed.load()) {
                auto w0 = std::chrono::steady_clock::now();
                if (musaGraphLaunch(exec, stream) != musaSuccess || musaStreamSynchronize(stream) != musaSuccess) {
                    failed = 1; break;
                }
                double us = std::chrono::duration<double, std::micro>(std::chrono::steady_clock::now() - w0).count();
                lats.push_back(us);
                ++waves;
                // Periodic full-buffer byte verification (every 500 waves + final wave)
                if ((waves % 500) == 1) {
                    musaMemcpy(h_r.data(), d_r, h_r.size(), musaMemcpyDeviceToHost);
                    if (std::memcmp(h_r.data(), h_w.data(), h_r.size()) != 0) {
                        fprintf(stderr, "[FAIL] GPU %d / disk %d DATA CORRUPTION at wave %llu!\n",
                                gpu_id, t, (unsigned long long)waves);
                        failed = 1; break;
                    }
                }
            }
            double elapsed = std::chrono::duration<double>(std::chrono::steady_clock::now() - t_begin).count();
            // Final verification
            musaMemcpy(h_r.data(), d_r, h_r.size(), musaMemcpyDeviceToHost);
            if (std::memcmp(h_r.data(), h_w.data(), h_r.size()) != 0) failed = 1;

            LocalLinkState ls{};
            if (query_local_link_state(link, &ls) != 0 || ls.fault || ls.statistics.failures) failed = 1;

            std::sort(lats.begin(), lats.end());
            per_gpu_ios[t] = waves * kBs;
            per_gpu_iops[t] = double(per_gpu_ios[t]) / elapsed;
            per_gpu_p50[t] = lats.empty() ? 0 : lats[lats.size() / 2];
            per_gpu_p99[t] = lats.empty() ? 0 : lats[(lats.size() * 99) / 100];
            total_ios.fetch_add(per_gpu_ios[t]);

            musaGraphExecDestroy(exec);
            if (close_local_link(&link) != 0) failed = 1;
            musaStreamDestroy(stream);
            musaFree(d_w); musaFree(d_r); musaFree(d_reqs); musaFree(d_sts); musaFree(d_cnt); musaFree(d_batch);
        });
    }

    while (ready.load() < 4 && !failed.load()) std::this_thread::sleep_for(std::chrono::milliseconds(10));
    go.store(1);
    for (auto& th : ths) th.join();

    if (failed.load()) {
        fprintf(stderr, "[FAIL] 4x4 concurrent stress failed!\n");
        return 1;
    }
    double agg_iops = 0;
    printf("\n=== 4 GPU x 4 NVMe Concurrent MUSA Graph Stress (%d s, bs=255) ===\n", seconds);
    for (int t = 0; t < 4; ++t) {
        double gibs = (per_gpu_iops[t] * 4096.0) / (1024.0 * 1024.0 * 1024.0);
        printf("  GPU%d <-> nvme%d: %9llu IOs | %9.0f IOPS (%.3f GiB/s) | P50=%6.1f us  P99=%6.1f us | 0 errors\n",
               gpus[t], t, (unsigned long long)per_gpu_ios[t], per_gpu_iops[t], gibs, per_gpu_p50[t], per_gpu_p99[t]);
        agg_iops += per_gpu_iops[t];
    }
    double agg_gibs = (agg_iops * 4096.0) / (1024.0 * 1024.0 * 1024.0);
    printf("  AGGREGATE (4x4): %llu total 4KiB IOs | %.0f IOPS (%.3f GiB/s) | 0 silent errors\n",
           (unsigned long long)total_ios.load(), agg_iops, agg_gibs);
    return 0;
}

int main(int argc, char** argv) {
    if (argc >= 2 && std::strcmp(argv[1], "--4x4") == 0) {
        int sec = argc >= 3 ? std::atoi(argv[2]) : 20;
        return run_4x4_stress(sec);
    }
    int gpu = argc >= 2 ? std::atoi(argv[1]) : 0;
    uint32_t idx = argc >= 3 ? uint32_t(std::atoi(argv[2])) : 0;
    uint32_t qid = argc >= 4 ? uint32_t(std::atoi(argv[3])) : 1;
    int iters = argc >= 5 ? std::atoi(argv[4]) : 200;
    uint64_t fua_blk = argc >= 6 ? uint64_t(std::strtoull(argv[5], nullptr, 10)) : 500;
    return run_single_suite(gpu, idx, qid, iters, fua_blk);
}
