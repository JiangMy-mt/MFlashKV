#include <infiniband/verbs.h>
#include <musa.h>
#include <musa_runtime_api.h>
#include <unistd.h>

#include <algorithm>
#include <cerrno>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <stdexcept>
#include <string>
#include <vector>

namespace {
using Clock = std::chrono::steady_clock;
constexpr size_t kMaxBytes = 8u << 20;
constexpr size_t kGuard = 4096;
constexpr size_t kAllocation = kMaxBytes + 65536;
constexpr int kRounds = 32;

void require(bool valid, const char* action) {
    if (!valid) throw std::runtime_error(action);
}

void check(musaError_t status) {
    if (status != musaSuccess) throw std::runtime_error(musaGetErrorString(status));
}

void verbs(int status, const char* action) {
    if (status) throw std::runtime_error(std::string(action) + ": " + std::strerror(status > 0 ? status : errno));
}

int number(const char* text, int max) {
    char* end = nullptr;
    long value = std::strtol(text, &end, 10);
    require(end != text && !*end && value >= 0 && value <= max, "invalid device or GID index");
    return static_cast<int>(value);
}

struct Loopback {
    ibv_context* nic = nullptr;
    ibv_pd* pd = nullptr;
    ibv_cq* cq = nullptr;
    ibv_qp* peers[2]{};
    ibv_mr *source = nullptr, *host = nullptr, *gpu = nullptr;
    int fd = -1;
    void* hbm = nullptr;
    std::vector<unsigned char> pattern = std::vector<unsigned char>(kMaxBytes);
    std::vector<unsigned char> dram = std::vector<unsigned char>(kAllocation);
    std::vector<unsigned char> readback = std::vector<unsigned char>(kAllocation);

    ~Loopback() {
        for (auto* peer : peers) if (peer) ibv_destroy_qp(peer);
        for (auto* region : {gpu, host, source}) if (region) ibv_dereg_mr(region);
        if (fd >= 0) close(fd);
        if (hbm) musaFree(hbm);
        if (cq) ibv_destroy_cq(cq);
        if (pd) ibv_dealloc_pd(pd);
        if (nic) ibv_close_device(nic);
    }

