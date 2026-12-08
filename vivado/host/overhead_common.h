/*
 * Shared host code for the kernel-start overhead test (wcbw_overhead.bit, make bitstream-overhead):
 *   start_overhead_v1.cpp  version 1: the host sets ap_start of vadd_push for every call   (push windows 0 / 1)
 *   start_overhead_v2.cpp  version 2: vadd_persist is started once and waits for the host's data  (windows 2 / 3)
 *   start_overhead_v3.cpp  version 3: vadd_free is free-running (ap_ctrl_none), no control registers  (windows 4 / 5)
 * All push their inputs with write-combining stores into BAR0 and detect the result the same way: the last
 * 32-bit word of the output in host memory changes from a sentinel. So the versions differ only in how a
 * call is launched (and, for version 1, in the ap_done / ap_continue handshake after it).
 *
 * Device access, WC check and host memory are the same as in wcbw_host.cpp: sysfs BAR files (BAR0 through
 * resource0_wc, checked against the kernel PAT table), one 1 GB hugepage, physical addresses from pagemap.
 * PCIe layout (pcie_links.h): Gen3 x16 (one device), or Gen4 x8 + x4 (PCIE=gen4x8x4): the in1 windows (0, 2, 4) on
 * link A, the in2 windows (1, 3, 5) on link B; control and results on link A. CSV names then get _gen4x8x4.
 */
#pragma once
#include <algorithm>
#include <cerrno>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <dirent.h>
#include <fcntl.h>
#include <fstream>
#include <immintrin.h>
#include <iomanip>
#include <iostream>
#include <regex>
#include <sched.h>
#include <sstream>
#include <string>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <vector>

#include "pcie_links.h"   // link layout: Gen3 x16, or Gen4 x8 (link A) + Gen4 x4 (link B)

#ifndef MAP_HUGE_SHIFT
#define MAP_HUGE_SHIFT 26
#endif

