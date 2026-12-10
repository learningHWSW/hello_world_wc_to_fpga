// push_probe: where v2's push rate goes (make push-probe; sudo; overhead bitstream: vadd_push + vadd_none).
// The same in1 / in2 bytes are pushed in different ways and each push is timed on the CPU (first store .. sfence
// returned), as start_overhead_v1 / v2 time theirs. Changing one thing per row shows which one makes the push slow.
// Before each timed push the earlier writes (window resets, registers) are flushed to the card with a register read,
// so they do not count against it.
//
// Table 1: what the slow part is
//   discard mode: the windows count and drop the lines. Only CPU -> PCIe -> XDMA -> hub -> window; no kernel.
//     A  windows 0/1, v1's layout (in1 / in2 in 64-line pieces, alternating; every piece starts 4 KiB-aligned)
//     B  windows 2/3, v1's layout
//     C  windows 0/1, v2's layout (one header line first: in1's pieces then start one line past a 4 KiB boundary)
//     D  windows 2/3, v2's layout
//   normal mode: the kernels take the lines and write the results to host memory while the push goes on.
//     E  v1 call: registers + ap_start, then the push timed (start_overhead_v1)
//     F  v2 call: header + push timed (start_overhead_v2)
//     G  v2 call: header pushed and taken by the kernel first, then only the data timed
//     H  v1 call: push timed with the kernel not started (lines wait in the windows), ap_start after it
//     I  v2 call: all of in2 first (it waits: no job yet), then header + in1; each part timed
//     J  v1 call: ap_start, all of in2 first, then in1; each part timed (as I)
//     K  v2 call, realigned: the header and in1's first 63 lines form in1's first 64-line piece, so every later
//        piece starts 4 KiB-aligned again (the kernel sees the same streams)
//   H, I, J leave lines waiting in a window, so they run only up to WAIT_MAX lines per input (window FIFO: 512).
// Table 2: which alignment matters (discard mode, windows 0/1): in1 moved by k filler lines, written before it as
//   the header is; both inputs moved; the realigned layout of K.
// Table 3: is it the CPU's write sequence? v1's layout (no header, nothing moved) with only in1's first piece written
//   in two parts: s lines, then the rest (same addresses, same order as A); with an sfence between; with the first
//   line written by plain stores instead of non-temporal ones. Then the fix candidate: the header placed in front of
//   in1 in host memory, so in1's first piece (header + 63 lines) is one copy like any other piece; discard mode and
//   as a v2 call (checked).
// Table 4: is one CPU core the limit? 1, 2 or 4 threads push at the same time, each pinned to its own physical core
//   and writing its own window (0-3, discard mode); also 2 cores on different L3s (CCDs) and 2 threads sharing one
//   core (SMT siblings share the core's write-combining buffers). Total GB/s = all bytes / (last end - first start).
//   The coordinating thread keeps its own core. Gen3 x16 with 64 B writes tops out near 11 GB/s.
// Each cell: GB/s = bytes the CPU wrote / push time; median of the repeats, the first push in parentheses.
// Every normal-mode result is checked.
#include <atomic>
#include <functional>
#include <thread>

#include "overhead_common.h"

using namespace oh;

static const std::vector<size_t> LINES = {32, 256, 1024};   // per input: 4 KiB, 32 KiB, 128 KiB of input
static const size_t WAIT_MAX = 256;
static const int REPS = 9;
static const uint64_t PUSH_OUT = 0x10, PUSH_SIZE = 0x1c;     // xvadd_push_hw.h

