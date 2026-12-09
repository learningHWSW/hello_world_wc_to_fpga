// win_probe: per push window, its PAT memory type and the CPU's WC push speed (1 MiB, discard mode, cold then warm);
// then the kernels' windows in normal mode: the same pushes with the kernel idle (lines wait in the window) and running.
#include "overhead_common.h"

using namespace oh;

static const size_t BYTES = 1 * MiB;

// normal-mode test. Register offsets as in xvadd_push_hw.h (no HLS headers needed here); vadd_none has no registers.
static const uint64_t PUSH_OUT = 0x10, PUSH_SIZE = 0x1c;
static const std::vector<size_t> IDLE_LINES = {16, 64, 256};       // kernel idle: well below the window's 512-line FIFO
static const std::vector<size_t> RUN_LINES = {16, 64, 256, 4096};  // per input

// every PAT entry that overlaps [lo, hi): the memory type the kernel recorded for each part of a BAR
static void print_pat(uint64_t lo, uint64_t hi) {
    std::ifstream f("/sys/kernel/debug/x86/pat_memtype_list");
    if (!f) die("cannot read /sys/kernel/debug/x86/pat_memtype_list (root, debugfs mounted?)");
    std::regex re("\\[mem 0x([0-9a-fA-F]+)-0x([0-9a-fA-F]+)\\]");
    for (std::string ln; std::getline(f, ln);) {
        std::smatch m;
        if (!std::regex_search(ln, m, re)) continue;
        uint64_t s = std::stoull(m[1].str(), nullptr, 16), e = std::stoull(m[2].str(), nullptr, 16);
        if (s < hi && e > lo) std::cout << "  " << ln << "\n";
    }
}

static uint64_t lines_in(Card& c, int p) { return c.win.r64(p, R_LINES_IN) & ((1ull << 48) - 1); }
static uint64_t lines_out(Card& c, int p) { return c.win.r64(p, R_LINES_OUT) & ((1ull << 48) - 1); }
static void wait_in(Card& c, int p, uint64_t n) {   // every pushed line accepted by window p
    clk::time_point w0 = clk::now();
    while (lines_in(c, p) < n)
        if (us_between(w0, clk::now()) > TIMEOUT_US) die("window " + std::to_string(p) + " did not accept the lines;" + c.win.status({p}));
}
static double gbps(size_t lines, double us) { return 2.0 * lines * 64 / (us * 1e3); }   // in1 + in2
static void header(Card& c, int p, uint32_t lines, uint64_t out) {   // a vadd_none job header: {size in words, out}
    alignas(64) uint32_t h[16] = {};
    h[0] = lines * 16;
    h[2] = (uint32_t)out;
    h[3] = (uint32_t)(out >> 32);
    c.win.push(p, h, 64);
}
// vadd_none job of `lines` zero lines (scratch out): fill the scratch's results with the sentinel first, then wait for
// the last one (zero + zero = 0)
static void wait_scratch(Card& c, uint32_t* scratch, size_t lines, const char* what) {
    if (!wait_result(scratch + lines * 16 - 1, TIMEOUT_US))
        die(std::string("vadd_none: no result for the ") + what + " job; " + V2_BUSY + " stays set: make program-overhead;" +
            c.win.status({2, 3}));
}

