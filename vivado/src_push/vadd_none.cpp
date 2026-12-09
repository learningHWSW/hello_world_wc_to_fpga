// vadd_none (v2): vadd_push (v1, src_push/push_kernels.cpp) with ap_ctrl_none: no control registers, no ap_start;
// it runs from reset and starts its next run by itself. v1's two register arguments come in-band instead, as one
// header line at the start of in1: bits 31:0 size (words, as v1's size), bits 127:64 out (bus address, as v1's out).
// Then the data, exactly as v1 takes it.
// (Arguments in registers do not work here: a free-running dataflow reads them ahead for up to 4 future runs, so
// a run could not be given its own size and address.)
#include <stdint.h>
#include <ap_int.h>
#include <hls_stream.h>
#include <hls_vector.h>

#define DATA_SIZE 4096
#define NUM_WORDS 16
typedef hls::vector<uint32_t, NUM_WORDS> vec_t;
typedef ap_uint<512> line_t;

const int c_size = DATA_SIZE / NUM_WORDS;

static vec_t unpack(const line_t& l) {
#pragma HLS INLINE
    vec_t v;
    for (int k = 0; k < NUM_WORDS; k++) {
#pragma HLS UNROLL
        v[k] = l.range(32 * k + 31, 32 * k);
    }
    return v;
}

struct args_t {      // v1's arguments, from the header: compute_add -> write_result
    int vSize;       // lines
    uint64_t base;   // out as a line index from bus address 0
};

static void compute_add(hls::stream<line_t>& in1, hls::stream<line_t>& in2, hls::stream<vec_t>& outStream,
                        hls::stream<args_t>& args) {
    line_t h = in1.read();
    args_t a;
    a.vSize = (int)(uint32_t)h.range(31, 0) / NUM_WORDS;
    a.base = (uint64_t)h.range(127, 64) / sizeof(vec_t);
    args.write(a);
execute:
    for (int i = 0; i < a.vSize; i++) {
#pragma HLS LOOP_TRIPCOUNT min = c_size max = c_size
#pragma HLS PIPELINE II = 1
        outStream << (unpack(in1.read()) + unpack(in2.read()));
    }
}

static void write_result(vec_t* out, hls::stream<vec_t>& outStream, hls::stream<args_t>& args) {
    args_t a = args.read();
mem_wr:
    for (int i = 0; i < a.vSize; i++) {
#pragma HLS LOOP_TRIPCOUNT min = c_size max = c_size
#pragma HLS PIPELINE II = 1
        out[a.base + i] = outStream.read();
    }
}

extern "C" {

void vadd_none(hls::stream<line_t>& in1, hls::stream<line_t>& in2, vec_t* out) {
#pragma HLS INTERFACE ap_ctrl_none port = return
#pragma HLS INTERFACE axis port = in1
#pragma HLS INTERFACE axis port = in2
#pragma HLS INTERFACE m_axi port = out offset = off bundle = gmem2 max_write_burst_length = 64 num_write_outstanding = 32

    static hls::stream<vec_t> outStream("output_stream");
    static hls::stream<args_t> args("args");
#pragma HLS STREAM variable = outStream depth = 64
#pragma HLS STREAM variable = args depth = 2

#pragma HLS dataflow
    compute_add(in1, in2, outStream, args);
    write_result(out, outStream, args);
}
}
