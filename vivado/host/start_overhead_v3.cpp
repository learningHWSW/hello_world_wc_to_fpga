// Start-overhead v3: one cold job of the free-running vadd_free (windows 4/5) per process, then STAT (job counter).
#include "overhead_common.h"

using namespace oh;

static const uint32_t FREE_CMD_STAT = 0x54415453u;   // must match src_push/vadd_free.cpp

int main(int argc, char** argv) {
    long arg = cold_role(argc, argv);
    // the check child (-1) runs first: STAT proves the kernel is between jobs before any data is sent
    if (arg == -2) return run_cold(argv, "v3", {"push", "result"}, true, 1);

    stop_on_signals();
    const size_t bytes = arg > 0 ? (size_t)arg : 64;
    Card c = open_card(bytes);
    const int W1 = 4, W2 = 5;
    require_windows(c, {W1, W2}, "vadd_free");
    alignas(64) uint32_t hdr[16] = {};
    auto push_header = [&](uint32_t lines, uint32_t cmd, uint64_t addr) {
        hdr[0] = lines;
        hdr[1] = cmd;
        hdr[2] = (uint32_t)addr;
        hdr[3] = (uint32_t)(addr >> 32);
        c.win.push(W1, hdr, 64);
    };
    // STAT: the kernel writes {magic, jobs since reset} to out line 0; false on timeout
    auto stat = [&](uint32_t* jobs, double timeout_us) -> bool {
        c.out[0] = SENTINEL;
        c.out[1] = 0;
        _mm_mfence();
        push_header(0, FREE_CMD_STAT, c.out_axi);
        _mm_sfence();
        if (!wait_result(c.out, timeout_us)) return false;
        if (c.out[0] != FREE_CMD_STAT) die("vadd_free status line: bad magic " + std::to_string(c.out[0]));
        *jobs = c.out[1];
        return true;
    };
    c.win.reset(W1);
    c.win.reset(W2);
    uint32_t jobs = 0;

    if (arg < 0) {   // ---- check child: is the kernel alive and between jobs?
        if (!stat(&jobs, 1e5))
            die("vadd_free does not answer a STAT header within 100 ms: an earlier run was killed in the middle of a "
                "job (ap_ctrl_none: no way to reset it from the host), or the bitstream has no vadd_free. "
                "Reload: make program-overhead;" + c.win.status({W1, W2}));
        send_cold(c, jobs, {});
        return 0;
    }

    // ---- child: one cold job of `arg` bytes per buffer (the previous process ended with a STAT: kernel idle)
    const volatile uint32_t* last = c.out + bytes / 4 - 1;
    prepare_call(c, bytes);
    clk::time_point t0 = clk::now();
    push_header((uint32_t)(bytes / 64), 0, c.out_axi);
    push_inputs(c, W1, W2, bytes);
    clk::time_point tp = clk::now();
    if (!wait_result(last, TIMEOUT_US))
        die("no result from vadd_free after 5 s (size " + size_label(bytes) + ");" + c.win.status({W1, W2}));
    clk::time_point tr = clk::now();

    Checker check;
    check(c, bytes, 0);
    if (!stat(&jobs, TIMEOUT_US)) die("vadd_free: no STAT answer after the job;" + c.win.status({W1, W2}));
    if (check.bad || !c.win.check({W1, W2})) return 1;
    send_cold(c, jobs, {us_between(t0, tp), us_between(t0, tr)});
    return 0;
}