static double gbs(size_t bytes, double us) { return bytes / (us * 1e3); }
static uint64_t lines_out(Card& c, int p) { return c.win.r64(p, R_LINES_OUT) & ((1ull << 48) - 1); }
static uint64_t lines_in(Card& c, int p) { return c.win.r64(p, R_LINES_IN) & ((1ull << 48) - 1); }
// a read cannot pass the posted writes before it: once it returns, they have left the CPU and crossed the link
static void settle(Card& c, int p) { (void)c.win.r64(p, R_LINES_IN); }
static void wait_until(const char* what, Card& c, int p, const std::function<bool()>& done) {
    clk::time_point w0 = clk::now();
    while (!done())
        if (us_between(w0, clk::now()) > TIMEOUT_US) die(std::string(what) + ": timeout;" + c.win.status({p}));
}
static void header(Card& c, int p, size_t lines, uint64_t out) {   // vadd_none job header {size in words, out}
    alignas(64) uint32_t h[16] = {};
    h[0] = (uint32_t)(lines * 16);
    h[2] = (uint32_t)out;
    h[3] = (uint32_t)(out >> 32);
    c.win.push(p, h, 64);
}
static void check_call(Card& c, size_t bytes, std::initializer_list<int> ws, const char* what) {
    size_t bad = 0;
    if (check_result(c, bytes, &bad) == Check::BAD)
        die(std::string(what) + ": wrong result at word " + std::to_string(bad));
    if (!c.win.check(ws)) die(std::string(what) + ": window check failed");
}

// v2's layout realigned: header + in1's first 63 lines are in1's first 64-line piece (slots 0..63), so every later
// in1 piece starts at a multiple of 64 slots, as in v1. in2's pieces are unchanged.
static void push_realigned(Card& c, int w1, int w2, size_t bytes, size_t lines, uint64_t out) {
    const uint8_t* s1 = reinterpret_cast<const uint8_t*>(c.src1);
    const uint8_t* s2 = reinterpret_cast<const uint8_t*>(c.src2);
    header(c, w1, lines, out);
    size_t o1 = std::min(bytes, CHUNK - 64), o2 = 0;
    c.win.push(w1, s1, o1);
    while (o1 < bytes || o2 < bytes) {
        size_t n2 = std::min(CHUNK, bytes - o2);
        if (n2) c.win.push(w2, s2 + o2, n2);
        o2 += n2;
        size_t n1 = std::min(CHUNK, bytes - o1);
        if (n1) c.win.push(w1, s1 + o1, n1);
        o1 += n1;
    }
    _mm_sfence();
}

// plain (not non-temporal) 32 B stores; on a write-combining mapping they combine all the same
__attribute__((target("avx2"))) static void plain_copy(void* dst, const void* src, size_t n) {
    auto* d = reinterpret_cast<__m256i*>(dst);
    auto* s = reinterpret_cast<const __m256i*>(src);
    for (size_t i = 0; i < n / 32; i++) _mm256_store_si256(d + i, _mm256_loadu_si256(s + i));
}
// v1's layout, but in1's first piece written in two parts: s lines, then the rest of the piece.
// how: 0 = both non-temporal, 1 = sfence between the parts, 2 = first part with plain stores
static void push_split(Card& c, int w1, int w2, size_t bytes, size_t s, int how) {
    const uint8_t* s1 = reinterpret_cast<const uint8_t*>(c.src1);
    const uint8_t* s2 = reinterpret_cast<const uint8_t*>(c.src2);
    size_t n0 = std::min(CHUNK, bytes), a = std::min(n0, s * 64);
    if (how == 2) {
        plain_copy(c.win.base[w1] + (c.win.pos[w1] % WIN_LINES) * 64, s1, a);
        c.win.pos[w1] += a / 64;
    } else {
        c.win.push(w1, s1, a);
    }
    if (how == 1) _mm_sfence();
    if (n0 > a) c.win.push(w1, s1 + a, n0 - a);
    c.win.push(w2, s2, n0);
    for (size_t off = n0; off < bytes; off += CHUNK) {
        size_t n = std::min(CHUNK, bytes - off);
        c.win.push(w1, s1 + off, n);
        c.win.push(w2, s2 + off, n);
    }
    _mm_sfence();
}
// staging buffer for "header in front of in1": an unused part of the hugepage (ref uses only its first MBs)
static uint8_t* staging(Card& c) { return c.H + (896u << 20); }
static void stage(Card& c, size_t bytes, size_t lines, uint64_t out) {   // untimed: header + in1, contiguous
    uint32_t* h = reinterpret_cast<uint32_t*>(staging(c));
    std::memset(h, 0, 64);
    h[0] = (uint32_t)(lines * 16);
    h[2] = (uint32_t)out;
    h[3] = (uint32_t)(out >> 32);
    std::memcpy(staging(c) + 64, c.src1, bytes);
    _mm_mfence();
}
// v2 with the header in front of in1 in host memory: in1' = header + in1 goes in 64-line pieces, one copy each
static void push_staged(Card& c, int w1, int w2, size_t bytes) {
    const uint8_t* s1 = staging(c);
    const uint8_t* s2 = reinterpret_cast<const uint8_t*>(c.src2);
    for (size_t off = 0; off < bytes + 64; off += CHUNK) {
        c.win.push(w1, s1 + off, std::min(CHUNK, bytes + 64 - off));
        if (off < bytes) c.win.push(w2, s2 + off, std::min(CHUNK, bytes - off));
    }
    _mm_sfence();
}

