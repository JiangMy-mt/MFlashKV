// Minimal Reproducer UT for Same-Switch SSD -> GPU HBM P2P Write 256B Periodic Corruption
//
// What this UT verifies (on an already bound mflashkv_target.ko hbm=1 + target_hbm_musa):
//   1. Direction A (GPU HBM -> SSD, NVMe Write with FUA):
//      Writes a deterministic non-zero 4 KiB pattern from GPU HBM staging slot to `block_id`.
//      (Can be independently verified by CPU after rebinding native nvme driver!)
//   2. Direction B (SSD -> GPU HBM, NVMe Read into 0xAA pre-filled HBM page):
//      Pre-fills the HBM destination buffer with 0xAA, triggers NVMe Read of `block_id`
//      directly into GPU HBM (P2P PCIe MWr from SSD to GPU BAR2), waits for CQE == Success,
//      and inspects all 4096 bytes + 64B chunk map + first 256B hex dump.
//
// Observed failure signature on S5000 + same-switch NVMe (MPS=256B):
//   - NVMe CQE reports Success (SCT=0, SC=0, fault=0).
//   - GPU HBM -> SSD Write (FUA) lands 4096/4096 intact on disk (confirmed by CPU after rebind).
//   - SSD -> GPU HBM Read shows 2368/4096 bad bytes repeating every 256 B:
//     * bytes [0..107]   match expected data
//     * bytes [108..239] overwritten with 0x00 (NOT stale 0xAA!)
//     * bytes [240..255] corrupted / garbage
//     * 64B-chunk map: .X0X.X0X... (repeats 16 times across 4096 B)
//   - Same binary on cross-switch GPU <-> NVMe (via Root Complex, MPS=256B) passes 0/4096 bad bytes.
//
// Usage:
//   test_hbm_p2p_256b_repro <gpu_id> <target_index> [qid=1] [block_id=777] [rounds=3]
//
// Exit code:
//   0 = PASS (0 corrupted bytes across all rounds)
//   1 = FAIL (data corruption reproduced or setup/IO error)

#include "local_internal.hpp"
#include "mflashkv/musa_local.hpp"
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <musa_runtime.h>
#include <unistd.h>
#include <vector>

using namespace mflashkv;
using namespace mflashkv::musa;

#define MCHECK(x)                                                                          \
    do {                                                                                   \
        musaError_t _e = (x);                                                              \
        if (_e != musaSuccess) {                                                           \
            fprintf(stderr, "MUSA error %s:%d: %s\n", __FILE__, __LINE__,                  \
                    musaGetErrorString(_e));                                               \
            return 1;                                                                      \
        }                                                                                  \
    } while (0)

static uint8_t pattern_byte(uint64_t block_id, uint32_t offset, uint32_t round) {
    // Non-zero, non-0xAA deterministic pattern for easy visual inspection
    uint8_t v = static_cast<uint8_t>(((block_id * 37u + offset * 13u + round * 29u + 0x5Au) ^ 0xA5u) & 0xFFu);
    if (v == 0x00u || v == 0xAAu)
        v ^= 0x3Cu;
    return v;
}

static void print_diagnostic(const char* tag, const uint8_t* got, const uint8_t* exp, uint32_t round) {
    uint32_t bad = 0;
    uint32_t zero_bad = 0;
    uint32_t stale_aa = 0;
    int first_diff = -1;
    for (uint32_t i = 0; i < kBlockBytes; ++i) {
        if (got[i] != exp[i]) {
            if (first_diff < 0)
                first_diff = static_cast<int>(i);
            ++bad;
            if (got[i] == 0x00u)
                ++zero_bad;
            if (got[i] == 0xAAu)
                ++stale_aa;
        }
    }

    char chunk_map[65];
    for (uint32_t c = 0; c < 64; ++c) {
        bool all_match = true;
        bool all_zero = true;
        bool all_aa = true;
        for (uint32_t k = 0; k < 64; ++k) {
            uint8_t g = got[c * 64 + k];
            uint8_t e = exp[c * 64 + k];
            if (g != e) all_match = false;
            if (g != 0x00u) all_zero = false;
            if (g != 0xAAu) all_aa = false;
        }
        chunk_map[c] = all_match ? '.' : (all_zero ? '0' : (all_aa ? 'A' : 'X'));
    }
    chunk_map[64] = '\0';

    // Check 256B periodicity of mismatch pattern (per-64B-chunk match/fail pattern)
    bool periodic_256 = (bad > 0);
    for (uint32_t c = 4; c < 64 && periodic_256; ++c) {
        if (chunk_map[c] != chunk_map[c % 4])
            periodic_256 = false;
    }

    printf("[%s | ROUND %u] bad_bytes=%u/4096 (zero_overwrites=%u, stale_0xAA=%u) first_diff=%d chunk_periodic_256B=%s\n",
           tag, round, bad, zero_bad, stale_aa, first_diff, periodic_256 ? "YES" : "NO");
    printf("  64B-chunk map (.=match, 0=all-0x00, A=all-0xAA, X=partial):\n  %s\n", chunk_map);
    if (bad > 0) {
        printf("  First 256 bytes (16B/row, pre-fill was 0xAA):\n");
        for (uint32_t off = 0; off < 256; off += 16) {
            printf("    off %3u: got=", off);
            for (uint32_t k = 0; k < 16; ++k) printf("%02x", got[off + k]);
            printf(" exp=");
            for (uint32_t k = 0; k < 16; ++k) printf("%02x", exp[off + k]);
            printf("\n");
        }
    }
}

