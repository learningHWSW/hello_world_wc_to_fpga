// win_probe: per push window, its PAT memory type and the CPU's WC push speed (1 MiB, discard mode, cold then warm).
#include "overhead_common.h"

using namespace oh;

static const size_t BYTES = 1 * MiB;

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
    return 0;
}