    void open(const char* hca, int gid_index, int device) {
        char bus[32]{};
        check(musaSetDevice(device));
        check(musaDeviceGetPCIBusId(bus, sizeof(bus), device));
        check(musaMalloc(&hbm, kAllocation));
        auto status = muMemGetHandleForAddressRange(&fd, reinterpret_cast<MUdeviceptr>(hbm), kAllocation,
            MU_MEM_RANGE_HANDLE_TYPE_DMA_BUF_FD, MU_MEM_RANGE_FLAG_DMA_BUF_MAPPING_TYPE_PCIE);
        if (status != MUSA_SUCCESS)
            throw std::runtime_error("PCIe DMA-BUF export: " + std::to_string(status));
        auto** devices = ibv_get_device_list(nullptr);
        require(devices, "ibv_get_device_list");
        for (int index = 0; devices[index]; ++index) {
            if (!std::strcmp(hca, ibv_get_device_name(devices[index]))) {
                nic = ibv_open_device(devices[index]);
                break;
            }
        }
        ibv_free_device_list(devices);
        require(nic, "HCA unavailable");
        ibv_port_attr port{};
        verbs(ibv_query_port(nic, 1, &port), "query port");
        require(port.state == IBV_PORT_ACTIVE && port.link_layer == IBV_LINK_LAYER_ETHERNET, "inactive RoCE port");
        ibv_gid_entry entry{};
        verbs(ibv_query_gid_ex(nic, 1, gid_index, &entry, 0), "query GID");
        require(entry.gid_type == IBV_GID_TYPE_ROCE_V2, "need RoCEv2 GID");
        pd = ibv_alloc_pd(nic);
        cq = ibv_create_cq(nic, 16, nullptr, nullptr, 0);
        require(pd && cq, "allocate PD/CQ");
        source = ibv_reg_mr(pd, pattern.data(), pattern.size(), 0);
        constexpr int access = IBV_ACCESS_LOCAL_WRITE | IBV_ACCESS_REMOTE_WRITE;
        host = ibv_reg_mr(pd, dram.data(), dram.size(), access);
        require(source && host, "register host buffers");
        gpu = ibv_reg_dmabuf_mr(pd, 0, kAllocation, reinterpret_cast<uintptr_t>(hbm), fd, access);
        if (!gpu) throw std::runtime_error(std::string("ibv_reg_dmabuf_mr: ") + std::strerror(errno));
        ibv_qp_init_attr init{};
        init.send_cq = init.recv_cq = cq;
        init.qp_type = IBV_QPT_RC;
        init.cap.max_send_wr = init.cap.max_recv_wr = 4;
        init.cap.max_send_sge = init.cap.max_recv_sge = 1;
        for (auto& peer : peers) {
            peer = ibv_create_qp(pd, &init);
            require(peer, "create QP");
            ibv_qp_attr attr{};
            attr.qp_state = IBV_QPS_INIT;
            attr.port_num = 1;
            attr.qp_access_flags = IBV_ACCESS_REMOTE_WRITE;
            verbs(ibv_modify_qp(peer, &attr, IBV_QP_STATE | IBV_QP_PORT | IBV_QP_PKEY_INDEX |
                                IBV_QP_ACCESS_FLAGS), "INIT");
        }
        for (int index = 0; index < 2; ++index) {
            ibv_qp_attr attr{};
            attr.qp_state = IBV_QPS_RTR;
            attr.dest_qp_num = peers[1 - index]->qp_num;
            attr.path_mtu = port.active_mtu;
            attr.min_rnr_timer = 12;
            attr.ah_attr.port_num = 1;
            attr.ah_attr.is_global = 1;
            attr.ah_attr.grh.sgid_index = gid_index;
            attr.ah_attr.grh.dgid = entry.gid;
            attr.ah_attr.grh.hop_limit = 64;
            verbs(ibv_modify_qp(peers[index], &attr, IBV_QP_STATE | IBV_QP_AV | IBV_QP_PATH_MTU |
                                IBV_QP_DEST_QPN | IBV_QP_RQ_PSN | IBV_QP_MAX_DEST_RD_ATOMIC |
                                IBV_QP_MIN_RNR_TIMER), "RTR");
            attr.qp_state = IBV_QPS_RTS;
            attr.timeout = 14;
            attr.retry_cnt = attr.rnr_retry = 3;
            verbs(ibv_modify_qp(peers[index], &attr, IBV_QP_STATE | IBV_QP_TIMEOUT | IBV_QP_RETRY_CNT |
                                IBV_QP_RNR_RETRY | IBV_QP_SQ_PSN | IBV_QP_MAX_QP_RD_ATOMIC), "RTS");
        }
        std::printf("RC loopback hca=%s port=1 gid=%d RoCEv2 mtu=%u gpu=%d bdf=%s PCIe_DMA_BUF=%zu\n",
                    hca, gid_index, 128u << port.active_mtu, device, bus, kAllocation);
    }

    double write(ibv_mr* destination, uint32_t bytes, int round) {
        ibv_sge segment{reinterpret_cast<uintptr_t>(pattern.data()), bytes, source->lkey};
        ibv_send_wr request{}, *bad = nullptr;
        request.wr_id = round + 1;
        request.sg_list = &segment;
        request.num_sge = 1;
        request.opcode = IBV_WR_RDMA_WRITE;
        request.send_flags = IBV_SEND_SIGNALED;
        request.wr.rdma.remote_addr = reinterpret_cast<uintptr_t>(destination == gpu ? hbm : dram.data()) + kGuard;
        request.wr.rdma.rkey = destination->rkey;
        ibv_wc completion{};
        const auto start = Clock::now();
        verbs(ibv_post_send(peers[0], &request, &bad), "post RDMA Write");
        for (;;) {
            int count = ibv_poll_cq(cq, 1, &completion);
            require(count >= 0, "poll CQ");
            if (count) break;
            require(Clock::now() - start < std::chrono::seconds(3), "CQ timeout");
        }
        const auto elapsed = Clock::now() - start;
        require(completion.status == IBV_WC_SUCCESS, ibv_wc_status_str(completion.status));
        require(completion.wr_id == request.wr_id && completion.opcode == IBV_WC_RDMA_WRITE,
                "unexpected completion");
        return std::chrono::duration<double>(elapsed).count();
    }

