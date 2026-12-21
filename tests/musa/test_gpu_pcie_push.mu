#include <musa_runtime.h>

#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

namespace {

void check(musaError_t status, const char *operation) {
    if (status != musaSuccess) {
        std::fprintf(stderr, "%s: %s\n", operation, musaGetErrorString(status));
        std::exit(2);
    }
}

#define CHECK(operation) check((operation), #operation)

__global__ void push(uint4 *remote, const uint4 *local, size_t count) {
    const size_t index = blockIdx.x * blockDim.x + threadIdx.x;
    if (index < count) remote[index] = local[index];
}

int device_id(const char *text, int count) {
    char *end = nullptr;
    const long device = std::strtol(text, &end, 10);
    if (end == text || *end || device < 0 || device >= count) return -1;
    return static_cast<int>(device);
}

void enable(int device, int peer, unsigned policy) {
    char bus[32] = {};
    int accessible = 0;
    CHECK(musaDeviceGetPCIBusId(bus, sizeof(bus), device));
    CHECK(musaDeviceCanAccessPeer(&accessible, device, peer));
    std::printf("gpu=%d bdf=%s peer=%d accessible=%d policy=0x%x\n",
                device, bus, peer, accessible, policy);
    if (!accessible) std::exit(2);
    CHECK(musaSetDevice(device));
    CHECK(musaDeviceEnablePeerAccess(peer, policy));
}

bool run(int source, int target, bool store, size_t bytes) {
    constexpr int rounds = 32;
    std::vector<unsigned char> expected(bytes), actual(bytes);
    uint4 *local = nullptr, *remote = nullptr;
    CHECK(musaSetDevice(source));
    CHECK(musaMalloc(&local, bytes));
    CHECK(musaSetDevice(target));
    CHECK(musaMalloc(&remote, bytes));
    size_t bad = 0, zeros = 0, stale = 0, signature = 0;
    int failed = 0;
    double seconds = 0;
    for (int round = 0; round < rounds; ++round) {
        for (size_t index = 0; index < bytes; ++index) {
            unsigned value = 1 + (index * 73 + (index >> 8) * 19 + round * 37 + source) % 254;
            expected[index] = value >= 0xaa ? value + 1 : value;
        }
        CHECK(musaSetDevice(target));
        CHECK(musaMemset(remote, 0xaa, bytes));
        CHECK(musaDeviceSynchronize());
        CHECK(musaSetDevice(source));
        CHECK(musaMemcpy(local, expected.data(), bytes, musaMemcpyHostToDevice));
        CHECK(musaDeviceSynchronize());
        const auto start = std::chrono::steady_clock::now();
        if (store) {
            const size_t count = bytes / sizeof(uint4);
            push<<<(count + 255) / 256, 256>>>(remote, local, count);
            CHECK(musaGetLastError());
        } else {
            CHECK(musaMemcpyPeerAsync(remote, target, local, source, bytes, nullptr));
        }
        CHECK(musaDeviceSynchronize());
        seconds += std::chrono::duration<double>(std::chrono::steady_clock::now() - start).count();
        CHECK(musaSetDevice(target));
        CHECK(musaMemcpy(actual.data(), remote, bytes, musaMemcpyDeviceToHost));
        if (std::memcmp(actual.data(), expected.data(), bytes) == 0) continue;
        ++failed;
        for (size_t offset = 0; offset < bytes; offset += 256) {
            bool match = std::memcmp(&actual[offset], &expected[offset], 108) == 0;
            for (size_t pos = 0; pos < 256; ++pos) {
                const size_t index = offset + pos;
                if (pos >= 108 && pos < 240 && actual[index] != 0) match = false;
                if (actual[index] == expected[index]) continue;
                if (!bad) std::printf("round=%d first_diff=%zu mod256=%zu got=%02x exp=%02x\n",
                                      round, index, pos, actual[index], expected[index]);
                ++bad;
                zeros += actual[index] == 0;
                stale += actual[index] == 0xaa;
            }
            signature += match;
        }
    }
    std::printf("%s src=%d dst=%d mode=%s bytes=%zu rounds=%d failed=%d bad_bytes=%zu "
                "zero_overwrites=%zu stale_0xAA=%zu signature_108_239=%zu GB/s=%.3f\n",
                bad ? "FAIL" : "PASS", source, target, store ? "store" : "copy", bytes,
                rounds, failed, bad, zeros, stale, signature, bytes * rounds / seconds / 1e9);
    CHECK(musaFree(remote));
    CHECK(musaSetDevice(source));
    CHECK(musaFree(local));
    return bad == 0;
}

}

int main(int argc, char **argv) {
    if ((argc != 4 && argc != 5) || (argc == 5 && std::strcmp(argv[4], "default")) ||
        (std::strcmp(argv[3], "store") && std::strcmp(argv[3], "copy"))) {
        std::fprintf(stderr, "usage: %s SRC DST store|copy [default] (otherwise PCIe-only)\n", argv[0]);
        return 2;
    }
    int count = 0;
    CHECK(musaGetDeviceCount(&count));
    const int source = device_id(argv[1], count), target = device_id(argv[2], count);
    if (source < 0 || target < 0 || source == target) {
        std::fprintf(stderr, "expected two distinct GPU indices in [0, %d)\n", count);
        return 2;
    }
    const unsigned policy = argc == 5 ? musaPeerAccessDefault : musaPeerAccessPcieOnly;
    enable(source, target, policy);
    enable(target, source, policy);
    bool passed = true;
    for (size_t bytes : {4096u, 65536u, 8388608u}) {
        passed &= run(source, target, std::strcmp(argv[3], "store") == 0, bytes);
    }
    CHECK(musaSetDevice(source));
    CHECK(musaDeviceDisablePeerAccess(target));
    CHECK(musaSetDevice(target));
    CHECK(musaDeviceDisablePeerAccess(source));
    return passed ? 0 : 1;
}
