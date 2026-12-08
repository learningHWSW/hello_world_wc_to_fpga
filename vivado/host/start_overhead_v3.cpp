/*
 * Kernel-start overhead test, VERSION 3: a free-running kernel (ap_ctrl_none), no control interface at all.
 *
 * Bitstream wcbw_overhead.bit (make bitstream-overhead). Kernel vadd_free (src_push/vadd_free.cpp) on push
 * windows 4 / 5. It has no s_axi_control: no ap_start, no ap_done, no argument registers. It runs from reset and
 * waits on its input stream; every job is announced in-band by a 64 B header line on in1 that also carries the
 * output address. The host never touches BAR2 in this version.
 *
 *   one call:
 *     t0 -> push header line (lines = N, out address) on in1, then in1 / in2 with WC stores into BAR0,
 *           interleaved, sfence                                                                  [push]
 *        -> last word of out in host memory != sentinel                                     [result] = [call]
 *   [result] is measured exactly as in versions 1 and 2. Compared with version 2 the per-call work is the same
 *   (one header line + data); the difference is only that the kernel was never started: it has no
 *   ap_start / ap_done handshake at all. python3 host/compare_overhead.py prints v3 next to v1 / v2.
 *
 * No STOP exists. Instead the host sends STAT headers (before and after the measurement): the kernel writes a
 * status line (magic, number of add jobs since reset) into host memory. after - before must equal the jobs sent.
 * The STAT at the start also checks that the kernel is alive and idle (between jobs).
 *
 * Caveat of ap_ctrl_none: the host cannot reset or stop the kernel. If this program is killed (SIGKILL) in the
 * middle of a job, the kernel keeps waiting for the rest of that job's data, with an out address in the dead
 * process's memory. The next run detects this (no STAT answer) and asks for a reload: make program-overhead.
 * SIGINT / SIGTERM are safe: the current call finishes first.
 *
 *   sudo ./start_overhead_v3 [--start-gap-us U] [common options]
 */
#include "overhead_common.h"

#include <csignal>

using namespace oh;

static const uint32_t FREE_CMD_STAT = 0x54415453u;   // must match src_push/vadd_free.cpp
static volatile std::sig_atomic_t g_stop = 0;
static void on_signal(int) { g_stop = 1; }

