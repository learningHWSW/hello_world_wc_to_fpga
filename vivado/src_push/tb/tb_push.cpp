// C-sim of vadd_push: two input streams in, result compared with a software reference.
#include <cstdio>
#include <cstdint>
#include <vector>
#include <ap_int.h>
#include <hls_stream.h>
#include <hls_vector.h>
typedef hls::vector<uint32_t, 16> vec_t;
typedef ap_uint<512> line_t;
extern "C" void vadd_push(hls::stream<line_t>&, hls::stream<line_t>&, vec_t*, int);
static line_t pack(const uint32_t* p) { line_t l; for (int k = 0; k < 16; k++) l.range(32*k+31, 32*k) = p[k]; return l; }
int main() {
    int errs = 0;
    for (int words : {0, 16, 1024, 65536}) {
        std::vector<uint32_t> a(words), b(words);
        for (int i = 0; i < words; i++) { a[i] = i; b[i] = 3u * i + 7; }
        hls::stream<line_t> s1, s2;
        for (int i = 0; i < words; i += 16) { s1 << pack(&a[i]); s2 << pack(&b[i]); }
        std::vector<vec_t> out(words / 16 + 1);
        vadd_push(s1, s2, out.data(), words);
        for (int i = 0; i < words; i++) if (out[i / 16][i % 16] != a[i] + b[i]) { if (errs++ < 5) printf("vadd i=%d\n", i); }
        if (!s1.empty() || !s2.empty()) { errs++; printf("streams not drained (words=%d)\n", words); }
    }
    printf(errs ? "CSIM FAIL %d\n" : "CSIM PASS\n", errs);
    return errs != 0;
}
