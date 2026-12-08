// C-sim of vadd_persist: several jobs (incl. an empty one) in one kernel call, then STOP. Each job's result is
// compared with a software reference; the streams must be drained and jobs_done must count every job.
#include <cstdio>
#include <cstdint>
#include <vector>
#include <ap_int.h>
#include <hls_stream.h>
#include <hls_vector.h>
typedef hls::vector<uint32_t, 16> vec_t;
typedef ap_uint<512> line_t;
#define PERSIST_CMD_STOP 0x53544f50u
extern "C" void vadd_persist(hls::stream<line_t>&, hls::stream<line_t>&, vec_t*, uint32_t*);
static line_t pack(const uint32_t* p) { line_t l = 0; for (int k = 0; k < 16; k++) l.range(32*k+31, 32*k) = p[k]; return l; }
static line_t header(uint32_t lines, uint32_t cmd) { line_t l = 0; l.range(31, 0) = lines; l.range(63, 32) = cmd; return l; }
int main() {
    int errs = 0;
    const int jobs[] = {4096, 64, 0, 4, 1};   // lines per job, longest first: every job leaves a visible part
    const int njobs = sizeof(jobs) / sizeof(jobs[0]);
    int maxl = 0;
    for (int l : jobs) maxl = l > maxl ? l : maxl;
    // The kernel only returns at STOP and every job writes out from line 0, so the check is the final memory
    // image: all jobs applied in order (distinct data per job, so a skipped or repeated job shows up).
    hls::stream<line_t> s1, s2;
    std::vector<std::vector<uint32_t>> A(njobs), B(njobs);
    for (int j = 0; j < njobs; j++) {
        int words = jobs[j] * 16;
        A[j].resize(words); B[j].resize(words);
        for (int i = 0; i < words; i++) { A[j][i] = i + 1000u * j; B[j][i] = 3u * i + 7 + j; }
        s1 << header(jobs[j], 0);
        for (int i = 0; i < words; i += 16) { s1 << pack(&A[j][i]); s2 << pack(&B[j][i]); }
    }
    s1 << header(0, PERSIST_CMD_STOP);
    std::vector<vec_t> out(maxl + 1);
    for (auto& v : out) for (int k = 0; k < 16; k++) v[k] = 0xDEADBEEFu;
    uint32_t done = 0;
    vadd_persist(s1, s2, out.data(), &done);
    // expected memory image: jobs applied in order
    std::vector<uint32_t> ref((maxl + 1) * 16, 0xDEADBEEFu);
    for (int j = 0; j < njobs; j++)
        for (int i = 0; i < jobs[j] * 16; i++) ref[i] = A[j][i] + B[j][i];
    for (int i = 0; i < (maxl + 1) * 16; i++)
        if (out[i / 16][i % 16] != ref[i]) { if (errs++ < 5) printf("mismatch word %d: %u != %u\n", i, (unsigned)out[i / 16][i % 16], ref[i]); }
    if (done != (uint32_t)njobs) { errs++; printf("jobs_done %u != %d\n", done, njobs); }
    if (!s1.empty() || !s2.empty()) { errs++; printf("streams not drained\n"); }
    printf(errs ? "CSIM FAIL %d\n" : "CSIM PASS\n", errs);
    return errs != 0;
}
