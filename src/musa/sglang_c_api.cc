#include "mflashkv/sglang_c_api.h"
#include "mflashkv/musa_local.hpp"

#include <algorithm>
#include <cerrno>
#include <cstdarg>
#include <cstdio>
#include <cstring>
#include <musa_runtime.h>
#include <mutex>
#include <vector>

using namespace mflashkv;
using namespace mflashkv::musa;

namespace {

struct SglangLinkHandle {
    std::mutex mu;
    int gpu_id = 0;
    uint32_t disk_index = 0;
    uint32_t qid = 1;
    uint32_t max_blocks = 0;
    LocalLink* link = nullptr;
    musaStream_t stream = nullptr;

    uint8_t* d_staging = nullptr;
    IoRequest* d_reqs = nullptr;
    IoStatus* d_sts = nullptr;
    uint32_t* d_cnt = nullptr;
    IoBatch* d_batch = nullptr;

    std::vector<IoRequest> h_reqs;
    std::vector<IoStatus> h_sts;
    std::vector<uint8_t> h_tail_pad;

    uint64_t write_blocks_ok = 0;

    char last_error[256] = {};

    void set_error(const char* fmt, ...) {
        va_list ap;
        va_start(ap, fmt);
        std::vsnprintf(last_error, sizeof(last_error), fmt, ap);
        va_end(ap);
    }
};

static int set_device_checked(SglangLinkHandle* h) {
    musaError_t err = musaSetDevice(h->gpu_id);
    if (err != musaSuccess) {
        h->set_error("musaSetDevice(%d) failed: %s", h->gpu_id, musaGetErrorString(err));
        return -EIO;
    }
    return 0;
}

static void destroy_handle(SglangLinkHandle* h) {
    if (!h)
        return;
    if (h->gpu_id >= 0) {
        (void)musaSetDevice(h->gpu_id);
    }
    if (h->d_staging)
        (void)musaFree(h->d_staging);
    if (h->d_reqs)
        (void)musaFree(h->d_reqs);
    if (h->d_sts)
        (void)musaFree(h->d_sts);
    if (h->d_cnt)
        (void)musaFree(h->d_cnt);
    if (h->d_batch)
        (void)musaFree(h->d_batch);
    if (h->stream)
        (void)musaStreamDestroy(h->stream);
    if (h->link)
        (void)close_local_link(&h->link);
    delete h;
}

static int run_chunk_io(
    SglangLinkHandle* h,
    const uint64_t* block_ids,
    uint32_t chunk_blocks,
    uint8_t* device_buf,
    Operation op) {
    for (uint32_t i = 0; i < chunk_blocks; ++i) {
        h->h_reqs[i] = IoRequest{
            block_ids[i],
            device_buf + static_cast<size_t>(i) * kBlockBytes,
            0u,
        };
    }

    musaError_t err = musaMemcpyAsync(
        h->d_reqs,
        h->h_reqs.data(),
        static_cast<size_t>(chunk_blocks) * sizeof(IoRequest),
        musaMemcpyHostToDevice,
        h->stream);
    if (err != musaSuccess) {
        h->set_error("musaMemcpyAsync(d_reqs) failed: %s", musaGetErrorString(err));
        return -EIO;
    }

    err = musaMemcpyAsync(
        h->d_cnt,
        &chunk_blocks,
        sizeof(chunk_blocks),
        musaMemcpyHostToDevice,
        h->stream);
    if (err != musaSuccess) {
        h->set_error("musaMemcpyAsync(d_cnt) failed: %s", musaGetErrorString(err));
        return -EIO;
    }

    int rc = submit_local_batches(h->d_batch, 1, h->stream, op);
    if (rc != 0) {
        h->set_error("submit_local_batches(op=%u) failed rc=%d", static_cast<unsigned>(op), rc);
        return rc < 0 ? rc : -EIO;
    }

    ReadPolicy policy = (op == Operation::Write) ? ReadPolicy::Fused : ReadPolicy::Pipelined;
    rc = finish_local_batches(h->d_batch, 1, h->stream, policy);
    if (rc != 0) {
        h->set_error("finish_local_batches(op=%u) failed rc=%d", static_cast<unsigned>(op), rc);
        return rc < 0 ? rc : -EIO;
    }

    err = musaMemcpyAsync(
        h->h_sts.data(),
        h->d_sts,
        static_cast<size_t>(chunk_blocks) * sizeof(IoStatus),
        musaMemcpyDeviceToHost,
        h->stream);
    if (err != musaSuccess) {
        h->set_error("musaMemcpyAsync(d_sts) failed: %s", musaGetErrorString(err));
        return -EIO;
    }

    err = musaStreamSynchronize(h->stream);
    if (err != musaSuccess) {
        h->set_error("musaStreamSynchronize failed: %s", musaGetErrorString(err));
        return -EIO;
    }

    for (uint32_t i = 0; i < chunk_blocks; ++i) {
        if (h->h_sts[i].code != IoCode::Success) {
            h->set_error(
                "NVMe IO failed at chunk_idx=%u block=%llu code=%u sct=0x%x sc=0x%x",
                i,
                static_cast<unsigned long long>(block_ids[i]),
                static_cast<unsigned>(h->h_sts[i].code),
                static_cast<unsigned>(h->h_sts[i].nvme_sct),
                static_cast<unsigned>(h->h_sts[i].nvme_sc));
            return -EIO;
        }
    }
    if (op == Operation::Write)
        h->write_blocks_ok += chunk_blocks;
    return 0;
}

} // namespace

