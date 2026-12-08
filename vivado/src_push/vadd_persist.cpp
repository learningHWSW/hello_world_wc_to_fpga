// vadd_persist (v2): started once; per job a header line on in1 (31:0 lines, 63:32 cmd: 0 add / STOP), then in1 / in2.
#include <stdint.h>
#include <ap_int.h>
#include <hls_stream.h>
#include <hls_vector.h>

#define NUM_WORDS 16
#define PERSIST_CMD_STOP 0x53544f50u   // "STOP"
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

void vadd_persist(hls::stream<line_t>& in1, hls::stream<line_t>& in2, vec_t* out, uint32_t* jobs_done) {
#pragma HLS INTERFACE axis port = in1
#pragma HLS INTERFACE axis port = in2
#pragma HLS INTERFACE m_axi port = out bundle = gmem2 max_write_burst_length = 64 num_write_outstanding = 32
#pragma HLS INTERFACE s_axilite port = jobs_done
    uint32_t jobs = 0;
    *jobs_done = 0;
job_loop:
    for (;;) {
#pragma HLS LOOP_TRIPCOUNT min = 1 max = 1000
        line_t h = in1.read();
        uint32_t lines = h.range(31, 0);
        uint32_t cmd = h.range(63, 32);
        if (cmd == PERSIST_CMD_STOP) break;
    add:
        for (uint32_t i = 0; i < lines; i++) {
#pragma HLS LOOP_TRIPCOUNT min = 1 max = 256
#pragma HLS PIPELINE II = 1
            out[i] = unpack(in1.read()) + unpack(in2.read());
        }
        jobs++;
        *jobs_done = jobs;
    }
}
}