// ---- Table 4: several cores pushing at once, one window each, discard mode
static std::vector<int> cpu_list(const std::string& path) {   // "0-3,16-19" -> 0 1 2 3 16 17 18 19
    std::vector<int> v;
    std::stringstream ss(links::rd_file(path));
    for (std::string part; std::getline(ss, part, ',');) {
        if (part.empty()) continue;
        size_t d = part.find('-');
        int a = std::stoi(part.substr(0, d)), b = d == std::string::npos ? a : std::stoi(part.substr(d + 1));
        for (int i = a; i <= b; i++) v.push_back(i);
    }
    return v;
}
static std::string cpu_dir(int cpu) { return "/sys/devices/system/cpu/cpu" + std::to_string(cpu); }
static std::vector<int> siblings(int cpu) { return cpu_list(cpu_dir(cpu) + "/topology/thread_siblings_list"); }
static int l3_of(int cpu) {
    auto v = cpu_list(cpu_dir(cpu) + "/cache/index3/shared_cpu_list");
    return v.empty() ? -1 : v[0];
}
struct CpuPlan {
    std::vector<int> same_l3;   // one CPU per physical core sharing `me`'s L3, `me`'s core left out
    int other_l3 = -1;          // a CPU on another L3
    std::vector<int> smt;       // both siblings of one core (not `me`'s)
};
static CpuPlan plan_cpus(int me) {
    CpuPlan p;
    std::vector<int> mine = siblings(me), seen;
    for (int cpu : cpu_list("/sys/devices/system/cpu/online")) {
        std::vector<int> sib = siblings(cpu);
        if (sib.empty() || sib == mine || std::find(seen.begin(), seen.end(), sib[0]) != seen.end()) continue;
        seen.push_back(sib[0]);
        if (l3_of(cpu) == l3_of(me)) {
            p.same_l3.push_back(cpu);
            if (p.smt.empty() && sib.size() >= 2) p.smt = {sib[0], sib[1]};
        } else if (p.other_l3 < 0) {
            p.other_l3 = cpu;
        }
    }
    return p;
}
// thread t pushes `bytes` from its own source into window t; returns the total GB/s
static double multi(Card& c, const std::vector<int>& cpus, size_t bytes) {
    const size_t T = cpus.size();
    for (size_t t = 0; t < T; t++) {
        c.win.reset((int)t);
        c.win.w64((int)t, R_CTRL, 2);
    }
    settle(c, 0);
    std::atomic<int> ready{0};
    std::atomic<bool> go{false};
    std::vector<clk::time_point> t0(T), t1(T);
    std::vector<std::thread> th;
    for (size_t t = 0; t < T; t++)
        th.emplace_back([&, t] {
            cpu_set_t set;
            CPU_ZERO(&set);
            CPU_SET(cpus[t], &set);
            if (sched_setaffinity(0, sizeof(set), &set) != 0) die("cannot pin a push thread to CPU " + std::to_string(cpus[t]));
            const uint8_t* src = reinterpret_cast<const uint8_t*>(c.src1) + t * (16u << 20);   // page-aligned, own
            ready++;
            while (!go.load(std::memory_order_acquire)) _mm_pause();
            t0[t] = clk::now();
            c.win.push((int)t, src, bytes);
            _mm_sfence();
            t1[t] = clk::now();
        });
    while (ready.load() < (int)T) _mm_pause();
    go.store(true, std::memory_order_release);
    for (auto& x : th) x.join();
    double us = us_between(*std::min_element(t0.begin(), t0.end()), *std::max_element(t1.begin(), t1.end()));
    for (size_t t = 0; t < T; t++)
        wait_until("threads", c, (int)t, [&] { return lines_in(c, (int)t) >= bytes / 64; });
    for (size_t t = 0; t < T; t++) c.win.reset((int)t);
    return gbs(T * bytes, us);
}

