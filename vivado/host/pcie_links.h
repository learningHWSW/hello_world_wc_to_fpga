/*
 * PCIe link layout of the loaded bitstream, shared by wcbw_host and the start-overhead tests.
 *
 *   gen3x16   one device 10ee:9f30 (Gen3 x16): BAR0 = all push windows, BAR2 = control, S_AXI_B = results
 *   gen4x8x4  the slot is bifurcated x8 / x4 / x4 (BIOS) and the bitstream has two XDMA bridges:
 *             link A 10ee:9f48 (Gen4 x8):  BAR0 = the in1 windows (even p), BAR2 = control, S_AXI_B = results
 *             link B 10ee:9f44 (Gen4 x4):  BAR0 = the in2 windows (odd p)
 *   Window p sits at p * 2 MB in the BAR0 of the link that carries it: window_base(p).
 *
 * Every BAR0 is mapped through sysfs resource0_wc, and the host refuses to run unless the kernel's PAT table
 * records that range as write-combining (x86 PAT silently adopts an earlier reservation of another type).
 */
#pragma once
#include <cerrno>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <dirent.h>
#include <fcntl.h>
#include <fstream>
#include <iostream>
#include <regex>
#include <string>
#include <sys/mman.h>
#include <unistd.h>
#include <vector>

