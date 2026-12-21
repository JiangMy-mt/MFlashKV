#ifndef MFLASHKV_SGLANG_C_API_H
#define MFLASHKV_SGLANG_C_API_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct mflashkv_sglang_stats {
    uint64_t batches;
    uint64_t nvme_submitted;
    uint64_t data_reads;
    uint64_t data_writes;
    uint64_t failures;
    uint32_t fault;
    uint32_t depth;
} mflashkv_sglang_stats_t;

/* Opens a local MFlashKV link on (gpu_id, disk_index, qid) with a pre-allocated
 * reusable GPU staging buffer of `max_blocks_per_call * 4096` bytes.
 * Returns 0 on success, negative errno-like code on failure.
 */
int mflashkv_sglang_open(
    int gpu_id,
    uint32_t disk_index,
    uint32_t qid,
    uint32_t max_blocks_per_call,
    void** out_handle);

/* Writes `total_bytes` from `host_src_ptr` across `num_blocks` 4 KiB NVMe blocks
 * identified by `block_ids[0..num_blocks-1]`. Tail bytes past `total_bytes` in the
 * final 4 KiB block are zero-padded. Uses Write + Fused completion policy.
 */
int mflashkv_sglang_write_blocks(
    void* handle,
    const uint64_t* block_ids,
    uint32_t num_blocks,
    const void* host_src_ptr,
    size_t total_bytes);

/* Reads `num_blocks` 4 KiB NVMe blocks identified by `block_ids[0..num_blocks-1]`
 * and copies the leading `total_bytes` into `host_dst_ptr`. Uses Pipelined Read policy.
 */
int mflashkv_sglang_read_blocks(
    void* handle,
    const uint64_t* block_ids,
    uint32_t num_blocks,
    void* host_dst_ptr,
    size_t total_bytes);

/* Direct GPU HBM -> NVMe write (zero host staging copy; requires device_src_ptr
 * to hold at least `num_blocks * 4096` bytes on the handle's `gpu_id`).
 */
int mflashkv_sglang_write_device_blocks(
    void* handle,
    const uint64_t* block_ids,
    uint32_t num_blocks,
    const void* device_src_ptr);

/* Direct NVMe -> GPU HBM read (zero host staging copy; requires device_dst_ptr
 * to hold at least `num_blocks * 4096` bytes on the handle's `gpu_id`).
 */
int mflashkv_sglang_read_device_blocks(
    void* handle,
    const uint64_t* block_ids,
    uint32_t num_blocks,
    void* device_dst_ptr);

int mflashkv_sglang_query_stats(void* handle, mflashkv_sglang_stats_t* out_stats);
const char* mflashkv_sglang_last_error(void* handle);
int mflashkv_sglang_close(void* handle);

#ifdef __cplusplus
}
#endif

#endif /* MFLASHKV_SGLANG_C_API_H */