// ---- discard mode: one push, nothing reaches a kernel. k1 / k2 filler lines go first into w1 / w2 (k1 = 1 is
// v2's header); realign: K's layout
// layout: optional; pushes the lines itself and returns {lines into w1, lines into w2}
using Layout = std::function<std::pair<size_t, size_t>(size_t bytes)>;
static double discard(Card& c, int w1, int w2, size_t lines, size_t k1, size_t k2, bool realign = false,
                      const Layout& layout = nullptr, const std::function<void(size_t)>& prep = nullptr) {
    const size_t bytes = lines * 64;
    c.win.reset(w1);
    c.win.reset(w2);
    c.win.w64(w1, R_CTRL, 2);
    c.win.w64(w2, R_CTRL, 2);
    if (prep) prep(bytes);
    settle(c, w1);
    size_t n1 = lines + k1, n2 = lines + k2;
    clk::time_point t0 = clk::now();
    if (layout) {
        auto n = layout(bytes);
        n1 = n.first;
        n2 = n.second;
    } else if (realign) {
        push_realigned(c, w1, w2, bytes, lines, 0);
        n1 = lines + 1;
    } else {
        if (k1) c.win.push(w1, c.src2, k1 * 64);
        if (k2) c.win.push(w2, c.src2, k2 * 64);
        push_inputs(c, w1, w2, bytes);
    }
    double us = us_between(t0, clk::now());
    wait_until("discard", c, w1, [&] { return lines_in(c, w1) >= n1; });
    wait_until("discard", c, w2, [&] { return lines_in(c, w2) >= n2; });
    c.win.reset(w1);   // leaves discard mode
    c.win.reset(w2);
    return gbs((n1 + n2) * 64, us);
}

// ---- v1 calls (E, H, J): mode 'E' start then push, 'H' push then start, 'J' start, in2 then in1
static std::pair<double, double> v1(Card& c, Kernel& k, size_t lines, char mode) {
    const size_t bytes = lines * 64;
    c.win.reset(0);
    c.win.reset(1);
    prepare_call(c, bytes);
    k.w64(PUSH_OUT, c.out_axi);
    k.w32(PUSH_SIZE, (uint32_t)(lines * 16));
    if (mode != 'H') k.start();
    settle(c, 0);
    double a = 0, b = 0;
    clk::time_point t0 = clk::now();
    if (mode == 'J') {
        c.win.push(1, c.src2, bytes);
        _mm_sfence();
        clk::time_point t1 = clk::now();
        c.win.push(0, c.src1, bytes);
        _mm_sfence();
        a = gbs(bytes, us_between(t0, t1));
        b = gbs(bytes, us_between(t1, clk::now()));
    } else {
        push_inputs(c, 0, 1, bytes);
        a = gbs(2 * bytes, us_between(t0, clk::now()));
    }
    if (mode == 'H') k.start();
    if (!wait_result(c.out + lines * 16 - 1, TIMEOUT_US)) die("v1: no result;" + c.win.status({0, 1}));
    if (!k.wait_done(TIMEOUT_US)) die("v1: no ap_done;" + c.win.status({0, 1}));
    k.cont();
    check_call(c, bytes, {0, 1}, "v1");
    return {a, b};
}

