// vadd_pull (v3): vadd_push (v1, src_push/push_kernels.cpp) with in1 / in2 read from host memory instead of pushed by
// the CPU: the kernel reads both inputs itself over the XDMA slave bridge (S_AXI_B, PCIe reads), in 4 KiB bursts.
// Control as v1 (ap_ctrl_chain): the host writes in1 / in2 / out (bus addresses) and size (words), then ap_start.
#include <stdint.h>
#include <hls_stream.h>
#include <hls_vector.h>

#define DATA_SIZE 4096
#define NUM_WORDS 16
typedef hls::vector<uint32_t, NUM_WORDS> vec_t;

const int c_size = DATA_SIZE / NUM_WORDS;

static void load_input(const vec_t* in, hls::stream<vec_t>& s, int vSize) {
mem_rd:
    for (int i = 0; i < vSize; i++) {
#pragma HLS LOOP_TRIPCOUNT min = c_size max = c_size
#pragma HLS PIPELINE II = 1
        s << in[i];
    }
}

static void compute_add(hls::stream<vec_t>& in1, hls::stream<vec_t>& in2, hls::stream<vec_t>& outStream, int vSize) {
execute:
    for (int i = 0; i < vSize; i++) {
#pragma HLS LOOP_TRIPCOUNT min = c_size max = c_size
#pragma HLS PIPELINE II = 1
        outStream << (in1.read() + in2.read());
    }
}

static void write_result(vec_t* out, hls::stream<vec_t>& outStream, int vSize) {
mem_wr:
    for (int i = 0; i < vSize; i++) {
#pragma HLS LOOP_TRIPCOUNT min = c_size max = c_size
#pragma HLS PIPELINE II = 1
        out[i] = outStream.read();
    }
}

extern "C" {

void vadd_pull(const vec_t* in1, const vec_t* in2, vec_t* out, int size) {
// in1 / in2 on their own ports, so both inputs are read at the same time; 16 bursts of 4 KiB in flight per port
// cover the PCIe read round trip
#pragma HLS INTERFACE m_axi port = in1 bundle = gmem0 max_read_burst_length = 64 num_read_outstanding = 16
#pragma HLS INTERFACE m_axi port = in2 bundle = gmem1 max_read_burst_length = 64 num_read_outstanding = 16
#pragma HLS INTERFACE m_axi port = out bundle = gmem2 max_write_burst_length = 64 num_write_outstanding = 32
    static hls::stream<vec_t> in1Stream("in1_stream");
    static hls::stream<vec_t> in2Stream("in2_stream");
    static hls::stream<vec_t> outStream("output_stream");
#pragma HLS STREAM variable = in1Stream depth = 64
#pragma HLS STREAM variable = in2Stream depth = 64
#pragma HLS STREAM variable = outStream depth = 64
    int vSize = size / NUM_WORDS;
#pragma HLS dataflow
    load_input(in1, in1Stream, vSize);
    load_input(in2, in2Stream, vSize);
    compute_add(in1Stream, in2Stream, outStream, vSize);
    write_result(out, outStream, vSize);
}
}