namespace links {

static const size_t BAR0_SIZE = 16ull << 20, BAR2_SIZE = 1ull << 20;
static const uint64_t WIN_STRIDE = 2ull << 20;
static const char* ID_X16 = "0x9f30";   // Gen3 x16 (single link)
static const char* ID_A = "0x9f48";     // Gen4 x8, link A
static const char* ID_B = "0x9f44";     // Gen4 x4, link B

[[noreturn]] static void fail(const std::string& m) {
    std::cerr << "ERROR: " << m << "\n";
    std::exit(2);
}
static std::string rd_file(const std::string& p) {
    std::ifstream f(p);
    std::string s;
    std::getline(f, s);
    return s;
}
static std::string sysdir(const std::string& bdf) { return "/sys/bus/pci/devices/" + bdf; }
static std::vector<std::string> find_devices(const char* id) {
    std::vector<std::string> v;
    DIR* d = opendir("/sys/bus/pci/devices");
    while (dirent* e = d ? readdir(d) : nullptr) {
        std::string b = sysdir(e->d_name);
        if (rd_file(b + "/vendor") == "0x10ee" && rd_file(b + "/device") == id) v.push_back(e->d_name);
    }
    if (d) closedir(d);
    return v;
}
struct BarInfo {
    uint64_t start = 0, end = 0, flags = 0;
    uint64_t size() const { return end > start ? end - start + 1 : 0; }
};
static BarInfo bar_info(const std::string& bdf, int bar) {
    std::ifstream r(sysdir(bdf) + "/resource");
    std::string ln;
    BarInfo b;
    for (int i = 0; i <= bar && std::getline(r, ln); i++) {
        if (i == bar) {
            unsigned long long s, e, f;
            if (std::sscanf(ln.c_str(), "%llx %llx %llx", &s, &e, &f) == 3) b = {s, e, f};
        }
    }
    return b;
}
static uint8_t* map_bar(const std::string& bdf, const std::string& file, size_t len) {
    std::string p = sysdir(bdf) + "/" + file;
    int fd = open(p.c_str(), O_RDWR | O_SYNC);
    if (fd < 0) fail("open " + p + ": " + std::strerror(errno) + " (run as root / make program)");
    void* m = mmap(nullptr, len, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (m == MAP_FAILED) fail("mmap " + p + ": " + std::strerror(errno));
    return static_cast<uint8_t*>(m);
}
// PAT memtype the kernel holds for the physical range containing addr ("" if not readable / no entry).
// Line format (Linux 5.15 memtype_seq_show): "PAT: [mem 0x%016Lx-0x%016Lx] %s", end exclusive.
static std::string pat_type(uint64_t addr, std::string* line_out = nullptr) {
    std::ifstream f("/sys/kernel/debug/x86/pat_memtype_list");
    if (!f) return "";
    std::regex re("\\[mem 0x([0-9a-fA-F]+)-0x([0-9a-fA-F]+)\\]\\s+(\\S+)");
    std::string ln, best;
    while (std::getline(f, ln)) {
        std::smatch m;
        if (!std::regex_search(ln, m, re)) continue;
        uint64_t s = std::stoull(m[1].str(), nullptr, 16), e = std::stoull(m[2].str(), nullptr, 16);
        if (addr >= s && addr < e) {
            best = m[3].str();
            if (line_out) *line_out = ln;
        }
    }
    return best;
}
static uint16_t pci_command(const std::string& bdf) {
    std::ifstream cfg(sysdir(bdf) + "/config", std::ios::binary);
    uint8_t c[6] = {0};
    cfg.read(reinterpret_cast<char*>(c), 6);
    return c[4] | (c[5] << 8);
}

struct Link {
    std::string bdf, role;
    uint8_t* bar0 = nullptr;
    uint64_t bar0_phys = 0;
    bool wc = false;
};
struct Links {
    bool dual = false;   // gen4x8x4
    Link a, b;           // b used only when dual
    uint8_t* bar2 = nullptr;
    bool all_wc() const { return a.wc && (!dual || b.wc); }
    std::string layout() const { return dual ? "gen4x8x4" : "gen3x16"; }
    std::string suffix() const { return dual ? "_gen4x8x4" : ""; }   // for CSV names
    // window p: even = in1-type windows (link A), odd = in2-type windows (link B when dual)
    uint8_t* window_base(int p) const { return ((dual && (p & 1)) ? b.bar0 : a.bar0) + p * WIN_STRIDE; }
};

static void open_bar0(Link& l, bool allow_non_wc, std::ostream& log) {
    BarInfo b0 = bar_info(l.bdf, 0);
    if (b0.size() != BAR0_SIZE) fail(l.role + " " + l.bdf + ": BAR0 is not 16 MB (not placed? see bringup.sh)");
    if (!(b0.flags & 0x2000)) fail(l.role + ": BAR0 not prefetchable (IORESOURCE_PREFETCH): no resource0_wc");
    l.bar0_phys = b0.start;
    l.bar0 = map_bar(l.bdf, "resource0_wc", BAR0_SIZE);
    std::string pat_line, pat = pat_type(b0.start, &pat_line);   // read while mapped
    log << l.role << " BAR0 0x" << std::hex << b0.start << std::dec << " PAT: "
        << (pat_line.empty() ? "<no entry / debugfs not readable>" : pat_line) << "\n";
    l.wc = (pat == "write-combining");
    if (!l.wc && !allow_non_wc)
        fail(l.role + " BAR0 mapping is not write-combining according to the kernel PAT table (" +
             (pat.empty() ? std::string("unknown") : pat) + "); refusing to report WC numbers (--allow-non-wc)");
}
static void describe(const Link& l, const char* want_speed, const char* want_width, std::ostream& log) {
    std::string s = sysdir(l.bdf), sp = rd_file(s + "/current_link_speed"), w = rd_file(s + "/current_link_width");
    log << l.role << " " << l.bdf << " (" << rd_file(s + "/device") << ")  link " << sp << " x" << w << "\n";
    if (sp.rfind(want_speed, 0) != 0 || w != want_width)
        log << "WARNING: " << l.role << " trained at " << sp << " x" << w << ", built for " << want_speed << " GT/s x"
            << want_width << " (BIOS bifurcation / slot?)\n";
}

// bdf_a / bdf_b: "" = find by device ID
static Links open_links(const std::string& bdf_a, const std::string& bdf_b, bool allow_non_wc, std::ostream& log) {
    Links L;
    auto x16 = find_devices(ID_X16), va = find_devices(ID_A), vb = find_devices(ID_B);
    if (!va.empty() || !vb.empty() || !bdf_b.empty()) {
        L.dual = true;
        L.a.bdf = bdf_a.empty() ? (va.empty() ? "" : va[0]) : bdf_a;
        L.b.bdf = bdf_b.empty() ? (vb.empty() ? "" : vb[0]) : bdf_b;
        if (L.a.bdf.empty()) fail("gen4x8x4: link A (10ee:9f48, Gen4 x8) not on PCI");
        if (L.b.bdf.empty())
            fail("gen4x8x4: link B (10ee:9f44, Gen4 x4) not on PCI: slot bifurcated x8/x4/x4 in the BIOS? "
                 "if just programmed: warm reboot, then make program PCIE=gen4x8x4 BRINGUP_ARGS=--no-program");
        L.a.role = "link A";
        L.b.role = "link B";
    } else {
        L.a.bdf = bdf_a.empty() ? (x16.empty() ? "" : x16[0]) : bdf_a;
        if (L.a.bdf.empty()) fail("no 10ee:9f30 (Gen3 x16) or 10ee:9f48 + 9f44 (Gen4 x8 + x4) device (bitstream loaded? make program)");
        L.a.role = "link";
    }
    if (L.dual) {
        describe(L.a, "16.0", "8", log);
        describe(L.b, "16.0", "4", log);
    } else {
        describe(L.a, "8.0", "16", log);
    }
    uint16_t ca = pci_command(L.a.bdf);
    if (!(ca & 0x2)) fail(L.a.role + ": memory space disabled (bringup.sh enables it)");
    if (!(ca & 0x4)) fail(L.a.role + ": bus master disabled: the kernels cannot write host memory (bringup.sh)");
    if (L.dual && !(pci_command(L.b.bdf) & 0x2)) fail("link B: memory space disabled (bringup.sh enables it)");
    if (bar_info(L.a.bdf, 2).size() != BAR2_SIZE) fail(L.a.role + ": BAR2 is not 1 MB");
    open_bar0(L.a, allow_non_wc, log);
    if (L.dual) open_bar0(L.b, allow_non_wc, log);
    L.bar2 = map_bar(L.a.bdf, "resource2", BAR2_SIZE);
    log << "PCIe layout " << L.layout() << (L.dual ? ": in1 windows on link A, in2 windows on link B" : "") << "\n";
    return L;
}

}  // namespace links