// ---- v2 calls (F, G, I, K, S): 'F' header + push, 'G' header untimed then data, 'I' in2 first, then header + in1,
// 'K' realigned, 'S' header staged in front of in1 (one copy per piece)
static std::pair<double, double> v2(Card& c, size_t lines, char mode) {
    const size_t bytes = lines * 64;
    c.win.reset(2);
    c.win.reset(3);
    prepare_call(c, bytes);
    if (mode == 'S') stage(c, bytes, lines, c.out_axi);
    v2_begin();
    if (mode == 'G') {   // the kernel takes the header before anything is timed
        header(c, 2, lines, c.out_axi);
        _mm_sfence();
        wait_until("v2 header", c, 2, [&] { return lines_out(c, 2) >= 1; });
    }
    settle(c, 2);
    double a = 0, b = 0;
    clk::time_point t0 = clk::now();
    if (mode == 'I') {
        c.win.push(3, c.src2, bytes);
        _mm_sfence();
        clk::time_point t1 = clk::now();
        header(c, 2, lines, c.out_axi);
        c.win.push(2, c.src1, bytes);
        _mm_sfence();
        a = gbs(bytes, us_between(t0, t1));
        b = gbs(bytes + 64, us_between(t1, clk::now()));
    } else if (mode == 'K') {
        push_realigned(c, 2, 3, bytes, lines, c.out_axi);
        a = gbs(2 * bytes + 64, us_between(t0, clk::now()));
    } else if (mode == 'S') {
        push_staged(c, 2, 3, bytes);
        a = gbs(2 * bytes + 64, us_between(t0, clk::now()));
    } else {
        if (mode == 'F') header(c, 2, lines, c.out_axi);
        push_inputs(c, 2, 3, bytes);
        a = gbs(2 * bytes + (mode == 'F' ? 64 : 0), us_between(t0, clk::now()));
    }
    if (!wait_result(c.out + lines * 16 - 1, TIMEOUT_US))
        die("v2: no result; " + std::string(V2_BUSY) + " stays set: make program-overhead;" + c.win.status({2, 3}));
    v2_end();
    check_call(c, bytes, {2, 3}, "v2");
    return {a, b};
}

static std::string cell(std::vector<double> v) {   // "median (first)"
    if (v.empty()) return "-";
    double first = v[0];
    std::vector<double> rest(v.begin() + (v.size() > 1), v.end());
    std::sort(rest.begin(), rest.end());
    std::ostringstream s;
    s << std::fixed << std::setprecision(2) << rest[rest.size() / 2] << " (" << first << ")";
    return s.str();
}

struct Row {
    std::string name;
    std::vector<std::vector<double>> v;   // per size, GB/s per repeat
};
static void print_table(const std::string& title, const std::vector<Row>& rows) {
    std::cout << "\n" << title << "\n" << std::left << std::setw(50) << "" << std::right;
    for (size_t n : LINES) std::cout << std::setw(18) << size_label(2 * n * 64);
    std::cout << "\n";
    for (const Row& r : rows) {
        std::cout << std::left << std::setw(50) << r.name << std::right;
        for (const auto& v : r.v) std::cout << std::setw(18) << cell(v);
        std::cout << "\n";
    }
}

