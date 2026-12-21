#include "common.hpp"
#include <algorithm>
#include <chrono>
#include <vector>

namespace {
using namespace mflashkv;
using example::check;
constexpr uint32_t kPages = 257;
using Session = example::Session<kPages>;

struct ReadGraph {
    musaGraph_t graph = nullptr;
    musaGraphExec_t exec = nullptr;

    void capture(Session& session, musa::ReadPolicy policy) {
        check(musaStreamBeginCapture(session.stream, musaStreamCaptureModeThreadLocal));
        int submit = musa::submit_batches(&session.device->batch, 1, session.stream, Operation::Read);
        int finish = submit ? 0 : musa::finish_batches(&session.device->batch, 1, session.stream, policy);
        check(musaStreamEndCapture(session.stream, &graph));
        check(submit, "submit_batches");
        check(finish, "finish_batches");
        check(musaGraphInstantiate(&exec, graph, nullptr, nullptr, 0));
    }

    ~ReadGraph() {
        if (exec)
            musaGraphExecDestroy(exec);
        if (graph)
            musaGraphDestroy(graph);
    }
};

void verify(Session& session, const std::vector<uint8_t>& reference, musa::ReadPolicy policy) {
    const uint64_t first = session.input.requests[0].block_id;
    const auto& range = session.link.remote.nvme;
    if (first >= range.block_count || range.block_count - first < kPages)
        throw std::runtime_error("Reference range exceeds namespace");
    std::vector<uint8_t> actual(reference.size());
    ReadGraph replay;
    replay.capture(session, policy);
    for (uint32_t count : {0U, 1U, 16U, kPages, 1U}) {
        session.input.count = count;
        for (uint32_t slot = 0; slot < count; ++slot) {
            auto* destination = session.page + (count - 1 - slot) * kBlockBytes;
            session.input.requests[slot] = {first + slot, destination, session.buffer.view.lkey};
            session.input.results[slot] = {};
        }
        check(musaMemsetAsync(session.page, 0xaa, actual.size(), session.stream));
        check(musaMemcpyAsync(session.device, &session.input, sizeof(session.input), musaMemcpyHostToDevice,
                              session.stream));
        check(musaStreamSynchronize(session.stream));
        const auto start = std::chrono::steady_clock::now();
        check(musaGraphLaunch(replay.exec, session.stream));
        check(musaStreamSynchronize(session.stream));
        const auto elapsed = std::chrono::steady_clock::now() - start;
        check(musaMemcpy(session.input.results, session.device->results, sizeof(session.input.results),
                         musaMemcpyDeviceToHost));
        session.check_results();
        check(musaMemcpy(actual.data(), session.page, actual.size(), musaMemcpyDeviceToHost));
        for (uint32_t slot = 0; slot < count; ++slot) {
            auto* source = reference.data() + slot * kBlockBytes;
            auto* destination = actual.data() + (count - 1 - slot) * kBlockBytes;
            auto mismatch = std::mismatch(source, source + kBlockBytes, destination);
            if (mismatch.first != source + kBlockBytes)
                throw std::runtime_error("Read mismatch at block=" + std::to_string(first + slot) +
                                         " byte=" + std::to_string(mismatch.first - source));
        }
        if (!std::all_of(actual.begin() + count * kBlockBytes, actual.end(),
                         [](uint8_t byte) { return byte == 0xaa; }))
            throw std::runtime_error("Read modified an inactive page");
        std::printf("[PASS] buffer=%s policy=%s count=%u graph_us=%.1f\n",
                    session.link.remote.memory.buffer_kind == MFLASHKV_BUFFER_HBM ? "hbm" : "dram",
                    policy == musa::ReadPolicy::Fused ? "fused" : "pipelined", count,
                    std::chrono::duration<double, std::micro>(elapsed).count());
    }
}
}

int main(int argc, char** argv) {
    const bool hbm = argc == 8 && !std::strcmp(argv[7], "--hbm");
    if (argc != 7 && !hbm) {
        std::fprintf(stderr, "Usage: test_roce_read DIR GPU HCA GID FIRST_BLOCK REFERENCE_FILE [--hbm]\n");
        return 2;
    }
    Session session;
    int result = 0;
    try {
        std::vector<uint8_t> reference(kPages * mflashkv::kBlockBytes);
        std::ifstream file(argv[6], std::ios::binary);
        if (!file.read(reinterpret_cast<char*>(reference.data()), reference.size()) || file.peek() != EOF ||
            file.bad())
            throw std::runtime_error("Need exactly 257 consecutive 4 KiB reference pages");
        if (std::all_of(reference.begin(), reference.end(),
                        [&](uint8_t byte) { return byte == reference[0]; }))
            throw std::runtime_error("Use non-uniform reference data to detect corruption");
        session.open(argv, hbm);
        check(musaStreamSynchronize(session.stream));
        verify(session, reference, mflashkv::musa::ReadPolicy::Pipelined);
        verify(session, reference, mflashkv::musa::ReadPolicy::Fused);
    } catch (const std::exception& error) {
        std::fprintf(stderr, "%s\n", error.what());
        result = 1;
    }
    return session.close(result);
}
