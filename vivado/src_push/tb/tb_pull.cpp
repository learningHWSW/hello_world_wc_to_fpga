// C-sim of vadd_pull: inputs read from memory, result compared with a software reference, nothing past the end.
#include <cstdio>
#include <cstdint>
#include <vector>
#include <hls_vector.h>
typedef hls::vector<uint32_t, 16> vec_t;
extern "C" void vadd_pull(const vec_t*, const vec_t*, vec_t*, int);
int main() {
    int errs = 0;
    for (int words : {0, 16, 1024, 65536, 16}) {
        int lines = words / 16;
        std::vector<vec_t> a(lines + 1), b(lines + 1), out(lines + 1);
        for (int i = 0; i < words; i++) { a[i / 16][i % 16] = i; b[i / 16][i % 16] = 3u * i + 7; }
        for (int k = 0; k < 16; k++) out[lines][k] = 0xDEADBEEFu;   // guard line
        vadd_pull(a.data(), b.data(), out.data(), words);
        for (int i = 0; i < words; i++)
            if (out[i / 16][i % 16] != (uint32_t)i + 3u * i + 7) { if (errs++ < 5) printf("vadd words=%d i=%d\n", words, i); }
        for (int k = 0; k < 16; k++)
            if (out[lines][k] != 0xDEADBEEFu) { if (errs++ < 5) printf("wrote past the end (words=%d)\n", words); }
    }
    printf(errs ? "CSIM FAIL %d\n" : "CSIM PASS\n", errs);
    return errs != 0;
}