// One kernel and its two windows, normal mode: rows discard / idle / running, push GB/s per size.
// Idle: nothing is reset after the push; a real job then consumes exactly the lines pushed, so nothing stays behind
// (the kernel's input register takes lines even while idle, and a window reset does not clear it).
// v2 (vadd_none) is always running and reads in1 as job headers: the zero in1 lines are headers of empty jobs, so
// "idle" means only in2's lines wait; a job of n lines then takes them.
static void normal_mode(Card& c, int w1, int w2, bool none, uint32_t* scratch, uint64_t scratch_axi) {
    const char* name = none ? "vadd_none" : "vadd_push";
    Kernel k = c.kernel(K_PUSH);
    if (none) {
        if (access(V2_BUSY, F_OK) == 0) {
            std::cout << std::setw(3) << w1 << "/" << w2 << "  " << name << ": " << V2_BUSY
                      << " is set (interrupted run?): skipped\n";
            return;
        }
    } else {
        if (k.ctrl() & AP_DONE) k.cont();
        if (!(k.ctrl() & AP_IDLE)) {
            std::cout << std::setw(3) << w1 << "/" << w2 << "  " << name << " is running (interrupted run?): skipped\n";
            return;
        }
    }
    auto row = [&](const char* state, const std::vector<double>& v) {
        std::cout << std::setw(3) << w1 << "/" << w2 << "  " << std::left << std::setw(13) << name << std::setw(9) << state
                  << std::right;
        for (size_t i = 0; i < RUN_LINES.size(); i++)
            if (i < v.size()) std::cout << std::setw(11) << v[i];
            else std::cout << std::setw(11) << "-";
    };
    std::vector<double> v;
    for (size_t n : RUN_LINES) {   // reference: discard mode, same sizes
        c.win.reset(w1);
        c.win.reset(w2);
        c.win.w64(w1, R_CTRL, 2);
        c.win.w64(w2, R_CTRL, 2);
        clk::time_point t0 = clk::now();
        push_inputs(c, w1, w2, n * 64);
        double us = us_between(t0, clk::now());
        wait_in(c, w1, n);
        wait_in(c, w2, n);
        v.push_back(gbps(n, us));
    }
    c.win.reset(w1);
    c.win.reset(w2);
    row("discard", v);
    std::cout << "\n";

    if (none) v2_begin();   // from here on, vadd_none may hold lines of an unfinished job
    v.clear();
    uint64_t out1 = 0, out2 = 0;
    for (size_t n : IDLE_LINES) {   // kernel idle: the lines stay in the windows (and the kernel's input register)
        c.win.reset(w1);
        c.win.reset(w2);
        clk::time_point t0 = clk::now();
        push_inputs(c, w1, w2, n * 64);   // vadd_none: in1 lines are all zero = headers of empty jobs
        double us = us_between(t0, clk::now());
        wait_in(c, w1, n);
        wait_in(c, w2, n);
        out1 = lines_out(c, w1);
        out2 = lines_out(c, w2);
        v.push_back(gbps(n, us));
        if (!none) {   // drain: one call of exactly n lines
            k.w64(PUSH_OUT, scratch_axi);
            k.w32(PUSH_SIZE, (uint32_t)(n * 16));
            k.start();
            if (!k.wait_done(TIMEOUT_US)) die("vadd_push did not finish the drain call: make program-overhead");
            k.cont();
        } else {       // drain: one job of n lines (n zero in1 lines + the n waiting in2 lines)
            std::fill(scratch, scratch + n * 16, SENTINEL);
            _mm_mfence();
            header(c, w1, (uint32_t)n, scratch_axi);
            c.win.push(w1, c.src1, n * 64);
            _mm_sfence();
            wait_scratch(c, scratch, n, "drain");
        }
    }
    row("idle", v);
    std::cout << "   lines past the windows: " << out1 << " / " << out2 << "\n";

    v.clear();
    for (size_t n : RUN_LINES) {
        c.win.reset(w1);
        c.win.reset(w2);
        if (!none) {
            k.w64(PUSH_OUT, scratch_axi);
            k.w32(PUSH_SIZE, (uint32_t)(n * 16));
            k.start();
        } else {
            std::fill(scratch, scratch + n * 16, SENTINEL);
            _mm_mfence();
        }
        clk::time_point t0 = clk::now();
        if (none) header(c, w1, (uint32_t)n, scratch_axi);
        push_inputs(c, w1, w2, n * 64);
        double us = us_between(t0, clk::now());
        v.push_back(gbps(n, us));
        if (!none) {
            if (!k.wait_done(TIMEOUT_US)) die("vadd_push: no ap_done;" + c.win.status({w1, w2}));
            k.cont();
        } else {
            wait_scratch(c, scratch, n, "running");
        }
    }
    if (none) v2_end();
    row("running", v);
    std::cout << "\n";
}