__global__ void gpu_sleep_and_read_kernel(const uint8_t* raw_slot, uint8_t* out, uint64_t sleep_cycles,
                                          uint64_t* elapsed_cycles_out) {
    uint64_t t0 = clock64();
    if (sleep_cycles > 0) {
        while (static_cast<uint64_t>(clock64() - t0) < sleep_cycles) {
        }
    }
    __syncthreads();
    __threadfence_system();
    const volatile uint32_t* src32 = reinterpret_cast<const volatile uint32_t*>(raw_slot);
    uint32_t* dst32 = reinterpret_cast<uint32_t*>(out);
    for (uint32_t i = threadIdx.x; i < kBlockBytes / 4u; i += blockDim.x) {
        dst32[i] = src32[i];
    }
    __threadfence_system();
    if (threadIdx.x == 0 && elapsed_cycles_out) {
        *elapsed_cycles_out = static_cast<uint64_t>(clock64() - t0);
    }
}

int main(int argc, char** argv) {
    if (argc < 3) {
        fprintf(stderr, "Usage: %s <gpu_id> <target_index> [qid=1] [block_id=777] [rounds=3] [sleep_sec=0]\n", argv[0]);
        return 2;
    }
    const int gpu = std::atoi(argv[1]);
    const uint32_t idx = static_cast<uint32_t>(std::atoi(argv[2]));
    const uint32_t qid = (argc > 3) ? static_cast<uint32_t>(std::atoi(argv[3])) : 1u;
    const uint64_t block_id = (argc > 4) ? std::strtoull(argv[4], nullptr, 0) : 777ull;
    const uint32_t rounds = (argc > 5) ? static_cast<uint32_t>(std::atoi(argv[5])) : 3u;
    const uint32_t sleep_sec = (argc > 6) ? static_cast<uint32_t>(std::atoi(argv[6])) : 0u;

    MCHECK(musaSetDevice(gpu));
    musaDeviceProp prop{};
    MCHECK(musaGetDeviceProperties(&prop, gpu));
    musaStream_t stream = nullptr;
    MCHECK(musaStreamCreate(&stream));

    LocalLinkOptions opt{};
    opt.gpu = gpu;
    opt.index = idx;
    opt.qid = qid;
    LocalLink* link = nullptr;
    int rc = open_local_link(opt, &link);
    if (rc != 0) {
        fprintf(stderr, "[ERROR] open_local_link(gpu=%d, idx=%u, qid=%u) failed: rc=%d\n", gpu, idx, qid, rc);
        return 1;
    }

    LocalLinkState st{};
    rc = query_local_link_state(link, &st);
    if (rc != 0) {
        fprintf(stderr, "[ERROR] query_local_link_state failed: rc=%d\n", rc);
        (void)close_local_link(&link);
        return 1;
    }
    printf("[OPEN] gpu=%d idx=%u qid=%u depth=%u buffer_kind=%s (expect HBM=1)\n",
           gpu, idx, qid, st.depth, (st.buffer_kind == 1u) ? "HBM" : "DRAM");
    if (st.buffer_kind != 1u) {
        fprintf(stderr, "[ERROR] Target is NOT in HBM mode! Load mflashkv_target.ko with hbm=1 and start target_hbm_musa.\n");
        (void)close_local_link(&link);
        return 1;
    }

    detail::LocalDeviceLink dev_snap{};
    MCHECK(musaMemcpy(&dev_snap, local_device_handle(link), sizeof(dev_snap), musaMemcpyDeviceToHost));
    uint8_t* d_raw_slot0 = reinterpret_cast<uint8_t*>(dev_snap.data_addr);
    printf("[SLOT0] hbm_va=%p bar2_dma=0x%llx gpu_clock=%d kHz sleep_sec=%u\n",
           static_cast<void*>(d_raw_slot0), static_cast<unsigned long long>(dev_snap.data_dma[0]),
           prop.clockRate, sleep_sec);

    uint8_t *d_tx = nullptr, *d_rx = nullptr, *d_gpu_delayed = nullptr;
    uint64_t* d_cycles = nullptr;
    IoRequest* d_req = nullptr;
    IoStatus* d_st = nullptr;
    uint32_t* d_cnt = nullptr;
    IoBatch* d_batch = nullptr;
    MCHECK(musaMalloc(&d_tx, kBlockBytes));
    MCHECK(musaMalloc(&d_rx, kBlockBytes));
    MCHECK(musaMalloc(&d_gpu_delayed, kBlockBytes));
    MCHECK(musaMalloc(&d_cycles, sizeof(uint64_t)));
    MCHECK(musaMalloc(&d_req, sizeof(IoRequest)));
    MCHECK(musaMalloc(&d_st, sizeof(IoStatus)));
    MCHECK(musaMalloc(&d_cnt, sizeof(uint32_t)));
    MCHECK(musaMalloc(&d_batch, sizeof(IoBatch)));

    uint32_t one = 1;
    MCHECK(musaMemcpy(d_cnt, &one, sizeof(one), musaMemcpyHostToDevice));
    IoBatch hb{local_device_handle(link), {d_req, d_cnt, 1}, d_st};
    MCHECK(musaMemcpy(d_batch, &hb, sizeof(hb), musaMemcpyHostToDevice));

    std::vector<uint8_t> h_exp(kBlockBytes), h_got(kBlockBytes);
    uint32_t failed_rounds = 0;

    for (uint32_t r = 0; r < rounds; ++r) {
        for (uint32_t k = 0; k < kBlockBytes; ++k)
            h_exp[k] = pattern_byte(block_id, k, r);

        // Step 1: GPU HBM -> SSD (NVMe Write with FUA)
        MCHECK(musaMemcpy(d_tx, h_exp.data(), kBlockBytes, musaMemcpyHostToDevice));
        IoRequest wreq{block_id, d_tx, 0};
        MCHECK(musaMemcpy(d_req, &wreq, sizeof(wreq), musaMemcpyHostToDevice));
        if (submit_local_batches(d_batch, 1, stream, Operation::Write) != 0 ||
            finish_local_batches(d_batch, 1, stream, ReadPolicy::Fused) != 0) {
            fprintf(stderr, "[ERROR] Write launch failed on round %u\n", r);
            failed_rounds++;
            break;
        }
        MCHECK(musaStreamSynchronize(stream));
        IoStatus wst{};
        MCHECK(musaMemcpy(&wst, d_st, sizeof(wst), musaMemcpyDeviceToHost));
        if (wst.code != IoCode::Success) {
            fprintf(stderr, "[ERROR] Round %u Write CQE failed: code=%u sct=%u sc=%u\n",
                    r, static_cast<unsigned>(wst.code), wst.nvme_sct, wst.nvme_sc);
            failed_rounds++;
            break;
        }

        // Step 2: Pre-fill BOTH raw HBM DMA slot0 (where SSD DMAs!) AND d_rx with 0xAA,
        // then trigger SSD -> GPU HBM (NVMe Read)
        MCHECK(musaMemset(d_raw_slot0, 0xAA, kBlockBytes));
        MCHECK(musaMemset(d_rx, 0xAA, kBlockBytes));
        MCHECK(musaDeviceSynchronize());
        IoRequest rreq{block_id, d_rx, 0};
        MCHECK(musaMemcpy(d_req, &rreq, sizeof(rreq), musaMemcpyHostToDevice));

        if (submit_local_batches(d_batch, 1, stream, Operation::Read) != 0) {
            fprintf(stderr, "[ERROR] Read submit failed on round %u\n", r);
            failed_rounds++;
            break;
        }

        if (sleep_sec > 0) {
            // Ensure SQ doorbell has been rung and submit kernel has exited completely.
            MCHECK(musaStreamSynchronize(stream));

            // (A) CPU sleep BEFORE any GPU thread or CE reads raw_slot0 or CQ
            printf("[SLEEP-TEST A] SQDB rung; CPU sleeping %u s BEFORE any read of HBM slot0...\n", sleep_sec);
            fflush(stdout);
            sleep(sleep_sec);
            MCHECK(musaMemcpy(h_got.data(), d_raw_slot0, kBlockBytes, musaMemcpyDeviceToHost));
            print_diagnostic("AFTER_CPU_SLEEP_CE_RAW_SLOT0", h_got.data(), h_exp.data(), r);

            // (B) GPU in-kernel busy-wait sleep (`clock64()`) + system-fenced volatile load of raw_slot0
            const uint64_t target_cycles =
                static_cast<uint64_t>(sleep_sec) * static_cast<uint64_t>(prop.clockRate > 0 ? prop.clockRate : 1000000) * 1000ULL;
            MCHECK(musaMemset(d_gpu_delayed, 0xEE, kBlockBytes));
            auto t_gpu0 = std::chrono::steady_clock::now();
            gpu_sleep_and_read_kernel<<<1, 256, 0, stream>>>(d_raw_slot0, d_gpu_delayed, target_cycles, d_cycles);
            MCHECK(musaStreamSynchronize(stream));
            double gpu_ms =
                std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t_gpu0).count();
            uint64_t h_cycles = 0;
            MCHECK(musaMemcpy(&h_cycles, d_cycles, sizeof(h_cycles), musaMemcpyDeviceToHost));
            printf("[SLEEP-TEST B] GPU kernel spun %llu cycles (wall=%.1f ms) then volatile-read raw_slot0:\n",
                   static_cast<unsigned long long>(h_cycles), gpu_ms);
            MCHECK(musaMemcpy(h_got.data(), d_gpu_delayed, kBlockBytes, musaMemcpyDeviceToHost));
            print_diagnostic("AFTER_GPU_SLEEP_VOLATILE_RAW_SLOT0", h_got.data(), h_exp.data(), r);
        }

        if (finish_local_batches(d_batch, 1, stream, ReadPolicy::Fused) != 0) {
            fprintf(stderr, "[ERROR] Read finish failed on round %u\n", r);
            failed_rounds++;
            break;
        }
        MCHECK(musaStreamSynchronize(stream));
        IoStatus rst{};
        MCHECK(musaMemcpy(&rst, d_st, sizeof(rst), musaMemcpyDeviceToHost));
        if (rst.code != IoCode::Success) {
            fprintf(stderr, "[ERROR] Round %u Read CQE failed: code=%u sct=%u sc=%u\n",
                    r, static_cast<unsigned>(rst.code), rst.nvme_sct, rst.nvme_sc);
            failed_rounds++;
            break;
        }

        MCHECK(musaMemcpy(h_got.data(), d_rx, kBlockBytes, musaMemcpyDeviceToHost));
        print_diagnostic("FINISH_BATCH_DRX", h_got.data(), h_exp.data(), r);

        if (sleep_sec > 0) {
            // (C) Extra CPU sleep AFTER finish_local_batches (after CQE drained & CQDB rung), then re-read raw_slot0
            printf("[SLEEP-TEST C] finish_local_batches done; CPU sleeping another %u s then re-reading raw_slot0...\n",
                   sleep_sec);
            fflush(stdout);
            sleep(sleep_sec);
            MCHECK(musaMemcpy(h_got.data(), d_raw_slot0, kBlockBytes, musaMemcpyDeviceToHost));
            print_diagnostic("POST_FINISH_CPU_SLEEP_RAW_SLOT0", h_got.data(), h_exp.data(), r);
        }

        if (std::memcmp(h_got.data(), h_exp.data(), kBlockBytes) != 0)
            ++failed_rounds;
    }

    (void)query_local_link_state(link, &st);
    printf("[SUMMARY] block=%llu rounds=%u failed_rounds=%u fault=%u failures=%llu\n",
           static_cast<unsigned long long>(block_id), rounds, failed_rounds, st.fault,
           static_cast<unsigned long long>(st.statistics.failures));

    musaFree(d_tx);
    musaFree(d_rx);
    musaFree(d_gpu_delayed);
    musaFree(d_cycles);
    musaFree(d_req);
    musaFree(d_st);
    musaFree(d_cnt);
    musaFree(d_batch);
    musaStreamDestroy(stream);
    (void)close_local_link(&link);

    if (failed_rounds == 0) {
        printf("[RESULT] PASS (SSD -> GPU HBM P2P Write 4096/4096 exact match)\n");
        return 0;
    }
    printf("[RESULT] FAIL (SSD -> GPU HBM P2P Write corruption reproduced!)\n");
    return 1;
}