extern "C" {

int mflashkv_sglang_open(
    int gpu_id,
    uint32_t disk_index,
    uint32_t qid,
    uint32_t max_blocks_per_call,
    void** out_handle) {
    if (!out_handle || gpu_id < 0 || qid == 0)
        return -EINVAL;
    *out_handle = nullptr;

    if (max_blocks_per_call == 0)
        max_blocks_per_call = 1024;

    auto* h = new (std::nothrow) SglangLinkHandle();
    if (!h)
        return -ENOMEM;

    h->gpu_id = gpu_id;
    h->disk_index = disk_index;
    h->qid = qid;
    h->max_blocks = max_blocks_per_call;
    h->h_reqs.resize(max_blocks_per_call);
    h->h_sts.resize(max_blocks_per_call);
    h->h_tail_pad.resize(kBlockBytes, 0);

    if (set_device_checked(h) != 0) {
        destroy_handle(h);
        return -EIO;
    }

    musaError_t err = musaStreamCreateWithFlags(&h->stream, musaStreamNonBlocking);
    if (err != musaSuccess) {
        destroy_handle(h);
        return -EIO;
    }

    LocalLinkOptions opt{};
    opt.gpu = gpu_id;
    opt.index = disk_index;
    opt.qid = qid;
    opt.ssd_id = disk_index;
    int rc = open_local_link(opt, &h->link);
    if (rc != 0) {
        destroy_handle(h);
        return rc < 0 ? rc : -EIO;
    }

    size_t staging_bytes = static_cast<size_t>(max_blocks_per_call) * kBlockBytes;
    if (musaMalloc(&h->d_staging, staging_bytes) != musaSuccess ||
        musaMalloc(&h->d_reqs, static_cast<size_t>(max_blocks_per_call) * sizeof(IoRequest)) != musaSuccess ||
        musaMalloc(&h->d_sts, static_cast<size_t>(max_blocks_per_call) * sizeof(IoStatus)) != musaSuccess ||
        musaMalloc(&h->d_cnt, sizeof(uint32_t)) != musaSuccess ||
        musaMalloc(&h->d_batch, sizeof(IoBatch)) != musaSuccess) {
        destroy_handle(h);
        return -ENOMEM;
    }

    IoBatch hb{
        local_device_handle(h->link),
        {h->d_reqs, h->d_cnt, max_blocks_per_call},
        h->d_sts,
    };
    if (musaMemcpy(h->d_batch, &hb, sizeof(hb), musaMemcpyHostToDevice) != musaSuccess) {
        destroy_handle(h);
        return -EIO;
    }

    *out_handle = h;
    return 0;
}

int mflashkv_sglang_write_blocks(
    void* handle,
    const uint64_t* block_ids,
    uint32_t num_blocks,
    const void* host_src_ptr,
    size_t total_bytes) {
    auto* h = static_cast<SglangLinkHandle*>(handle);
    if (!h)
        return -EINVAL;
    if (num_blocks == 0)
        return 0;
    if (!block_ids || (!host_src_ptr && total_bytes > 0))
        return -EINVAL;
    if (total_bytes > static_cast<size_t>(num_blocks) * kBlockBytes)
        return -EINVAL;

    std::lock_guard<std::mutex> lock(h->mu);
    h->last_error[0] = '\0';
    int rc = set_device_checked(h);
    if (rc != 0)
        return rc;

    const auto* src = static_cast<const uint8_t*>(host_src_ptr);
    size_t byte_offset = 0;
    uint32_t block_offset = 0;

    while (block_offset < num_blocks) {
        uint32_t chunk_blocks = std::min(h->max_blocks, num_blocks - block_offset);
        size_t chunk_cap = static_cast<size_t>(chunk_blocks) * kBlockBytes;
        size_t remaining = (byte_offset < total_bytes) ? (total_bytes - byte_offset) : 0;
        size_t copy_bytes = std::min(chunk_cap, remaining);

        if (copy_bytes > 0) {
            size_t full_blocks_bytes = (copy_bytes / kBlockBytes) * kBlockBytes;
            size_t tail_bytes = copy_bytes - full_blocks_bytes;

            if (full_blocks_bytes > 0) {
                musaError_t err = musaMemcpyAsync(
                    h->d_staging,
                    src + byte_offset,
                    full_blocks_bytes,
                    musaMemcpyHostToDevice,
                    h->stream);
                if (err != musaSuccess) {
                    h->set_error("H2D full_blocks failed: %s", musaGetErrorString(err));
                    return -EIO;
                }
            }
            if (tail_bytes > 0) {
                std::memcpy(h->h_tail_pad.data(), src + byte_offset + full_blocks_bytes, tail_bytes);
                std::memset(h->h_tail_pad.data() + tail_bytes, 0, kBlockBytes - tail_bytes);
                musaError_t err = musaMemcpyAsync(
                    h->d_staging + full_blocks_bytes,
                    h->h_tail_pad.data(),
                    kBlockBytes,
                    musaMemcpyHostToDevice,
                    h->stream);
                if (err != musaSuccess) {
                    h->set_error("H2D tail block failed: %s", musaGetErrorString(err));
                    return -EIO;
                }
            }
            size_t filled_bytes = full_blocks_bytes + (tail_bytes > 0 ? kBlockBytes : 0);
            if (filled_bytes < chunk_cap) {
                musaError_t err = musaMemsetAsync(
                    h->d_staging + filled_bytes, 0, chunk_cap - filled_bytes, h->stream);
                if (err != musaSuccess) {
                    h->set_error("zero pad staging failed: %s", musaGetErrorString(err));
                    return -EIO;
                }
            }
        } else {
            musaError_t err = musaMemsetAsync(h->d_staging, 0, chunk_cap, h->stream);
            if (err != musaSuccess) {
                h->set_error("zero staging failed: %s", musaGetErrorString(err));
                return -EIO;
            }
        }

        rc = run_chunk_io(h, block_ids + block_offset, chunk_blocks, h->d_staging, Operation::Write);
        if (rc != 0)
            return rc;

        byte_offset += copy_bytes;
        block_offset += chunk_blocks;
    }
    return 0;
}

int mflashkv_sglang_read_blocks(
    void* handle,
    const uint64_t* block_ids,
    uint32_t num_blocks,
    void* host_dst_ptr,
    size_t total_bytes) {
    auto* h = static_cast<SglangLinkHandle*>(handle);
    if (!h)
        return -EINVAL;
    if (num_blocks == 0)
        return 0;
    if (!block_ids || (!host_dst_ptr && total_bytes > 0))
        return -EINVAL;
    if (total_bytes > static_cast<size_t>(num_blocks) * kBlockBytes)
        return -EINVAL;

    std::lock_guard<std::mutex> lock(h->mu);
    h->last_error[0] = '\0';
    int rc = set_device_checked(h);
    if (rc != 0)
        return rc;

    auto* dst = static_cast<uint8_t*>(host_dst_ptr);
    size_t byte_offset = 0;
    uint32_t block_offset = 0;

    while (block_offset < num_blocks) {
        uint32_t chunk_blocks = std::min(h->max_blocks, num_blocks - block_offset);
        rc = run_chunk_io(h, block_ids + block_offset, chunk_blocks, h->d_staging, Operation::Read);
        if (rc != 0)
            return rc;

        size_t chunk_cap = static_cast<size_t>(chunk_blocks) * kBlockBytes;
        size_t remaining = (byte_offset < total_bytes) ? (total_bytes - byte_offset) : 0;
        size_t copy_bytes = std::min(chunk_cap, remaining);
        if (copy_bytes > 0) {
            musaError_t err = musaMemcpyAsync(
                dst + byte_offset,
                h->d_staging,
                copy_bytes,
                musaMemcpyDeviceToHost,
                h->stream);
            if (err != musaSuccess) {
                h->set_error("D2H staging failed: %s", musaGetErrorString(err));
                return -EIO;
            }
            err = musaStreamSynchronize(h->stream);
            if (err != musaSuccess) {
                h->set_error("D2H sync failed: %s", musaGetErrorString(err));
                return -EIO;
            }
        }

        byte_offset += copy_bytes;
        block_offset += chunk_blocks;
    }
    return 0;
}

int mflashkv_sglang_write_device_blocks(
    void* handle,
    const uint64_t* block_ids,
    uint32_t num_blocks,
    const void* device_src_ptr) {
    auto* h = static_cast<SglangLinkHandle*>(handle);
    if (!h)
        return -EINVAL;
    if (num_blocks == 0)
        return 0;
    if (!block_ids || !device_src_ptr)
        return -EINVAL;

    std::lock_guard<std::mutex> lock(h->mu);
    h->last_error[0] = '\0';
    int rc = set_device_checked(h);
    if (rc != 0)
        return rc;

    auto* dev_ptr = const_cast<uint8_t*>(static_cast<const uint8_t*>(device_src_ptr));
    uint32_t block_offset = 0;
    while (block_offset < num_blocks) {
        uint32_t chunk_blocks = std::min(h->max_blocks, num_blocks - block_offset);
        rc = run_chunk_io(
            h,
            block_ids + block_offset,
            chunk_blocks,
            dev_ptr + static_cast<size_t>(block_offset) * kBlockBytes,
            Operation::Write);
        if (rc != 0)
            return rc;
        block_offset += chunk_blocks;
    }
    return 0;
}

int mflashkv_sglang_read_device_blocks(
    void* handle,
    const uint64_t* block_ids,
    uint32_t num_blocks,
    void* device_dst_ptr) {
    auto* h = static_cast<SglangLinkHandle*>(handle);
    if (!h)
        return -EINVAL;
    if (num_blocks == 0)
        return 0;
    if (!block_ids || !device_dst_ptr)
        return -EINVAL;

    std::lock_guard<std::mutex> lock(h->mu);
    h->last_error[0] = '\0';
    int rc = set_device_checked(h);
    if (rc != 0)
        return rc;

    auto* dev_ptr = static_cast<uint8_t*>(device_dst_ptr);
    uint32_t block_offset = 0;
    while (block_offset < num_blocks) {
        uint32_t chunk_blocks = std::min(h->max_blocks, num_blocks - block_offset);
        rc = run_chunk_io(
            h,
            block_ids + block_offset,
            chunk_blocks,
            dev_ptr + static_cast<size_t>(block_offset) * kBlockBytes,
            Operation::Read);
        if (rc != 0)
            return rc;
        block_offset += chunk_blocks;
    }
    return 0;
}

int mflashkv_sglang_query_stats(void* handle, mflashkv_sglang_stats_t* out_stats) {
    auto* h = static_cast<SglangLinkHandle*>(handle);
    if (!h || !out_stats)
        return -EINVAL;
    std::lock_guard<std::mutex> lock(h->mu);
    LocalLinkState st{};
    int rc = query_local_link_state(h->link, &st);
    if (rc != 0)
        return rc < 0 ? rc : -EIO;
    out_stats->batches = st.statistics.batches;
    out_stats->nvme_submitted = st.statistics.nvme_submitted;
    out_stats->data_reads = st.statistics.data_reads;
    out_stats->data_writes = h->write_blocks_ok;
    out_stats->failures = st.statistics.failures;
    out_stats->fault = st.fault;
    out_stats->depth = st.depth;
    return 0;
}

const char* mflashkv_sglang_last_error(void* handle) {
    auto* h = static_cast<SglangLinkHandle*>(handle);
    return h ? h->last_error : "null handle";
}

int mflashkv_sglang_close(void* handle) {
    auto* h = static_cast<SglangLinkHandle*>(handle);
    if (!h)
        return 0;
    destroy_handle(h);
    return 0;
}

} // extern "C"