    bool run(bool use_gpu, uint32_t bytes) {
        const size_t span = bytes + 2 * kGuard;
        const char* target = use_gpu ? "HBM" : "DRAM";
        size_t bad = 0, zeros = 0, stale = 0, signature = 0, guard_errors = 0;
        int failed = 0;
        double seconds = 0;
        for (int round = 0; round < kRounds; ++round) {
            for (size_t index = 0; index < bytes; ++index) {
                unsigned value = 1 + (index * 73 + (index >> 8) * 19 + round * 37) % 254;
                pattern[index] = value >= 0xaa ? value + 1 : value;
            }
            if (use_gpu) {
                check(musaMemset(hbm, 0xaa, span));
                check(musaDeviceSynchronize());
            } else {
                std::fill_n(dram.data(), span, 0xaa);
            }
            seconds += write(use_gpu ? gpu : host, bytes, round);
            if (use_gpu) check(musaMemcpy(readback.data(), hbm, span, musaMemcpyDeviceToHost));
            const auto* base = use_gpu ? readback.data() : dram.data();
            const auto* data = base + kGuard;
            const auto before = guard_errors;
            for (size_t index = 0; index < kGuard; ++index) {
                guard_errors += base[index] != 0xaa;
                guard_errors += data[bytes + index] != 0xaa;
            }
            if (before == guard_errors && !std::memcmp(data, pattern.data(), bytes)) continue;
            ++failed;
            if (failed == 1 && use_gpu) {
                usleep(50000);
                check(musaMemcpy(dram.data(), hbm, span, musaMemcpyDeviceToHost));
                std::printf("round=%d reread_50ms_identical=%d\n", round, !std::memcmp(base, dram.data(), span));
            }
            for (size_t offset = 0; offset < bytes; offset += 256) {
                bool match = !std::memcmp(data + offset, pattern.data() + offset, 108);
                for (size_t pos = 0; pos < 256; ++pos) {
                    size_t index = offset + pos;
                    if (pos >= 108 && pos < 240 && data[index]) match = false;
                    if (data[index] == pattern[index]) continue;
                    if (!bad) std::printf("target=%s round=%d first_diff=%zu mod256=%zu got=%02x exp=%02x\n",
                                          target, round, index, pos, data[index], pattern[index]);
                    ++bad;
                    zeros += data[index] == 0;
                    stale += data[index] == 0xaa;
                }
                signature += match;
            }
        }
        std::printf("%s dst=%s bytes=%u rounds=%d cqe_ok=%d failed=%d bad_bytes=%zu zero_overwrites=%zu "
                    "stale_0xAA=%zu signature_108_239=%zu guard_errors=%zu GB/s=%.3f\n",
                    failed ? "FAIL" : "PASS", target, bytes, kRounds, kRounds, failed, bad, zeros,
                    stale, signature, guard_errors, double(bytes) * kRounds / seconds / 1e9);
        return !failed;
    }
};
}

int main(int argc, char** argv) {
    if (argc != 4) {
        std::fprintf(stderr, "usage: %s HCA GID_INDEX GPU (RoCEv2, port 1)\n", argv[0]);
        return 2;
    }
    try {
        Loopback loop;
        loop.open(argv[1], number(argv[2], 255), number(argv[3], 65535));
        bool passed = true;
        for (uint32_t bytes : {256u, 4096u, 65536u, 8388608u}) {
            passed &= loop.run(false, bytes);
            passed &= loop.run(true, bytes);
        }
        return passed ? 0 : 1;
    } catch (const std::exception& error) {
        std::fprintf(stderr, "ERROR: %s\n", error.what());
        return 2;
    }
}
