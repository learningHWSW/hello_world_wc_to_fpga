// Start-overhead v2: one cold call of vadd_none (windows 2/3) per process. vadd_none is v1's vadd_push with
// ap_ctrl_none: no registers, no ap_start, no ap_done. The call is v1's without the control part: one header line on
// in1 carrying v1's two arguments {size in words, out}, then the data, pushed exactly as v1 pushes it.
#include "overhead_common.h"

using namespace oh;

int main(int argc, char** argv) {
    long arg = cold_role(argc, argv);
    if (arg == -2) return run_cold(argv, "v2", {"push", "result"});

    // ---- child: one cold call of `arg` bytes per buffer
    stop_on_signals();
    require_kernel("vadd_none");   // before anything touches the card: windows 2/3 may feed another kernel
    v2_require_idle();
    const size_t bytes = (size_t)arg;
    const uint32_t words = (uint32_t)(bytes / 4);
    Card c = open_card(bytes);
    const int W1 = 2, W2 = 3;
    require_windows(c, {W1, W2}, "vadd_none");
    c.win.reset(W1);
    c.win.reset(W2);
    alignas(64) uint32_t hdr[16] = {};   // src_push/vadd_none.cpp: bits 31:0 size (words), bits 127:64 out
    hdr[0] = words;
    hdr[2] = (uint32_t)c.out_axi;
    hdr[3] = (uint32_t)(c.out_axi >> 32);
    const volatile uint32_t* last = c.out + words - 1;
    prepare_call(c, bytes);
    v2_begin();
    clk::time_point t0 = clk::now();
    c.win.push(W1, hdr, 64);
    push_inputs(c, W1, W2, bytes);
    clk::time_point tp = clk::now();
    if (!wait_result(last, TIMEOUT_US))
        die("no result from vadd_none after 5 s (size " + size_label(bytes) + "); " + V2_BUSY +
            " stays set: make program-overhead;" + c.win.status({W1, W2}));
    clk::time_point tr = clk::now();
    v2_end();   // the last result is in, so the job is over: the kernel waits for the next header
    Checker check;
    check(c, bytes, 0);
    if (check.bad || !c.win.check({W1, W2})) return 1;
    send_cold(c, {us_between(t0, tp), us_between(t0, tr)});
    return 0;
}
