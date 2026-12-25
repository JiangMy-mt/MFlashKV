#include "roce_endpoint.hpp"
#include <cassert>
#include <cstdio>
#include <initializer_list>

using mflashkv::musa::detail::validate_roce_endpoint;

static mflashkv_endpoint make_endpoint(uint32_t depth, mflashkv_buffer_kind kind) {
    mflashkv_endpoint endpoint{};
    endpoint.abi = MFLASHKV_ABI;
    endpoint.qpn = endpoint.nsid = endpoint.qid = endpoint.gid[15] = 1;
    endpoint.path_mtu = 1024;
    endpoint.lba_bytes = 512;
    endpoint.ns_blocks = 8192;
    endpoint.depth = endpoint.buffer_slots = depth;
    endpoint.buffer_kind = kind;
    const uint32_t slots = kind == MFLASHKV_BUFFER_HBM ? MFLASHKV_DEPTH : depth;
    endpoint.sq = {0x100000, 1, slots * 64};
    endpoint.cq = {0x120000, 2, slots * 16};
    endpoint.data = {0x128000, 3, slots * 4096};
    endpoint.sqdb = {0x20001008, 4, 4};
    endpoint.cqdb = {0x2000100c, 5, 4};
    for (uint32_t slot = 0; slot < depth; ++slot)
        endpoint.data_dma[slot] = 0x30000000 + slot * 4096;
    return endpoint;
}

int main() {
    for (auto kind : {MFLASHKV_BUFFER_DRAM, MFLASHKV_BUFFER_HBM}) {
        for (uint32_t depth : {256, 512, 1024, 2048}) {
            auto endpoint = make_endpoint(depth, kind);
            if (depth > mflashkv::musa::kQueueDepth) {
                assert(validate_roce_endpoint(endpoint, kind) == -ENOTSUP);
                continue;
            }
            assert(validate_roce_endpoint(endpoint, kind) == 0);
            auto other = kind == MFLASHKV_BUFFER_DRAM ? MFLASHKV_BUFFER_HBM : MFLASHKV_BUFFER_DRAM;
            assert(validate_roce_endpoint(endpoint, other) == -ENOTSUP);
            auto rejected = [&](auto corrupt, int error = -EINVAL) {
                auto bad = endpoint;
                corrupt(bad);
                assert(validate_roce_endpoint(bad, kind) == error);
            };
            rejected([](auto& bad) { bad.buffer_kind = 2; }, -ENOTSUP);
            rejected([](auto& bad) { bad.buffer_kind = MFLASHKV_BUFFER_SHARED; }, -ENOTSUP);
            rejected([](auto& bad) { bad.depth = 255; }, -ENOTSUP);
            rejected([](auto& bad) { --bad.buffer_slots; });
            rejected([](auto& bad) { bad.gid[15] = 0; });
            rejected([](auto& bad) { bad.sq.rkey = 0; });
            rejected([](auto& bad) { --bad.cq.bytes; });
            rejected([](auto& bad) { --bad.data.bytes; });
            rejected([](auto& bad) { bad.data.addr = UINT64_MAX - 4095; });
            rejected([](auto& bad) { bad.cqdb.bytes = 8; });
            rejected([](auto& bad) { bad.data_dma[0] = 0; });
            rejected([](auto& bad) { ++bad.data_dma[bad.depth - 1]; });
            if (kind == MFLASHKV_BUFFER_HBM) {
                rejected([](auto& bad) { ++bad.sq.addr; });
                rejected([](auto& bad) { ++bad.cq.addr; });
                rejected([](auto& bad) { ++bad.data.addr; });
                rejected([](auto& bad) { ++bad.sq.bytes; });
            }
        }
    }
    std::puts("[PASS] MUSA RoCE DRAM/HBM endpoint validation");
}
