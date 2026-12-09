// C-sim of vadd_none: one free-running pass per call (header + data, as v1's sizes); results at each call's own
// address must match the reference, nothing past the end, streams drained.
#include <cstdio>
#include <cstdint>
#include <vector>
#include <ap_int.h>
#include <hls_stream.h>
#include <hls_vector.h>
typedef hls::vector<uint32_t, 16> vec_t;
typedef ap_uint<512> line_t;
extern "C" void vadd_none(hls::stream<line_t>&, hls::stream<line_t>&, vec_t*);
static line_t pack(const uint32_t* p) { line_t l = 0; for (int k = 0; k < 16; k++) l.range(32*k+31, 32*k) = p[k]; return l; }
static line_t header(uint32_t words, uint64_t addr) { line_t l = 0; l.range(31, 0) = words; l.range(127, 64) = addr; return l; }
int main() {
    int errs = 0;
    const int calls[] = {0, 16, 1024, 65536, 16};   // words per input, as tb_push.cpp (+ one more after the largest)
    const int n = sizeof(calls) / sizeof(calls[0]);
    std::vector<int> at(n);   // first output line of each call; a guard line after each
    int total = 0;
    for (int j = 0; j < n; j++) { at[j] = total; total += calls[j] / 16 + 1; }
    std::vector<vec_t> out(total);
    for (auto& v : out) for (int k = 0; k < 16; k++) v[k] = 0xDEADBEEFu;
    hls::stream<line_t> s1, s2;
    std::vector<std::vector<uint32_t>> A(n), B(n);
    for (int j = 0; j < n; j++) {
        A[j].resize(calls[j]); B[j].resize(calls[j]);
        for (int i = 0; i < calls[j]; i++) { A[j][i] = i + 1000u * j; B[j][i] = 3u * i + 7 + j; }
        s1 << header(calls[j], at[j] * 64ull);
        for (int i = 0; i < calls[j]; i += 16) { s1 << pack(&A[j][i]); s2 << pack(&B[j][i]); }
        vadd_none(s1, s2, out.data());   // one free-running pass
    }
    for (int j = 0; j < n; j++) {
        for (int i = 0; i < calls[j]; i++)
            if (out[at[j] + i / 16][i % 16] != A[j][i] + B[j][i] && errs++ < 5) printf("call %d word %d wrong\n", j, i);
        for (int k = 0; k < 16; k++)
            if (out[at[j] + calls[j] / 16][k] != 0xDEADBEEFu && errs++ < 5) printf("call %d wrote past its end\n", j);
    }
    if (!s1.empty() || !s2.empty()) { errs++; printf("streams not drained\n"); }
    printf(errs ? "CSIM FAIL %d\n" : "CSIM PASS\n", errs);
    return errs != 0;
}