int main(int argc, char** argv) {
    no_args(argc, argv);
    require_kernel("vadd_push");
    require_kernel("vadd_none");
    v2_require_idle();
    Card c = open_card(LINES.back() * 64);
    require_windows(c, {0, 1}, "vadd_push");
    require_windows(c, {2, 3}, "vadd_none");   // Table 4 uses windows 0-3 in discard mode
    Kernel k = c.kernel(K_PUSH);
    if (k.ctrl() & AP_DONE) k.cont();
    if (!(k.ctrl() & AP_IDLE)) die("vadd_push is not idle (an earlier run interrupted?): make program-overhead");

    const size_t ALL = ~(size_t)0;
    auto run = [&](std::vector<Row>& rows, const std::string& name, size_t max_lines,
                   const std::function<double(size_t)>& f) {
        Row r{name, {}};
        for (size_t n : LINES) {
            std::vector<double> v;
            if (n <= max_lines)
                for (int i = 0; i < REPS; i++) v.push_back(f(n));
            r.v.push_back(v);
        }
        rows.push_back(r);
        std::cout << "." << std::flush;
    };
    auto run2 = [&](std::vector<Row>& rows, const char* n1, const char* n2,
                    const std::function<std::pair<double, double>(size_t)>& f) {
        Row r1{n1, {}}, r2{n2, {}};
        for (size_t n : LINES) {
            std::vector<double> a, b;
            if (n <= WAIT_MAX)
                for (int i = 0; i < REPS; i++) {
                    auto p = f(n);
                    a.push_back(p.first);
                    b.push_back(p.second);
                }
            r1.v.push_back(a);
            r2.v.push_back(b);
        }
        rows.push_back(r1);
        rows.push_back(r2);
        std::cout << "." << std::flush;
    };

    std::cout << "measuring" << std::flush;
    std::vector<Row> t1, t2, t3;
    run(t1, "A discard  win 0/1  v1 layout", ALL, [&](size_t n) { return discard(c, 0, 1, n, 0, 0); });
    run(t1, "B discard  win 2/3  v1 layout", ALL, [&](size_t n) { return discard(c, 2, 3, n, 0, 0); });
    run(t1, "C discard  win 0/1  v2 layout (header)", ALL, [&](size_t n) { return discard(c, 0, 1, n, 1, 0); });
    run(t1, "D discard  win 2/3  v2 layout (header)", ALL, [&](size_t n) { return discard(c, 2, 3, n, 1, 0); });
    run(t1, "E v1 call: ap_start, then push", ALL, [&](size_t n) { return v1(c, k, n, 'E').first; });
    run(t1, "F v2 call: header + push", ALL, [&](size_t n) { return v2(c, n, 'F').first; });
    run(t1, "G v2 call: header taken first, data timed", ALL, [&](size_t n) { return v2(c, n, 'G').first; });
    run(t1, "H v1 call: push, ap_start after it", WAIT_MAX, [&](size_t n) { return v1(c, k, n, 'H').first; });
    run2(t1, "I v2 call: in2 first (waits)", "  ... then header + in1", [&](size_t n) { return v2(c, n, 'I'); });
    run2(t1, "J v1 call: ap_start, in2 first", "  ... then in1", [&](size_t n) { return v1(c, k, n, 'J'); });
    run(t1, "K v2 call, realigned (header + 63 lines first)", ALL, [&](size_t n) { return v2(c, n, 'K').first; });

    for (size_t k1 : {0, 1, 2, 4, 8, 16, 32, 63, 64})
        run(t2, "in1 moved by " + std::to_string(k1) + " line" + (k1 == 1 ? "" : "s"), ALL,
            [&](size_t n) { return discard(c, 0, 1, n, k1, 0); });
    run(t2, "in1 and in2 both moved by 1 line", ALL, [&](size_t n) { return discard(c, 0, 1, n, 1, 1); });
    run(t2, "realigned v2 layout (as K)", ALL, [&](size_t n) { return discard(c, 0, 1, n, 0, 0, true); });

    auto split = [&](size_t sl, int how) {
        return [&c, sl, how](size_t n) {
            return discard(c, 0, 1, n, 0, 0, false, [&c, sl, how](size_t bytes) {
                push_split(c, 0, 1, bytes, sl, how);
                return std::make_pair(bytes / 64, bytes / 64);
            });
        };
    };
    for (size_t sl : {1, 2, 4, 8, 16, 32})
        run(t3, "v1 layout, in1's 1st piece as " + std::to_string(sl) + " + " + std::to_string(64 - sl) + " lines", ALL,
            split(sl, 0));
    run(t3, "v1 layout, 1 + 63 lines, sfence between", ALL, split(1, 1));
    run(t3, "v1 layout, 1st line plain stores, then 63", ALL, split(1, 2));
    run(t3, "v2 header in front of in1 (one copy/piece)", ALL, [&](size_t n) {
        return discard(c, 0, 1, n, 0, 0, false,
                       [&](size_t bytes) {
                           push_staged(c, 0, 1, bytes);
                           return std::make_pair(bytes / 64 + 1, bytes / 64);
                       },
                       [&](size_t bytes) { stage(c, bytes, bytes / 64, 0); });
    });
    run(t3, "S v2 call, header in front of in1 (checked)", ALL, [&](size_t n) { return v2(c, n, 'S').first; });

    std::cout << "\n";
    print_table("Table 1: push GB/s, median of " + std::to_string(REPS - 1) +
                    " (first push)       input size = in1 + in2", t1);
    print_table("Table 2: alignment, discard mode, windows 0/1 (filler lines written first, as v2's header)", t2);
    print_table("Table 3: the CPU's write sequence (discard mode, windows 0/1, unless a call), and a fix candidate", t3);

    // Table 4: threads
    const std::vector<size_t> PER_WIN = {256 * KiB, 1 * MiB, 8 * MiB};
    CpuPlan cp = plan_cpus(c.cpu);
    std::vector<std::pair<std::string, std::vector<int>>> cases;
    auto cpus_str = [](const std::vector<int>& v) {
        std::string r;
        for (int x : v) r += (r.empty() ? "" : ",") + std::to_string(x);
        return r;
    };
    auto add = [&](const std::string& name, const std::vector<int>& v, size_t need) {
        if (v.size() >= need) cases.push_back({name + " (CPU " + cpus_str(v) + ")", v});
        else std::cout << "  (skipped: " << name << ": not enough cores)\n";
    };
    if (!cp.same_l3.empty()) add("1 core", {cp.same_l3[0]}, 1);
    if (cp.same_l3.size() >= 2) add("2 cores, same L3", {cp.same_l3[0], cp.same_l3[1]}, 2);
    if (cp.same_l3.size() >= 4) add("4 cores, same L3", {cp.same_l3.begin(), cp.same_l3.begin() + 4}, 4);
    if (!cp.same_l3.empty() && cp.other_l3 >= 0) add("2 cores, different L3", {cp.same_l3[0], cp.other_l3}, 2);
    add("2 threads on one core (SMT)", cp.smt, 2);
    std::cout << "\nTable 4: several cores pushing at once (discard mode, window t for thread t), total GB/s, median of "
              << REPS - 1 << " (first)\n" << std::left << std::setw(50) << "per window:" << std::right;
    for (size_t b : PER_WIN) std::cout << std::setw(18) << size_label(b);
    std::cout << "\n";
    for (auto& cs : cases) {
        std::cout << std::left << std::setw(50) << cs.first << std::right << std::flush;
        for (size_t b : PER_WIN) {
            std::vector<double> v;
            for (int i = 0; i < REPS; i++) v.push_back(multi(c, cs.second, b));
            std::cout << std::setw(18) << cell(v) << std::flush;
        }
        std::cout << "\n";
    }
    std::cout << "\nA-D: the CPU -> FPGA path alone. E vs F: v1 vs v2 as measured. G: the header's part. H: v1 with no\n"
                 "kernel running during the push. I / J: the same input pushed while the kernel cannot start (in2) and\n"
                 "while it runs (in1). K: v2 with in1's pieces realigned. Table 2: which shifts of in1 are slow.\n"
                 "Table 3: same addresses as A, only in1's first piece split: if these are slow, the CPU side reacts to a\n"
                 "short first write. Last two rows: the header in front of in1, written in one copy with its piece.\n"
                 "Table 4: if 2 / 4 cores push clearly more than 1, one core was the limit; if all stay near the 1-core\n"
                 "number, the link or the card is (Gen3 x16 with 64 B writes: ~11 GB/s at most).\n"
                 "Small sizes are mostly buffering between the CPU and the link: read the 32 / 128 KiB columns.\n"
                 "TEST PASSED (every normal-mode result checked)\n";
    return 0;
}
