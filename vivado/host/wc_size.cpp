/*
 * wc_size: estimate the CPU's write-combining (WC) buffers: bytes per buffer, number of buffers, total bytes.
 *
 * Runs on normal memory with non-temporal stores (movnti), which also use the CPU's WC buffers. No root, no FPGA
 * and no BAR access (partial lines sent to the push windows would never be released and could stall the CPU).
 *
 * Test 1, bytes per buffer: 64 streams (more than the CPU has buffers), each visit writes B bytes to one stream.
 *   Coming back later to the same buffer is too late: it was already flushed. Writing less than one whole buffer
 *   per visit is therefore slow per byte. The smallest B that is no longer slow = the size of one buffer.
 * Test 2, number of buffers: keep N lines open at once. Each round writes 8 bytes to each of the N lines, so every
 *   line fills up after 8 rounds. Once N exceeds the number of buffers, lines get flushed half full.
 *   Control: the same stores, but each line is finished before the next one starts. Only the order differs, so
 *   (interleaved / control) cancels memory speed. The estimate is the last N before the ratio jumps.
 *   Both line layouts (neighbours, spread out) must agree, otherwise no count is reported.
 *
 *   ./wc_size [--cpu C] [--max-n 32] [--reps 15] [--mb 16] [--csv FILE]
 */
#include <algorithm>
#include <cerrno>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <immintrin.h>
#include <sched.h>
#include <string>
#include <sys/mman.h>
#include <vector>

using clk = std::chrono::steady_clock;
static const size_t LINE = 64, REGION = 256ull << 20, HUGE2M = 2ull << 20;

static void die(const std::string& m) {
    std::fprintf(stderr, "ERROR: %s\n", m.c_str());
    std::exit(2);
}
static double ns_since(clk::time_point a) { return std::chrono::duration<double, std::nano>(clk::now() - a).count(); }
static double median(std::vector<double> v) {
    std::sort(v.begin(), v.end());
    size_t n = v.size();
    return n % 2 ? v[n / 2] : 0.5 * (v[n / 2 - 1] + v[n / 2]);
}
static inline void nt8(uint8_t* p) { _mm_stream_si64(reinterpret_cast<long long*>(p), 0x0123456789abcdefll); }

// ns per byte; 64 streams of 256 B each, b bytes per visit, all streams visited before coming back
__attribute__((noinline)) static double block_run(uint8_t* base, size_t b, size_t total) {
    const size_t streams = 64, piece = 256, span = streams * piece;
    size_t groups = total / span, off = 0;
    auto t = clk::now();
    for (size_t g = 0; g < groups; g++) {
        uint8_t* p = base + off;
        for (size_t o = 0; o < piece; o += b)
            for (size_t i = 0; i < streams; i++)
                for (size_t k = 0; k < b; k += 8) nt8(p + i * piece + o + k);
        off += span;
        if (off + span > REGION) off = 0;
    }
    _mm_sfence();
    return ns_since(t) / (double)(groups * span);
}

// ns per line; n lines at a time, stride bytes apart
__attribute__((noinline)) static double lines_run(uint8_t* base, size_t n, size_t stride, size_t total_lines,
                                                  bool interleave) {
    size_t groups = total_lines / n, span = n * stride;
    size_t off = 0;
    auto t = clk::now();
    for (size_t g = 0; g < groups; g++) {
        uint8_t* p = base + off;
        if (interleave) {
            for (size_t r = 0; r < LINE; r += 8)
                for (size_t i = 0; i < n; i++) nt8(p + i * stride + r);
        } else {
            for (size_t i = 0; i < n; i++)
                for (size_t r = 0; r < LINE; r += 8) nt8(p + i * stride + r);
        }
        off += span;
        if (off + span > REGION) off = 0;
    }
    _mm_sfence();
    return ns_since(t) / (double)(groups * n);
}

// last n before the jump; 0 = no clear jump. The low level is the median of n = 1..3.
static int find_jump(const std::vector<double>& ratio) {   // ratio[n], n = 1..max
    int max = (int)ratio.size() - 1;
    if (max < 8) return 0;
    double lo = median({ratio[1], ratio[2], ratio[3]});
    double hi = median(std::vector<double>(ratio.end() - 4, ratio.end()));
    if (hi < 1.5 * lo) return 0;
    double thr = std::sqrt(lo * hi);
    for (int n = 2; n < max; n++)
        if (ratio[n] > thr && ratio[n + 1] > thr) return n - 1;   // two in a row: not one noisy point
    return 0;
}

