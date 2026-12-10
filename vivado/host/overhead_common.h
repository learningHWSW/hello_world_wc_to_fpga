// Shared host code of start-overhead v1 / v2: BAR + window access, host memory, options, timing, CSV.
#pragma once
#include <algorithm>
#include <cerrno>
#include <chrono>
#include <cmath>
#include <csignal>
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
#include <sys/wait.h>
#include <unistd.h>
#include <vector>

#include "pcie_links.h"   // link layout: Gen3 x16, or Gen4 x8 (link A) + Gen4 x4 (link B)

#ifndef MAP_HUGE_SHIFT
#define MAP_HUGE_SHIFT 26
#endif

namespace oh {

using clk = std::chrono::steady_clock;

static const uint64_t HOSTB = 0x0000100000000000ull;   // S_AXI_B window base (bd: HOSTB)
static const uint64_t K_PUSH = 0x30000;                 // vadd_push control in BAR2 (vadd_none has no registers)
static const uint64_t K_PULL = 0x20000;                 // vadd_pull (v3) control in BAR2 (overhead bitstream)
static const size_t HUGE = 1ull << 30;
static const int NWIN = 8;                              // hub windows (0/1 = vadd_push, 2/3 = vadd_none)
static const uint64_t WIN_LINES = 16384, WIN_REG = 0x101000;   // window p's base: links::Links::window_base
static const uint64_t R_CTRL = 0x00, R_SPILL_LOG = 0x10, R_LINES_IN = 0x40, R_LINES_OUT = 0x48, R_ERRORS = 0x60;
static const uint32_t SENTINEL = 0xDEADBEEFu;           // never a result: in1 + in2 = 4 i + 7 for i < 2^26
static const uint32_t AP_START = 0x1, AP_DONE = 0x2, AP_IDLE = 0x4, AP_CONTINUE = 0x10;
static const double TIMEOUT_US = 5e6;                   // no result / ap_done after 5 s: give up

[[noreturn]] static void die(const std::string& m) {
    std::cerr << "ERROR: " << m << "\n";
    std::exit(2);
}
inline double us_between(clk::time_point a, clk::time_point b) {
    return std::chrono::duration<double, std::micro>(b - a).count();
}
inline void sleep_us(double us) {
    if (us <= 0) return;
    timespec ts{(time_t)(us / 1e6), (long)(std::fmod(us, 1e6) * 1e3)};
    nanosleep(&ts, nullptr);
}

// SIGINT / SIGTERM only set this flag: the call in flight finishes, then the program stops the kernel cleanly
inline volatile std::sig_atomic_t g_stop = 0;
inline void stop_on_signals() {
    auto on_signal = [](int) { g_stop = 1; };
    std::signal(SIGINT, on_signal);
    std::signal(SIGTERM, on_signal);
}

// ------------------------------------------------------------------ host memory
inline uint64_t phys_of(void* va) {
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
inline bool wait_result(const volatile uint32_t* p, double timeout_us) {
    clk::time_point first{};
    for (uint64_t t = 0; *p == SENTINEL; t++) {
        if ((t & 0xFFFF) == 0xFFFF) {
            if (first == clk::time_point{}) first = clk::now();
            else if (us_between(first, clk::now()) > timeout_us) return false;
        }
    }
    return true;
}

// ------------------------------------------------------------------ fixed settings (no command-line options)
static const size_t KiB = 1024, MiB = 1024 * 1024;
// bytes per input buffer (in1, in2 each): the tables show in1 + in2, 128 B .. 2 MiB
inline const std::vector<size_t> SIZES = {64, 256, 1 * KiB, 2 * KiB, 4 * KiB, 16 * KiB, 64 * KiB, 256 * KiB, 1 * MiB};
static const int ITERS = 1000;               // warm calls per size, after the first call
static const size_t CHUNK = 4096;            // in1 / in2 interleave
static const std::string OUTDIR = "results";
inline void no_args(int argc, char** argv) {
    if (argc > 1) die(std::string(argv[0]) + " takes no arguments (settings are fixed in the source)");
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
    uint8_t* in1h = nullptr;   // v2: its header line, then in1 (the same data as src1); page-aligned
    uint64_t out_axi = 0;   // kernel (AXI) address of out: S_AXI_B window + physical address
    uint64_t axi(const void* p) const { return HOSTB + hphys + (uint64_t)(static_cast<const uint8_t*>(p) - H); }   // any host buffer
    Kernel kernel(uint64_t off) { return Kernel{bar2 + off}; }
};

inline int pick_cpu(const std::string& bdf) {   // last CPU of the card's local_cpulist (e.g. "0-15,32-47" -> 47)
    std::string l = links::rd_file("/sys/bus/pci/devices/" + bdf + "/local_cpulist");
    size_t k = l.find_last_of(",-");
    std::string last = k == std::string::npos ? l : l.substr(k + 1);
    int cpu = last.empty() ? sched_getcpu() : std::stoi(last);
    cpu_set_t set;
    CPU_ZERO(&set);
    CPU_SET(cpu, &set);
    if (sched_setaffinity(0, sizeof(set), &set) != 0) die("cannot pin to CPU " + std::to_string(cpu));
    return cpu;
}

inline Card open_card(size_t max_bytes) {   // max_bytes: largest buffer to fill with test data
    Card c;
    c.L = links::open_links("", "", false, std::cout);
    c.cpu = pick_cpu(c.L.a.bdf);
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
    c.in1h = c.H + (128u << 20);   // in src1's 256 MB, far past its data (1 MiB at most)
    c.out_axi = HOSTB + c.hphys + (512u << 20);
    uint32_t* in1h_data = reinterpret_cast<uint32_t*>(c.in1h + 64);
    for (size_t i = 0; i < max_bytes / 4; ++i) {
        c.src1[i] = (uint32_t)i;
        c.src2[i] = (uint32_t)(3 * i + 7);
        c.ref[i] = c.src1[i] + c.src2[i];
        in1h_data[i] = c.src1[i];
    }
    std::cout << "host buffers: 1 GB hugepage @ phys 0x" << std::hex << c.hphys << std::dec << "\n";
    return c;
}

// push windows of the loaded bitstream, as bringup.sh published them. Never probe the card for this: a window the
// bitstream does not have never answers, and one access to it wedges every BAR0 access until a reload.
inline std::vector<int> loaded_windows() {
    std::ifstream f("/run/wcbw_windows");
    if (!f) die("/run/wcbw_windows missing: unknown which bitstream is loaded (make program / make program-overhead)");
    std::vector<int> v;
    for (int p; f >> p;) v.push_back(p);
    return v;
}
// kernels of the loaded bitstream (bringup.sh publishes build/bitstreams/<bit>.kernels): never touch a missing one,
// its BAR2 slot has nothing behind it
inline void require_kernel(const std::string& name) {
    std::ifstream f("/run/wcbw_kernels");
    if (!f) die("/run/wcbw_kernels missing: the loaded bitstream predates the kernel list, so it has no " + name +
                " (make all-overhead, then make program-overhead)");
    for (std::string k; f >> k;)
        if (k == name) return;
    die(name + " is not in the loaded bitstream (make all-overhead, then make program-overhead)");
}
inline void require_windows(Card&, std::initializer_list<int> ps, const char* kernel) {
    std::vector<int> have = loaded_windows();
    for (int p : ps)
        if (std::find(have.begin(), have.end(), p) == have.end())
            die("push window " + std::to_string(p) + " is not in the loaded bitstream, so it has no " + kernel +
                " (make all-overhead, then make program-overhead)");
}
// untimed preparation before every call: out = sentinel, then all stores done
inline void prepare_call(Card& c, size_t bytes) {
    std::fill(c.out, c.out + std::max<size_t>(bytes / 4, 1), SENTINEL);
    _mm_mfence();
}
// timed: push in1 / in2 into windows w1 / w2, interleaved in CHUNK pieces (v1 and v2 take them in lockstep)
inline void push_inputs(Card& c, int w1, int w2, size_t bytes) {
    for (size_t off = 0; off < bytes; off += CHUNK) {
        size_t n = std::min(CHUNK, bytes - off);
        c.win.push(w1, reinterpret_cast<const uint8_t*>(c.src1) + off, n);
        c.win.push(w2, reinterpret_cast<const uint8_t*>(c.src2) + off, n);
    }
    _mm_sfence();
}
// v2 (vadd_none): its header line {size in words, out} sits right in front of in1 in host memory (c.in1h), and
// header + in1 go out as one stream, so every line has the same offset in its source page as in its window page, as
// in v1. A header pushed on its own would put each in1 line 64 B further into its window page than into its source
// page; wc_copy's reads then look like the writes still queued in the CPU (the CPU compares only the offset within
// a 4 KiB page: "4K aliasing") and it waits for each slow BAR write: ~1.2 instead of ~5.9 GB/s (push_probe).
inline void v2_header(Card& c, size_t bytes) {   // untimed
    uint32_t* h = reinterpret_cast<uint32_t*>(c.in1h);
    std::memset(h, 0, 64);
    h[0] = (uint32_t)(bytes / 4);                // src_push/vadd_none.cpp: bits 31:0 size (words)
    h[2] = (uint32_t)c.out_axi;                  // bits 127:64 out
    h[3] = (uint32_t)(c.out_axi >> 32);
    _mm_mfence();
}
// timed: header + in1 into w1, in2 into w2, interleaved in CHUNK pieces as push_inputs
inline void push_inputs_v2(Card& c, int w1, int w2, size_t bytes) {
    for (size_t off = 0; off < bytes + 64; off += CHUNK) {
        c.win.push(w1, c.in1h + off, std::min(CHUNK, bytes + 64 - off));
        if (off < bytes)
            c.win.push(w2, reinterpret_cast<const uint8_t*>(c.src2) + off, std::min(CHUNK, bytes - off));
    }
    _mm_sfence();
}
// Check out == in1 + in2: OK, LATE (words landed after the last one: "result" time optimistic) or BAD.
enum class Check { OK, LATE, BAD };
inline Check check_result(const Card& c, size_t bytes, size_t* bad) {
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
// store call it's values, one per series (call 0 = the first call of the size, the rest = warm calls)
inline void record(std::vector<Series>& ss, int it, std::initializer_list<double> v) {
    auto s = ss.begin();
    for (double x : v) {
        if (it == 0) s->first = x;
        else s->warm.push_back(x);
        ++s;
    }
}
struct Summary {
    double min, median, mean, p99, max;
};
inline Summary summarize(std::vector<double> v) {
    if (v.empty()) return {NAN, NAN, NAN, NAN, NAN};
    std::sort(v.begin(), v.end());
    double sum = 0;
    for (double x : v) sum += x;
    size_t n = v.size();
    double med = (n % 2) ? v[n / 2] : 0.5 * (v[n / 2 - 1] + v[n / 2]);
    size_t k99 = (size_t)std::ceil(0.99 * n);
    return {v.front(), med, sum / n, v[std::max<size_t>(k99, 1) - 1], v.back()};
}
inline std::string size_label(size_t b) {
    if (b >= (1u << 20) && b % (1u << 20) == 0) return std::to_string(b >> 20) + " MiB";
    if (b >= 1024 && b % 1024 == 0) return std::to_string(b >> 10) + " KiB";
    return std::to_string(b) + " B";
}
inline void print_header() {
    std::cout << std::setw(10) << "input size" << "  " << std::left << std::setw(10) << "metric" << std::right
              << std::setw(11) << "first" << std::setw(10) << "min" << std::setw(10) << "median" << std::setw(10)
              << "mean" << std::setw(10) << "p99" << std::setw(11) << "max" << std::setw(12) << "first-med"
              << "   (us; first = 1st call of the size, the rest over the warm calls)\n";
}
inline void report(std::ostream& csv, const std::string& version, const std::string& variant, size_t bytes,
                   const std::vector<Series>& ss) {
    std::cout << std::fixed << std::setprecision(2);
    for (const Series& s : ss) {
        Summary m = summarize(s.warm);
        std::cout << std::setw(10) << size_label(bytes) << "  " << std::left << std::setw(10) << s.metric
                  << std::right << std::setw(11) << s.first << std::setw(10) << m.min << std::setw(10) << m.median
                  << std::setw(10) << m.mean << std::setw(10) << m.p99 << std::setw(11) << m.max << std::setw(12)
                  << s.first - m.median << "\n";
        csv << std::fixed << std::setprecision(3) << version << "," << variant << "," << bytes << "," << s.metric
            << "," << s.warm.size() << "," << s.first << "," << m.min << "," << m.median << "," << m.mean << ","
            << m.p99 << "," << m.max << "\n";
    }
}
static const char* CSV_HEADER = "version,variant,bytes_per_buffer,metric,n_warm,first_us,min_us,median_us,mean_us,p99_us,max_us\n";

// ------------------------------------------------------------------ CSV file + end of a run
struct Csv {
    std::string path;
    std::ofstream f;
    Csv(const Card& c, const std::string& name)   // e.g. results/start_overhead_v1_gen4x8x4.csv
        : path(OUTDIR + "/" + name + c.L.suffix() + (c.is_wc ? "" : "_NOT_WC") + ".csv") {
        if (mkdir(OUTDIR.c_str(), 0755) != 0 && errno != EEXIST) die("cannot create output directory " + OUTDIR);
        f.open(path);
        if (!f) die("cannot write " + path);
        f << CSV_HEADER;
    }
};
// ------------------------------------------------------------------ v2: a job left half-done by a killed run
// vadd_none (v2) has no registers and no reset the host can reach. A process that dies after a header but before
// its job ends leaves the kernel waiting for the rest; the next header would then be taken as data, and that old job's
// results written to the old job's address, in a hugepage the dead process no longer owns. So a marker in /run is
// set while a job is in flight; while it is there, nothing is sent. Loading a bitstream (bringup.sh) resets the
// kernel and removes the marker.
static const char* V2_BUSY = "/run/wcbw_v2_busy";
inline void v2_require_idle() {   // before anything touches the card
    if (access(V2_BUSY, F_OK) == 0)
        die(std::string(V2_BUSY) + " is set: an earlier run stopped in the middle of a vadd_none job, so the kernel may "
            "still wait for its data (ap_ctrl_none: no reset from the host). Reload: make program-overhead");
}
inline void v2_begin() {          // untimed, right before the header
    int fd = open(V2_BUSY, O_CREAT | O_WRONLY | O_TRUNC, 0644);
    if (fd < 0) die("cannot create " + std::string(V2_BUSY));
    close(fd);
}
inline void v2_end() { unlink(V2_BUSY); }   // the job's last result is in: the kernel waits for the next header

// ------------------------------------------------------------------ cold runs (start-overhead v1 / v2)
// Only the first call of a process is cold, so each measured call runs in a fresh process: the program runs itself
// again with "--cold-child <bytes>", once per size, and collects the results.

// -2 in the parent (no arguments), else the child's argument
inline long cold_role(int argc, char** argv) {
    if (argc == 1) return -2;
    if (argc == 3 && std::string(argv[1]) == "--cold-child") return std::stol(argv[2]);
    die(std::string(argv[0]) + " takes no arguments (settings are fixed in the source)");
}
// child: hand the CSV name suffix and this run's metrics to the parent (fd 3)
inline void send_cold(const Card& c, std::initializer_list<double> v) {
    std::string sfx = c.L.suffix() + (c.is_wc ? "" : "_NOT_WC");
    dprintf(3, "%s", sfx.empty() ? "-" : sfx.c_str());
    for (double x : v) dprintf(3, " %.4f", x);
    dprintf(3, "\n");
}
struct ColdResult {
    std::string suffix;
    std::vector<double> v;
};
// parent: run this program as a fresh child process (stdout silenced, stderr kept); die if it fails
inline ColdResult run_child(char** argv, long arg) {
    std::cout.flush();   // the child's messages come after ours
    int fd[2];
    if (pipe(fd) != 0) die("pipe");
    pid_t pid = fork();
    if (pid < 0) die("fork");
    if (pid == 0) {
        dup2(fd[1], 3);
        int null = open("/dev/null", O_WRONLY);
        dup2(null, 1);
        execl("/proc/self/exe", argv[0], "--cold-child", std::to_string(arg).c_str(), (char*)nullptr);
        _exit(127);
    }
    close(fd[1]);
    std::string out;
    char buf[512];
    for (ssize_t n; (n = read(fd[0], buf, sizeof buf)) > 0;) out.append(buf, n);
    close(fd[0]);
    int st = 0;
    waitpid(pid, &st, 0);
    if (!WIFEXITED(st) || WEXITSTATUS(st) != 0 || out.empty())
        die("cold run (" + size_label(arg) + ") failed, see the message above");
    std::istringstream is(out);
    ColdResult r;
    is >> r.suffix;
    if (r.suffix == "-") r.suffix.clear();
    for (double x; is >> x;) r.v.push_back(x);
    return r;
}
// parent: one cold call per size -> results/start_overhead_cold_<version>.csv (one row per size, one column per
// metric).
inline int run_cold(char** argv, const char* version, const std::vector<const char*>& metrics) {
    stop_on_signals();   // Ctrl-C: the running child finishes its call, then the parent stops
    std::cout << std::fixed << std::setprecision(2);
    std::cout << "==== start-overhead " << version << ": one cold call per size (first call of a fresh process), us ====\n";
    std::ofstream csv;
    std::string path;
    std::cout << std::setw(10) << "input size";   // in1 + in2: twice the bytes per buffer
    for (const char* m : metrics) std::cout << std::setw(10) << m;
    std::cout << "\n";
    for (size_t bytes : SIZES) {
        if (g_stop) {
            std::cout << "interrupted\n";
            return 1;
        }
        ColdResult res = run_child(argv, (long)bytes);
        if (res.v.size() != metrics.size()) die("cold run: expected " + std::to_string(metrics.size()) + " values");
        if (!csv.is_open()) {
            if (mkdir(OUTDIR.c_str(), 0755) != 0 && errno != EEXIST) die("cannot create " + OUTDIR);
            path = OUTDIR + "/start_overhead_cold_" + version + res.suffix + ".csv";
            csv.open(path);
            if (!csv) die("cannot write " + path);
            csv << "version,bytes_per_buffer";
            for (const char* m : metrics) csv << "," << m << "_us";
            csv << "\n";
        }
        std::cout << std::setw(10) << size_label(2 * bytes);
        csv << std::fixed << std::setprecision(3) << version << "," << bytes;
        for (double x : res.v) {
            std::cout << std::setw(10) << x;
            csv << "," << x;
        }
        std::cout << "\n";
        csv << "\n";
    }
    csv.flush();
    if (!csv) die("writing " + path + " failed");
    std::cout << "Results written to " << path << "\nTEST PASSED (every call's output checked)\n";
    return 0;
}

}  // namespace oh