int main(int argc, char** argv) {
    Opts o;
    o.sizes = parse_sizes("64,256,1K,4K,16K,64K,256K,1M");
    double start_gap_us = 1000;
    for (int a = 1; a < argc; a++) {
        std::string s = argv[a];
        if (parse_common(o, a, argc, argv)) continue;
        if (s == "--start-gap-us") {
            if (a + 1 >= argc) die("missing value for " + s);
            start_gap_us = std::stod(argv[++a]);
        } else if (s == "-h" || s == "--help") {
            std::cout << "usage: sudo " << argv[0] << " [--start-gap-us U] [options]\n"
                      << "  --start-gap-us U   wait U us after the first STAT before the first job (default 1000,\n"
                      << "                     as version 2 waits after its ap_start)\n"
                      << COMMON_USAGE;
            return 0;
        } else die("unknown argument " + s + " (--help)");
    }
    check_opts(o);
    for (size_t b : o.sizes)
        if (b == 0) die("version 3 has no zero-byte call (an empty job leaves nothing to observe)");
    if (mkdir(o.outdir.c_str(), 0755) != 0 && errno != EEXIST) die("cannot create output directory " + o.outdir);

    Card c = open_card(o);
    Windows& win = c.win;
    const int W1 = 4, W2 = 5;
    const double TMO = 5e6;   // us
    alignas(64) uint32_t hdr[16] = {};
    auto push_header = [&](uint32_t lines, uint32_t cmd, uint64_t addr) {
        hdr[0] = lines;
        hdr[1] = cmd;
        hdr[2] = (uint32_t)addr;
        hdr[3] = (uint32_t)(addr >> 32);
        win.push(W1, hdr, 64);
    };
    // STAT: the kernel writes {magic, jobs} to out line 0 (outside every timed call); false on timeout
    auto stat = [&](uint32_t* jobs, double tmo_us, double* rt_us) -> bool {
        c.out[0] = SENTINEL;
        c.out[1] = 0;
        _mm_mfence();
        clk::time_point t0 = clk::now();
        push_header(0, FREE_CMD_STAT, c.out_axi);
        _mm_sfence();
        if (!wait_result(c.out, tmo_us)) return false;
        if (rt_us) *rt_us = us_between(t0, clk::now());
        if (c.out[0] != FREE_CMD_STAT) die("vadd_free status line: bad magic " + std::to_string(c.out[0]));
        *jobs = c.out[1];
        return true;
    };

    // ---- the kernel runs since the last reset: check that it is alive and between jobs
    win.reset(W1);
    win.reset(W2);
    uint32_t jobs0 = 0;
    double stat_us = 0;
    if (!stat(&jobs0, 1e5, &stat_us))
        die("vadd_free does not answer a STAT header within 100 ms: an earlier run was killed in the middle of a "
            "job (ap_ctrl_none: no way to reset it from the host), or the bitstream has no vadd_free. "
            "Reload: make program-overhead;" + win.status({W1, W2}));
    if (start_gap_us > 0) {
        timespec ts{(time_t)(start_gap_us / 1e6), (long)(std::fmod(start_gap_us, 1e6) * 1e3)};
        nanosleep(&ts, nullptr);
    }

    std::string variant = variant_tag(o, "");
    std::string csvFile = o.outdir + "/start_overhead_v3" + c.L.suffix() + (c.is_wc ? "" : "_NOT_WC") + ".csv";
    std::ofstream csv(csvFile);
    if (!csv) die("cannot write " + csvFile);
    csv << CSV_HEADER;

    std::cout << std::fixed << std::setprecision(2);
    std::cout << "\n==== start-overhead VERSION 3: vadd_free free-running (ap_ctrl_none), no control registers  ["
              << variant << "] ====\n";
    std::cout << "kernel running since reset, never started by the host; STAT round trip (header -> status line in "
                 "host memory) "
              << stat_us << " us, " << jobs0 << " jobs since reset; first job " << start_gap_us << " us later\n";
    std::cout << "metrics, all from t0 = start of the call:  push = header (+ out address) + inputs pushed + sfence"
                 "   result = output seen in host memory\n  (nothing else to do: result is the whole call)\n\n";
    print_header();

    bool all_ok = true;
    uint32_t jobs = 0;
    Checker check;
    // Ctrl-C / kill: finish the current call (the kernel must not stay inside a job), then the final STAT
    std::signal(SIGINT, on_signal);
    std::signal(SIGTERM, on_signal);
    for (size_t bytes : o.sizes) {
        const uint32_t lines = (uint32_t)(bytes / 64);
        const volatile uint32_t* last = c.out + bytes / 4 - 1;
        std::vector<Series> ss = {{"push"}, {"result"}};
        for (int it = 0; it <= o.iters; ++it) {
            prepare_call(c, o, bytes);
            clk::time_point t0 = clk::now();
            push_header(lines, 0, c.out_axi);
            for (size_t off = 0; off < bytes; off += o.chunk) {   // interleave in1 / in2 (lockstep consumption)
                size_t n = std::min(o.chunk, bytes - off);
                win.push(W1, reinterpret_cast<const uint8_t*>(c.src1) + off, n);
                win.push(W2, reinterpret_cast<const uint8_t*>(c.src2) + off, n);
            }
            _mm_sfence();
            clk::time_point tp = clk::now();
            if (!wait_result(last, TMO))
                die("no result from vadd_free after 5 s (size " + size_label(bytes) + ", job " +
                    std::to_string(jobs + 1) + ");" + win.status({W1, W2}));
            clk::time_point tr = clk::now();
            ++jobs;
            double v[2] = {us_between(t0, tp), us_between(t0, tr)};
            for (int m = 0; m < 2; ++m) {
                if (it == 0) ss[m].first = v[m];
                else ss[m].warm.push_back(v[m]);
            }
            check(c, bytes, it);
            if (g_stop) break;
        }
        if (g_stop) {
            std::cout << "interrupted (partial size not reported)\n";
            all_ok = false;
            break;
        }
        report(csv, "v3", variant, bytes, ss);
    }

    // ---- final STAT: every job must have been run (the kernel counts them since reset, mod 2^32)
    uint32_t jobs1 = 0;
    if (!stat(&jobs1, TMO, nullptr)) die("vadd_free: no STAT answer after the last job;" + win.status({W1, W2}));
    uint32_t done = jobs1 - jobs0;
    std::cout << "\nSTAT: jobs since reset " << jobs0 << " -> " << jobs1 << " = " << done << " run, jobs sent = " << jobs
              << " (no start, no ap_done: the kernel was free-running the whole time)\n";
    if (done != jobs) {
        std::cerr << "jobs run " << done << " != jobs sent " << jobs << "\n";
        all_ok = false;
    }
    std::cout << "window state:" << win.status({W1, W2}) << "\n";
    if (!win.check({W1, W2})) all_ok = false;
    if (!check.summary(jobs)) all_ok = false;
    csv.flush();
    if (!csv) die("writing " + csvFile + " failed");
    std::cout << "Results written to " << csvFile << "\n";
    std::cout << (all_ok ? "TEST PASSED\n" : "TEST FAILED\n");
    return all_ok ? 0 : 1;
}