int main(int argc, char** argv) {
    int cpu = -1, max_n = 32, reps = 15;
    size_t mb = 16;
    std::string csv;
    for (int a = 1; a < argc; a++) {
        std::string s = argv[a];
        auto nxt = [&]() -> std::string {
            if (a + 1 >= argc) die("missing value for " + s);
            return argv[++a];
        };
        if (s == "--cpu") cpu = std::stoi(nxt());
        else if (s == "--max-n") max_n = std::stoi(nxt());
        else if (s == "--reps") reps = std::stoi(nxt());
        else if (s == "--mb") mb = std::stoul(nxt());
        else if (s == "--csv") csv = nxt();
        else die("unknown argument " + s + "  (usage: [--cpu C] [--max-n N] [--reps R] [--mb MB] [--csv FILE])");
    }
    if (max_n < 8 || max_n > 256 || reps < 3 || mb < 1 || mb > 1024) die("need 8 <= max-n <= 256, reps >= 3, 1 <= mb <= 1024");
    if (cpu < 0) cpu = sched_getcpu();
    cpu_set_t set;
    CPU_ZERO(&set);
    CPU_SET(cpu, &set);
    if (sched_setaffinity(0, sizeof set, &set) != 0) die("cannot pin to cpu " + std::to_string(cpu) + ": " + std::strerror(errno));

    void* raw = mmap(nullptr, REGION + HUGE2M, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (raw == MAP_FAILED) die(std::string("mmap: ") + std::strerror(errno));
    madvise(raw, REGION + HUGE2M, MADV_HUGEPAGE);   // fewer TLB misses; only a hint
    uint8_t* mem = reinterpret_cast<uint8_t*>(((uintptr_t)raw + HUGE2M - 1) & ~(HUGE2M - 1));
    std::memset(mem, 1, REGION);
    std::printf("CPU %d, %d repeats, %zu MB per point. Run on an idle core (its hyper-thread twin too).\n\n", cpu, reps, mb);

    // ---------------- test 1
    const std::vector<size_t> blocks = {8, 16, 32, 64, 128, 256};
    std::vector<std::vector<double>> b_ns(blocks.size());
    for (int r = 0; r < reps; r++)
        for (size_t k = 0; k < blocks.size(); k++) b_ns[k].push_back(block_run(mem, blocks[k], mb << 20));
    std::printf("Test 1: bytes per visit   ns per 64 B\n");
    std::vector<double> b_med;
    for (size_t k = 0; k < blocks.size(); k++) {
        b_med.push_back(median(b_ns[k]));
        std::printf("        %7zu B %17.2f\n", blocks[k], b_med[k] * 64);
    }
    std::printf("\n");

    // ---------------- test 2
    size_t lines = (mb << 20) / LINE;
    const size_t strides[2] = {LINE, 4096 + LINE};
    const char* names[2] = {"neighbour lines", "spread lines"};
    std::vector<double> ratio[2], inter[2], ctrl[2];
    for (int s = 0; s < 2; s++) {
        std::vector<std::vector<double>> a(max_n + 1), b(max_n + 1);
        for (int r = 0; r < reps; r++)
            for (int n = 1; n <= max_n; n++) {
                a[n].push_back(lines_run(mem, n, strides[s], lines, true));
                b[n].push_back(lines_run(mem, n, strides[s], lines, false));
            }
        ratio[s].assign(max_n + 1, 0);
        inter[s] = ctrl[s] = ratio[s];
        for (int n = 1; n <= max_n; n++) {
            inter[s][n] = median(a[n]);
            ctrl[s][n] = median(b[n]);
            ratio[s][n] = inter[s][n] / ctrl[s][n];
        }
    }
    std::printf("Test 2: ns per 64 B line (interleaved, control, ratio)\n  N   %-28s%s\n", names[0], names[1]);
    for (int n = 1; n <= max_n; n++)
        std::printf("%3d  %7.2f %7.2f %6.2fx     %7.2f %7.2f %6.2fx\n", n, inter[0][n], ctrl[0][n], ratio[0][n],
                    inter[1][n], ctrl[1][n], ratio[1][n]);
    if (!csv.empty()) {
        FILE* f = std::fopen(csv.c_str(), "w");
        if (!f) die("cannot write " + csv);
        std::fprintf(f, "layout,n,interleaved_ns,control_ns,ratio\n");
        for (int s = 0; s < 2; s++)
            for (int n = 1; n <= max_n; n++)
                std::fprintf(f, "%s,%d,%.3f,%.3f,%.3f\n", s ? "spread" : "neighbour", n, inter[s][n], ctrl[s][n], ratio[s][n]);
        std::fclose(f);
    }
    int j0 = find_jump(ratio[0]), j1 = find_jump(ratio[1]);
    std::printf("\nJump after N = %d (neighbour), %d (spread)   [0 = no clear jump]\n", j0, j1);

    // size of one buffer: smallest visit whose cost per byte is within 25% of the 256 B visit
    size_t one = 0;
    for (size_t k = 0; k < blocks.size() && !one; k++)
        if (b_med[k] <= 1.25 * b_med.back()) one = blocks[k];
    std::printf("Bytes per buffer (test 1): %zu\n", one);
    if (j0 && j0 == j1 && one == LINE)
        std::printf("RESULT: about %d write-combining buffers x %zu B = %zu B per core\n", j0, LINE, (size_t)j0 * LINE);
    else
        std::printf("RESULT: not clear (layouts disagree, no jump, or a buffer is not %zu B); see the tables\n", LINE);
    return 0;
}