int main(int argc, char** argv) {
    no_args(argc, argv);
    Card c = open_card(BYTES);
    std::cout << std::fixed << std::setprecision(2);
    for (const links::Link* l : {&c.L.a, &c.L.b}) {
        if (!l->bar0) continue;
        std::cout << "\nPAT entries overlapping " << l->role << " BAR0 [0x" << std::hex << l->bar0_phys << ", 0x"
                  << l->bar0_phys + (16ull << 20) << ")" << std::dec << ":\n";
        print_pat(l->bar0_phys, l->bar0_phys + (16ull << 20));
    }

    std::cout << "\nwin  link  BAR0 offset  PAT type          cold push GB/s  warm push GB/s   (1 MiB, discard mode)\n";
    for (int p : loaded_windows()) {
        const links::Link& l = (c.L.dual && (p & 1)) ? c.L.b : c.L.a;
        uint64_t phys = l.bar0_phys + (uint64_t)(c.win.base[p] - l.bar0);
        std::string pat = links::pat_type(phys);
        c.win.reset(p);
        c.win.w64(p, R_CTRL, 2);   // discard mode: lines are counted in LINES_IN, then dropped (no kernel)
        volatile uint64_t* lines_in = reinterpret_cast<volatile uint64_t*>(c.win.reg(p) + R_LINES_IN);
        double gbps[2];
        for (int run = 0; run < 2; run++) {   // run 0 touches this window's pages for the first time
            uint64_t base = *lines_in;
            clk::time_point t0 = clk::now();
            c.win.push(p, c.src1, BYTES);
            _mm_sfence();
            clk::time_point t1 = clk::now();
            clk::time_point w0 = clk::now();
            while (((*lines_in - base) & ((1ull << 48) - 1)) < BYTES / 64)
                if (us_between(w0, clk::now()) > TIMEOUT_US) die("window " + std::to_string(p) + " did not count the lines");
            gbps[run] = BYTES / (us_between(t0, t1) * 1e3);
        }
        uint64_t err = c.win.r64(p, R_ERRORS);
        c.win.reset(p);   // leave discard mode
        std::cout << std::setw(3) << p << "  " << std::setw(4) << (&l == &c.L.b ? "B" : "A") << "  " << std::setw(8)
                  << (c.win.base[p] - l.bar0) / (1 << 20) << " MB  " << std::left << std::setw(18)
                  << (pat.empty() ? "?" : pat) << std::right << std::setw(14) << gbps[0] << std::setw(16) << gbps[1]
                  << (err ? "   ERRORS " + std::to_string(err) : "") << "\n";
    }
    std::cout << "\nAll windows should show write-combining and about the same speed (~5 GB/s on Gen3 x16).\n";

    // ---- normal mode: windows 0/1 (vadd_push) and, in the overhead bitstream, 2/3 (vadd_none)
    std::vector<int> have = loaded_windows();
    auto has = [&](int p) { return std::find(have.begin(), have.end(), p) != have.end(); };
    std::memset(c.src1, 0, RUN_LINES.back() * 64);   // zero data: harmless as vadd_none headers (empty jobs)
    std::memset(c.src2, 0, RUN_LINES.back() * 64);
    uint32_t* scratch = reinterpret_cast<uint32_t*>(c.H + (960u << 20));   // kernel output goes here
    const uint64_t scratch_axi = c.axi(scratch);
    std::cout << "\nnormal mode, push GB/s (in1 + in2) per size (lines per input); idle = kernel not started\n"
              << "win  kernel       state    ";
    for (size_t n : RUN_LINES) std::cout << std::setw(11) << (std::to_string(n) + " lines");
    std::cout << "\n";
    normal_mode(c, 0, 1, false, scratch, scratch_axi);
    std::ifstream kl("/run/wcbw_kernels");   // windows 2/3 feed vadd_none only in a bitstream that lists it
    bool none = false;
    for (std::string k; kl >> k;) none = none || k == "vadd_none";
    if (has(2) && has(3) && none) normal_mode(c, 2, 3, true, scratch, scratch_axi);
    else if (has(2) && has(3)) std::cout << "2/3  not vadd_none (older overhead bitstream): skipped\n";
    std::cout << "If idle is fast but running is slow, the running kernel slows the window down; if idle is slow too,\n"
                 "the window path itself is the limit.\n";
    return 0;
}
