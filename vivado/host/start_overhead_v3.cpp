// Start-overhead v3: vadd_free (windows 4/5) is free-running (ap_ctrl_none); jobs in-band, STAT checks before / after.
#include "overhead_common.h"

using namespace oh;

static const uint32_t FREE_CMD_STAT = 0x54415453u;   // must match src_push/vadd_free.cpp

int main(int argc, char** argv) {
    Opts o;
    o.sizes = parse_sizes("64,256,1K,4K,16K,64K,256K,1M");
    parse_args(o, argc, argv, "[options]\n", [](const std::string&, auto&) { return false; });
    forbid_zero_size(o, "version 3");

    Card c = open_card(o);
    const int W1 = 4, W2 = 5;
    alignas(64) uint32_t hdr[16] = {};
    auto push_header = [&](uint32_t lines, uint32_t cmd, uint64_t addr) {
        hdr[0] = lines;
        hdr[1] = cmd;
        hdr[2] = (uint32_t)addr;
        hdr[3] = (uint32_t)(addr >> 32);
        c.win.push(W1, hdr, 64);
    };
    // STAT: the kernel writes {magic, jobs} to out line 0 (outside every timed call); false on timeout
    auto stat = [&](uint32_t* jobs, double timeout_us, double* rt_us) -> bool {
        c.out[0] = SENTINEL;
        c.out[1] = 0;
        _mm_mfence();
        clk::time_point t0 = clk::now();
        push_header(0, FREE_CMD_STAT, c.out_axi);
        _mm_sfence();
        if (!wait_result(c.out, timeout_us)) return false;
        if (rt_us) *rt_us = us_between(t0, clk::now());
        if (c.out[0] != FREE_CMD_STAT) die("vadd_free status line: bad magic " + std::to_string(c.out[0]));
        *jobs = c.out[1];
        return true;
    };

    // ---- the kernel runs since the last reset: check that it is alive and between jobs
    c.win.reset(W1);
    c.win.reset(W2);
    uint32_t jobs0 = 0;
    double stat_us = 0;
    if (!stat(&jobs0, 1e5, &stat_us))
        die("vadd_free does not answer a STAT header within 100 ms: an earlier run was killed in the middle of a "
            "job (ap_ctrl_none: no way to reset it from the host), or the bitstream has no vadd_free. "
            "Reload: make program-overhead;" + c.win.status({W1, W2}));

    std::string variant = variant_tag(o, "");
    Csv csv(o, c, "start_overhead_v3");
    std::cout << std::fixed << std::setprecision(2);
    std::cout << "\n==== start-overhead VERSION 3: vadd_free free-running (ap_ctrl_none), no control registers  ["
              << variant << "] ====\n";
    std::cout << "kernel running since reset, never started by the host; STAT round trip (header -> status line in "
                 "host memory) "
              << stat_us << " us, " << jobs0 << " jobs since reset; first job right after\n";
    std::cout << "metrics, all from t0 = start of the call:  push = header (+ out address) + inputs pushed + sfence"
                 "   result = output seen in host memory\n  (nothing else to do: result is the whole call)\n\n";
    print_header();

    // Ctrl-C / kill: finish the current call (the kernel must not stay inside a job), then the final STAT
    stop_on_signals();
    Checker check;
    uint32_t jobs = 0;
    bool ok = run_inband_jobs(c, o, W1, W2, "vadd_free", "v3", variant, csv, check, jobs,
                              [&](uint32_t lines) { push_header(lines, 0, c.out_axi); },
                              [] { return std::string(); });

    // ---- final STAT: every job must have been run (the kernel counts them since reset, mod 2^32)
    uint32_t jobs1 = 0;
    if (!stat(&jobs1, TIMEOUT_US, nullptr)) die("vadd_free: no STAT answer after the last job;" + c.win.status({W1, W2}));
    uint32_t done = jobs1 - jobs0;
    std::cout << "\nSTAT: jobs since reset " << jobs0 << " -> " << jobs1 << " = " << done << " run, jobs sent = " << jobs
              << " (no start, no ap_done: the kernel was free-running the whole time)\n";
    if (done != jobs) {
        std::cerr << "jobs run " << done << " != jobs sent " << jobs << "\n";
        ok = false;
    }
    return finish(c, {W1, W2}, check, jobs, csv, ok);
}