namespace oh {

using clk = std::chrono::steady_clock;

static const uint64_t HOSTB = 0x0000100000000000ull;   // S_AXI_B window base (bd: HOSTB)
static const uint64_t K_PERSIST = 0x20000;              // vadd_persist control in BAR2 (overhead design only)
static const uint64_t K_PUSH = 0x30000;                 // vadd_push control in BAR2
static const size_t HUGE = 1ull << 30;
static const int NWIN = 8;                              // hub windows (0/1 = vadd_push, 2/3 = vadd_persist, 4/5 = vadd_free)
static const uint64_t WIN_LINES = 16384, WIN_REG = 0x101000;   // window p's base: links::Links::window_base
static const uint64_t R_CTRL = 0x00, R_SPILL_LOG = 0x10, R_LINES_IN = 0x40, R_LINES_OUT = 0x48, R_ERRORS = 0x60;
static const uint32_t SENTINEL = 0xDEADBEEFu;           // never a result: in1 + in2 = 4 i + 7 for i < 2^26
static const size_t MAX_BYTES = 256ull << 20;           // per buffer (in1, in2, out, ref in one 1 GB hugepage)
static const uint32_t AP_START = 0x1, AP_DONE = 0x2, AP_IDLE = 0x4, AP_CONTINUE = 0x10;

[[noreturn]] static void die(const std::string& m) {
    std::cerr << "ERROR: " << m << "\n";
    std::exit(2);
}
static double us_between(clk::time_point a, clk::time_point b) {
    return std::chrono::duration<double, std::micro>(b - a).count();
}

// ------------------------------------------------------------------ host memory
static uint64_t phys_of(void* va) {
    int fd = open("/proc/self/pagemap", O_RDONLY);
    if (fd < 0) die("open /proc/self/pagemap");
    uint64_t ent = 0;
    off_t off = (off_t)((uintptr_t)va / 4096) * 8;
    if (pread(fd, &ent, 8, off) != 8) die("pread pagemap");
    close(fd);
    if (!(ent >> 63)) die("page not present");
    uint64_t pfn = ent & ((1ull << 55) - 1);
    if (!pfn) die("pagemap PFN is 0: needs root (CAP_SYS_ADMIN)");
    return pfn * 4096 + ((uintptr_t)va & 4095);
}

// ------------------------------------------------------------------ WC copy: AVX2 non-temporal 32 B stores
__attribute__((optimize("O3"), target("avx2"))) static void wc_copy(void* dst, const void* src, size_t n) {
    auto* d = reinterpret_cast<__m256i*>(dst);
    auto* s = reinterpret_cast<const __m256i*>(src);
    size_t v = n / sizeof(__m256i), i = 0;
    for (; i + 4 <= v; i += 4) {
        __m256i a = _mm256_loadu_si256(s + i), b = _mm256_loadu_si256(s + i + 1);
        __m256i c = _mm256_loadu_si256(s + i + 2), e = _mm256_loadu_si256(s + i + 3);
        _mm256_stream_si256(d + i, a);
        _mm256_stream_si256(d + i + 1, b);
        _mm256_stream_si256(d + i + 2, c);
        _mm256_stream_si256(d + i + 3, e);
    }
    for (; i < v; ++i) _mm256_stream_si256(d + i, _mm256_loadu_si256(s + i));
}

// ------------------------------------------------------------------ push windows (BAR0)
struct Windows {
    uint8_t* base[NWIN] = {};   // window p's 2 MB in the BAR0 of the link that carries it
    uint64_t pos[NWIN] = {};    // next stream line of each window
    uint8_t* reg(int p) { return base[p] + WIN_REG; }
    void w64(int p, uint64_t o, uint64_t v) {   // register write: own sfence, so it leaves alone and in order
        *reinterpret_cast<volatile uint64_t*>(reg(p) + o) = v;
        _mm_sfence();
    }
    uint64_t r64(int p, uint64_t o) {           // register read after stores: mfence orders store -> load
        _mm_mfence();
        return *reinterpret_cast<volatile uint64_t*>(reg(p) + o);
    }
    void reset(int p) {   // soft reset of the stream state (only while no line is in flight), spilling off
        w64(p, R_SPILL_LOG, 0);
        w64(p, R_CTRL, 1);
        pos[p] = 0;
    }
    // push n bytes (multiple of 64) as the next lines of window p's stream; wraps at the 1 MB data ring
    void push(int p, const void* src, size_t n) {
        const uint8_t* s = static_cast<const uint8_t*>(src);
        size_t lines = n / 64;
        while (lines) {
            uint64_t slot = pos[p] % WIN_LINES;
            size_t run = std::min<size_t>(lines, WIN_LINES - slot);
            wc_copy(base[p] + slot * 64, s, run * 64);
            s += run * 64;
            pos[p] += run;
            lines -= run;
        }
    }
    std::string status(std::initializer_list<int> ps) {
        std::string r;
        for (int p : ps)
            r += " win" + std::to_string(p) + "{pushed=" + std::to_string(pos[p]) + " in=" +
                 std::to_string(r64(p, R_LINES_IN)) + " out=" + std::to_string(r64(p, R_LINES_OUT)) +
                 " err=" + std::to_string(r64(p, R_ERRORS)) + "}";
        return r;
    }
    bool check(std::initializer_list<int> ps) {   // no errors, every pushed line went to the kernel
        bool ok = true;
        for (int p : ps) {
            if (r64(p, R_ERRORS)) {
                std::cerr << "push window " << p << " reports errors\n";
                ok = false;
            }
            if (r64(p, R_LINES_OUT) != pos[p]) {
                std::cerr << "push window " << p << ": lines out " << r64(p, R_LINES_OUT) << " != lines pushed "
                          << pos[p] << "\n";
                ok = false;
            }
        }
        return ok;
    }
};

// ------------------------------------------------------------------ HLS kernel control (ap_ctrl_chain) over BAR2
struct Kernel {
    volatile uint8_t* b = nullptr;   // BAR2 + kernel offset
    void w32(uint64_t o, uint32_t v) { *reinterpret_cast<volatile uint32_t*>(b + o) = v; }
    uint32_t r32(uint64_t o) { return *reinterpret_cast<volatile uint32_t*>(b + o); }
    void w64(uint64_t o, uint64_t v) {
        w32(o, (uint32_t)v);
        w32(o + 4, (uint32_t)(v >> 32));
    }
    uint32_t ctrl() { return r32(0x00); }
    void start() { w32(0x00, AP_START); }
    void cont() { w32(0x00, AP_CONTINUE); }
    // poll ap_done (no clock reads in the fast path); false on timeout
    bool wait_done(double timeout_us) {
        clk::time_point first{};
        for (uint64_t t = 0; !(r32(0x00) & AP_DONE); t++) {
            if ((t & 0xFF) == 0xFF) {
                if (first == clk::time_point{}) first = clk::now();
                else if (us_between(first, clk::now()) > timeout_us) return false;
            }
        }
        return true;
    }
};

// poll a host-memory word written by the FPGA until it differs from the sentinel; false on timeout
static inline bool wait_result(const volatile uint32_t* p, double timeout_us) {
    clk::time_point first{};
    for (uint64_t t = 0; *p == SENTINEL; t++) {
        if ((t & 0xFFFF) == 0xFFFF) {
            if (first == clk::time_point{}) first = clk::now();
            else if (us_between(first, clk::now()) > timeout_us) return false;
        }
    }
    return true;
}

__attribute__((target("clflushopt"))) static void flush_range(const void* p, size_t n) {   // evict from all cache levels (cold-cache option)
    const uint8_t* c = static_cast<const uint8_t*>(p);
    for (size_t o = 0; o < n; o += 64) _mm_clflushopt(const_cast<uint8_t*>(c + o));
}

// ------------------------------------------------------------------ options shared by both versions
struct Opts {
    std::string bdf, bdf_b, outdir = "results";
    std::vector<size_t> sizes;     // bytes per buffer, multiples of 64
    int iters = 1000;              // warm calls per size (after the first one)
    size_t chunk = 4096;           // in1 / in2 interleave
    int cpu = -1;                  // -1: last CPU local to the card
    double gap_us = 0;             // idle time before every call (sleep): emulates calls that arrive "cold"
    bool flush = false;            // evict in1 / in2 / out from the caches before every call
    bool allow_non_wc = false;
};
static std::vector<size_t> parse_sizes(const std::string& s) {
    std::vector<size_t> v;
    std::stringstream ss(s);
    std::string tok;
    while (std::getline(ss, tok, ',')) {
        if (tok.empty()) continue;
        size_t mul = 1;
        char suf = (char)std::toupper((unsigned char)tok.back());
        if (suf == 'K' || suf == 'M') {
            mul = suf == 'K' ? 1024 : 1024 * 1024;
            tok.pop_back();
        }
        v.push_back(std::stoul(tok) * mul);
    }
    return v;
}
static const char* COMMON_USAGE =
    "  --bdf B            device / link A (default: found by ID, 9f30 or 9f48)\n"
    "  --bdf-b B          link B of the Gen4 x8 + x4 layout (default: found by ID, 9f44)\n"
    "  --sizes LIST       bytes per buffer, e.g. 64,4K,1M (multiples of 64)\n"
    "  -n N               warm calls per size after the first call (default 1000)\n"
    "  --chunk BYTES      in1 / in2 interleave (default 4096)\n"
    "  --cpu C            pin to CPU C (default: last CPU local to the card)\n"
    "  --gap-us U         sleep U us before every call (idle CPU / link: every call arrives cold)\n"
    "  --flush            clflush in1 / in2 / out before every call (cold caches)\n"
    "  -o DIR             CSV directory (default results)\n"
    "  --allow-non-wc     run even if BAR0 is not mapped write-combining (CSV gets _NOT_WC)\n";
// returns false if s is not a common option (the caller then handles it)
static bool parse_common(Opts& o, int& a, int argc, char** argv) {
    std::string s = argv[a];
    auto nxt = [&]() -> std::string {
        if (a + 1 >= argc) die("missing value for " + s);
        return argv[++a];
    };
    if (s == "--bdf") o.bdf = nxt();
    else if (s == "--bdf-b") o.bdf_b = nxt();
    else if (s == "--sizes") o.sizes = parse_sizes(nxt());
    else if (s == "-n" || s == "--iter") o.iters = std::stoi(nxt());
    else if (s == "--chunk") o.chunk = std::stoul(nxt());
    else if (s == "--cpu") o.cpu = std::stoi(nxt());
    else if (s == "--gap-us") o.gap_us = std::stod(nxt());
    else if (s == "--flush") o.flush = true;
    else if (s == "-o" || s == "--out") o.outdir = nxt();
    else if (s == "--allow-non-wc") o.allow_non_wc = true;
    else return false;
    return true;
}
static void check_opts(const Opts& o) {
    if (o.iters < 1) die("-n must be >= 1");
    if (o.chunk % 64 || o.chunk == 0 || o.chunk > 16384) die("--chunk must be a multiple of 64, at most 16 KB");
    for (size_t b : o.sizes) {
        if (b % 64) die("sizes must be multiples of 64 bytes (one 512-bit line)");
        if (b > MAX_BYTES) die("max 256 MiB per buffer");
    }
}

// ------------------------------------------------------------------ the card + host memory
struct Card {
    links::Links L;
    Windows win;
    uint8_t* bar2 = nullptr;
    bool is_wc = false;   // every BAR0 in use is write-combining
    int cpu = -1;
    // host memory: one 1 GB hugepage, physically contiguous
    uint8_t* H = nullptr;
    uint64_t hphys = 0;
    uint32_t *src1 = nullptr, *src2 = nullptr, *out = nullptr, *ref = nullptr;
    uint64_t out_axi = 0;   // kernel (AXI) address of out: S_AXI_B window + physical address
    Kernel kernel(uint64_t off) { return Kernel{bar2 + off}; }
};

static int pick_cpu(const std::string& bdf, int want) {
    int cpu = want;
    if (cpu < 0) {   // last CPU of the card's local_cpulist (e.g. "0-15,32-47" -> 47)
        std::string l = links::rd_file("/sys/bus/pci/devices/" + bdf + "/local_cpulist");
        size_t k = l.find_last_of(",-");
        std::string last = k == std::string::npos ? l : l.substr(k + 1);
        cpu = last.empty() ? sched_getcpu() : std::stoi(last);
    }
    cpu_set_t set;
    CPU_ZERO(&set);
    CPU_SET(cpu, &set);
    if (sched_setaffinity(0, sizeof(set), &set) != 0) die("cannot pin to CPU " + std::to_string(cpu));
    return cpu;
}

static Card open_card(const Opts& o) {
    Card c;
    c.L = links::open_links(o.bdf, o.bdf_b, o.allow_non_wc, std::cout);
    c.cpu = pick_cpu(c.L.a.bdf, o.cpu);
    std::cout << "numa " << links::rd_file("/sys/bus/pci/devices/" + c.L.a.bdf + "/numa_node") << "  host CPU " << c.cpu
              << "\n";
    for (int p = 0; p < NWIN; p++) c.win.base[p] = c.L.window_base(p);
    c.bar2 = c.L.bar2;
    c.is_wc = c.L.all_wc();

    void* hp = mmap(nullptr, HUGE, PROT_READ | PROT_WRITE,
                    MAP_PRIVATE | MAP_ANONYMOUS | MAP_HUGETLB | (30 << MAP_HUGE_SHIFT), -1, 0);
    if (hp == MAP_FAILED)
        die("1 GB hugepage: " + std::string(std::strerror(errno)) +
            " (echo 1 > /sys/kernel/mm/hugepages/hugepages-1048576kB/nr_hugepages, see bringup.sh)");
    std::memset(hp, 0, HUGE);   // touch every page before anything is timed
    mlock(hp, HUGE);
    c.H = static_cast<uint8_t*>(hp);
    c.hphys = phys_of(hp);
    if (phys_of(c.H + HUGE - 4096) != c.hphys + HUGE - 4096) die("hugepage not physically contiguous?");
    c.src1 = reinterpret_cast<uint32_t*>(c.H);
    c.src2 = reinterpret_cast<uint32_t*>(c.H + (256u << 20));
    c.out = reinterpret_cast<uint32_t*>(c.H + (512u << 20));
    c.ref = reinterpret_cast<uint32_t*>(c.H + (768u << 20));
    c.out_axi = HOSTB + c.hphys + (512u << 20);
    size_t maxb = 0;
    for (size_t b : o.sizes) maxb = std::max(maxb, b);
    for (size_t i = 0; i < maxb / 4; ++i) {
        c.src1[i] = (uint32_t)i;
        c.src2[i] = (uint32_t)(3 * i + 7);
        c.ref[i] = c.src1[i] + c.src2[i];
    }
    std::cout << "host buffers: 1 GB hugepage @ phys 0x" << std::hex << c.hphys << std::dec << "\n";
    return c;
}

// untimed preparation before every call: out = sentinel, optional cache flush / idle gap, then all stores done
static void prepare_call(Card& c, const Opts& o, size_t bytes) {
    std::fill(c.out, c.out + std::max<size_t>(bytes / 4, 1), SENTINEL);
    if (o.flush) {
        flush_range(c.src1, bytes);
        flush_range(c.src2, bytes);
        flush_range(c.out, std::max<size_t>(bytes, 64));
    }
    _mm_mfence();
    if (o.gap_us > 0) {
        timespec ts{(time_t)(o.gap_us / 1e6), (long)(std::fmod(o.gap_us, 1e6) * 1e3)};
        nanosleep(&ts, nullptr);
    }
}
// Check out == in1 + in2 after the last word was seen. OK; LATE = some words arrived only after the last word
// (the FPGA's writes reached host memory out of order, e.g. PCIe relaxed ordering: the "result" time of that
// call is then optimistic); BAD = still wrong 100 us later.
enum class Check { OK, LATE, BAD };
static Check check_result(const Card& c, size_t bytes, size_t* bad) {
    if (std::memcmp(c.out, c.ref, bytes) == 0) return Check::OK;
    clk::time_point t = clk::now();
    while (us_between(t, clk::now()) < 100) {
        _mm_mfence();
        if (std::memcmp(c.out, c.ref, bytes) == 0) return Check::LATE;
    }
    for (size_t i = 0; i < bytes / 4; i++)
        if (c.out[i] != c.ref[i]) {
            *bad = i;
            break;
        }
    return Check::BAD;
}
struct Checker {   // per program: counts LATE / BAD calls
    long late = 0, bad = 0;
    void operator()(const Card& c, size_t bytes, int call) {
        size_t i = 0;
        Check r = check_result(c, bytes, &i);
        if (r == Check::LATE && late++ < 5)
            std::cerr << "note: size " << bytes << " B call " << call << ": output words landed after the last word\n";
        if (r == Check::BAD && bad++ < 5)
            std::cerr << "Mismatch: size " << bytes << " B call " << call << " word " << i << " got 0x" << std::hex
                      << c.out[i] << " expected 0x" << c.ref[i] << std::dec << "\n";
    }
    bool summary(long calls) {
        std::cout << "result check: " << calls << " calls, " << bad << " wrong, " << late
                  << " with words landing after the last word" << (late ? " (their 'result' time is optimistic)" : "")
                  << "\n";
        return bad == 0;
    }
};

// ------------------------------------------------------------------ statistics / report
struct Series {   // one metric of one size: the first call and the warm calls after it
    std::string metric;
    double first = NAN;
    std::vector<double> warm;
    Series(const char* m) : metric(m) {}
};
struct Summary {
    double min, median, mean, p99, max;
};
static Summary summarize(std::vector<double> v) {
    if (v.empty()) return {NAN, NAN, NAN, NAN, NAN};
    std::sort(v.begin(), v.end());
    double sum = 0;
    for (double x : v) sum += x;
    size_t n = v.size();
    double med = (n % 2) ? v[n / 2] : 0.5 * (v[n / 2 - 1] + v[n / 2]);
    size_t k99 = (size_t)std::ceil(0.99 * n);
    return {v.front(), med, sum / n, v[std::max<size_t>(k99, 1) - 1], v.back()};
}
static std::string size_label(size_t b) {
    if (b >= (1u << 20) && b % (1u << 20) == 0) return std::to_string(b >> 20) + " MiB";
    if (b >= 1024 && b % 1024 == 0) return std::to_string(b >> 10) + " KiB";
    return std::to_string(b) + " B";
}
static void print_header() {
    std::cout << std::setw(9) << "buf size" << "  " << std::left << std::setw(10) << "metric" << std::right
              << std::setw(11) << "first" << std::setw(10) << "min" << std::setw(10) << "median" << std::setw(10)
              << "mean" << std::setw(10) << "p99" << std::setw(11) << "max" << std::setw(12) << "first-med"
              << "   (us; first = 1st call of the size, the rest over the warm calls)\n";
}
static void report(std::ostream& csv, const std::string& version, const std::string& variant, size_t bytes,
                   const std::vector<Series>& ss) {
    std::cout << std::fixed << std::setprecision(2);
    for (const Series& s : ss) {
        Summary m = summarize(s.warm);
        std::cout << std::setw(9) << size_label(bytes) << "  " << std::left << std::setw(10) << s.metric
                  << std::right << std::setw(11) << s.first << std::setw(10) << m.min << std::setw(10) << m.median
                  << std::setw(10) << m.mean << std::setw(10) << m.p99 << std::setw(11) << m.max << std::setw(12)
                  << s.first - m.median << "\n";
        csv << std::fixed << std::setprecision(3) << version << "," << variant << "," << bytes << "," << s.metric
            << "," << s.warm.size() << "," << s.first << "," << m.min << "," << m.median << "," << m.mean << ","
            << m.p99 << "," << m.max << "\n";
    }
}
static const char* CSV_HEADER = "version,variant,bytes_per_buffer,metric,n_warm,first_us,min_us,median_us,mean_us,p99_us,max_us\n";
static std::string variant_tag(const Opts& o, const std::string& extra) {
    std::string v = extra;
    if (o.flush) v += (v.empty() ? "" : "+") + std::string("flush");
    if (o.gap_us > 0) v += (v.empty() ? "" : "+") + std::string("gap") + std::to_string((long)o.gap_us) + "us";
    return v.empty() ? "default" : v;
}

}  // namespace oh
