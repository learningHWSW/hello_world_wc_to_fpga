// vadd_free (v3, ap_ctrl_none): header on in1 (31:0 lines, 63:32 cmd: 0 add / STAT, 127:64 out address), then data.
#include <stdint.h>
#include <ap_int.h>
#include <hls_stream.h>
#include <hls_vector.h>

#define NUM_WORDS 16
#define FREE_CMD_STAT 0x54415453u   // "STAT"
typedef hls::vector<uint32_t, NUM_WORDS> vec_t;
typedef ap_uint<512> line_t;

static vec_t unpack(const line_t& l) {
#pragma HLS INLINE
    vec_t v;
    for (int k = 0; k < NUM_WORDS; k++) {
#pragma HLS UNROLL
        v[k] = l.range(32 * k + 31, 32 * k);
    }
    return v;
}

extern "C" {

void vadd_free(hls::stream<line_t>& in1, hls::stream<line_t>& in2, vec_t* out) {
#pragma HLS INTERFACE ap_ctrl_none port = return
#pragma HLS INTERFACE axis port = in1
#pragma HLS INTERFACE axis port = in2
#pragma HLS INTERFACE m_axi port = out offset = off bundle = gmem2 max_write_burst_length = 64 num_write_outstanding = 32
    // kept across the free-running iterations; RESET: also cleared by ap_rst_n, not only at power-on
    static uint32_t jobs = 0;
#pragma HLS RESET variable = jobs
    line_t h = in1.read();
    uint32_t lines = h.range(31, 0);
    uint32_t cmd = h.range(63, 32);
    uint64_t base = (uint64_t)h.range(127, 64) / sizeof(vec_t);   // line index from bus address 0
    if (cmd == FREE_CMD_STAT) {
        vec_t s;
        for (int k = 0; k < NUM_WORDS; k++) {
#pragma HLS UNROLL
            s[k] = 0;
        }
        s[0] = FREE_CMD_STAT;
        s[1] = jobs;
        out[base] = s;
    } else {
    add:
        for (uint32_t i = 0; i < lines; i++) {
#pragma HLS LOOP_TRIPCOUNT min = 1 max = 256
#pragma HLS PIPELINE II = 1
            out[base + i] = unpack(in1.read()) + unpack(in2.read());
        }
        jobs++;
    }
}
}
