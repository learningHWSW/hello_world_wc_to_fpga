// C-sim of vadd_free (ap_ctrl_none): the hardware re-runs the function body forever, one job per pass, so the
// testbench calls it once per header. Jobs (incl. an empty one) go to different addresses (offsets into one
// buffer: in C-sim `out` plays the role of bus address 0). STAT before and after must report the job count, every
// job's result must equal a software reference, and the streams must be drained.
#include <cstdio>
#include <cstdint>
#include <vector>
#include <ap_int.h>
#include <hls_stream.h>
#include <hls_vector.h>
typedef hls::vector<uint32_t, 16> vec_t;
typedef ap_uint<512> line_t;
#define FREE_CMD_STAT 0x54415453u
extern "C" void vadd_free(hls::stream<line_t>&, hls::stream<line_t>&, vec_t*);
static line_t pack(const uint32_t* p) { line_t l = 0; for (int k = 0; k < 16; k++) l.range(32*k+31, 32*k) = p[k]; return l; }
static line_t header(uint32_t lines, uint32_t cmd, uint64_t addr) {
    line_t l = 0; l.range(31, 0) = lines; l.range(63, 32) = cmd; l.range(127, 64) = addr; return l;
}
int main() {
    int errs = 0;
    const int jobs[] = {4096, 64, 0, 4, 1};
    const int njobs = sizeof(jobs) / sizeof(jobs[0]);
    const int STAT0 = 0, STAT1 = 1;           // status lines
    std::vector<int> at(njobs);               // first line of each job's output
    int total = 2;
    for (int j = 0; j < njobs; j++) { at[j] = total; total += jobs[j] + 1; }   // +1: a guard line after each job
    std::vector<vec_t> out(total);
    for (auto& v : out) for (int k = 0; k < 16; k++) v[k] = 0xDEADBEEFu;
    hls::stream<line_t> s1, s2;

    s1 << header(0, FREE_CMD_STAT, STAT0 * 64ull);
    vadd_free(s1, s2, out.data());
    std::vector<std::vector<uint32_t>> A(njobs), B(njobs);
    for (int j = 0; j < njobs; j++) {
        int words = jobs[j] * 16;
        A[j].resize(words); B[j].resize(words);
        for (int i = 0; i < words; i++) { A[j][i] = i + 1000u * j; B[j][i] = 3u * i + 7 + j; }
        s1 << header(jobs[j], 0, at[j] * 64ull);
        for (int i = 0; i < words; i += 16) { s1 << pack(&A[j][i]); s2 << pack(&B[j][i]); }
        vadd_free(s1, s2, out.data());   // one free-running pass
    }
    s1 << header(0, FREE_CMD_STAT, STAT1 * 64ull);
    vadd_free(s1, s2, out.data());

    for (int j = 0; j < njobs; j++) {
        for (int i = 0; i < jobs[j] * 16; i++) {
            uint32_t got = out[at[j] + i / 16][i % 16], want = A[j][i] + B[j][i];
            if (got != want && errs++ < 5) printf("job %d word %d: %u != %u\n", j, i, (unsigned)got, (unsigned)want);
        }
        for (int k = 0; k < 16; k++)
            if (out[at[j] + jobs[j]][k] != 0xDEADBEEFu && errs++ < 5) printf("job %d wrote past its end\n", j);
    }
    for (int s = 0; s < 2; s++) {
        uint32_t want = s == 0 ? 0 : njobs;
        if (out[s][0] != FREE_CMD_STAT || out[s][1] != want) {
            errs++;
            printf("STAT %d: magic 0x%x jobs %u (want %u)\n", s, (unsigned)out[s][0], (unsigned)out[s][1], want);
        }
    }
    if (!s1.empty() || !s2.empty()) { errs++; printf("streams not drained\n"); }
    printf(errs ? "CSIM FAIL %d\n" : "CSIM PASS\n", errs);
    return errs != 0;
}
