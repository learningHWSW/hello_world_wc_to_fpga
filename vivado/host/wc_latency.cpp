// wc_latency: WC write -> FPGA latency: push N bytes into a push window (discard mode), poll its LINES_IN until counted.
#include "overhead_common.h"

#include <x86intrin.h>

using namespace oh;

static const uint64_t CNT_MASK = (1ull << 48) - 1;   // LINES_IN is a 48-bit counter
static const uint64_t MAX_POLLS = 10000000;          // ~10 s of reads: the line never arrived

static inline uint64_t tsc() {   // lfence on both sides: earlier loads are complete, later ones not started
    _mm_lfence();
    uint64_t t = __rdtsc();
    _mm_lfence();
    return t;
}
static double tsc_per_us() {   // TSC ticks per microsecond, against steady_clock over 100 ms
    clk::time_point a = clk::now();
    uint64_t t0 = tsc();
    sleep_us(1e5);
    uint64_t t1 = tsc();
    return (double)(t1 - t0) / us_between(a, clk::now());
}

int main(int argc, char** argv) {
    no_args(argc, argv);
    const std::vector<size_t> sizes = {64, 128, 256, 512, 1 * KiB, 4 * KiB};
    const int p = 0;   // push window 0 (link A)

    Card c = open_card(sizes.back());
    Windows& w = c.win;
    w.reset(p);
    w.w64(p, R_CTRL, 2);   // discard mode: lines are reordered and counted in LINES_IN, then dropped (no kernel)
    volatile uint64_t* lines_in = reinterpret_cast<volatile uint64_t*>(w.reg(p) + R_LINES_IN);
    const double tpu = tsc_per_us();

    const std::string variant = "default";
    Csv csv(c, "wc_latency");
    std::cout << std::fixed << std::setprecision(2);
    std::cout << "\n==== WC write -> FPGA latency, push window " << p << " (discard mode) ====\n";
    std::cout << "TSC " << tpu * 1e-3 << " GHz. metrics in us:  read = one MMIO read of LINES_IN alone (round trip)\n"
              << "  push = WC stores + sfence returned (CPU side only)   seen = push start .. LINES_IN counts every line\n"
              << "  one-way = seen - read / 2 (assumes the read's way back takes half its round trip)\n\n";
    print_header();

    for (size_t bytes : sizes) {
        const uint64_t lines = bytes / 64;
        std::vector<Series> ss = {{"read"}, {"push"}, {"seen"}, {"one-way"}};
        uint64_t polls_sum = 0, polls_max = 0, polls_one = 0;
        for (int it = 0; it <= ITERS; ++it) {
            _mm_mfence();
            uint64_t r0 = tsc();
            uint64_t base = *lines_in;
            uint64_t r1 = tsc();
            uint64_t t0 = tsc();
            w.push(p, c.src1, bytes);
            _mm_sfence();
            uint64_t t1 = tsc();
            uint64_t polls = 0, v;
            do {
                v = *lines_in;
                if (++polls > MAX_POLLS)
                    die("window " + std::to_string(p) + " never counted the lines (size " + size_label(bytes) + ");" +
                        w.status({p}));
            } while (((v - base) & CNT_MASK) < lines);
            uint64_t t2 = tsc();
            double read = (r1 - r0) / tpu, seen = (t2 - t0) / tpu;
            record(ss, it, {read, (t1 - t0) / tpu, seen, seen - read / 2});
            polls_sum += polls;
            polls_max = std::max(polls_max, polls);
            polls_one += polls == 1;
        }
        report(csv.f, "wc", variant, bytes, ss);
        std::cout << std::setw(9) << "" << "  polls per call: mean " << (double)polls_sum / (ITERS + 1) << ", max "
                  << polls_max << ", first read already saw the lines in " << 100.0 * polls_one / (ITERS + 1)
                  << "% of calls\n";
    }

    uint64_t errors = w.r64(p, R_ERRORS);
    w.reset(p);   // leave discard mode
    csv.f.flush();
    if (!csv.f) die("writing " + csv.path + " failed");
    if (errors) std::cerr << "push window " << p << " reports errors " << errors << "\n";
    std::cout << "\nResults written to " << csv.path << "\n" << (errors ? "TEST FAILED\n" : "TEST PASSED\n");
    return errors ? 1 : 0;
}
