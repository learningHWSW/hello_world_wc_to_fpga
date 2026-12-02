/*
 * vadd_push: vector add whose inputs arrive as AXI-Streams from pir_push_window, i.e. straight from the CPU's
 * write-combining stores into the BAR. No device memory is involved on the input side.
 *
 *   CPU --WC 64 B lines--> BAR0 --XDMA M_AXI_B--> hub --> push window (reorder by address) --AXIS--> vadd_push
 *
 * Same compute and output side as the Vitis hello_world vadd kernel: 512-bit beats (16 x uint32), dataflow, out written to
 * host memory over the slave bridge (m_axi). size is in 32-bit words, a multiple of 16; the kernel consumes
 * exactly size/16 beats from each stream.
 */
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

static void compute_add(hls::stream<line_t>& in1, hls::stream<line_t>& in2, hls::stream<vec_t>& outStream,
                        int vSize) {
execute:
    for (int i = 0; i < vSize; i++) {
#pragma HLS LOOP_TRIPCOUNT min = c_size max = c_size
#pragma HLS PIPELINE II = 1
        outStream << (unpack(in1.read()) + unpack(in2.read()));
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

void vadd_push(hls::stream<line_t>& in1, hls::stream<line_t>& in2, vec_t* out, int size) {
#pragma HLS INTERFACE axis port = in1
#pragma HLS INTERFACE axis port = in2
#pragma HLS INTERFACE m_axi port = out bundle = gmem2 max_write_burst_length = 64 num_write_outstanding = 32
    static hls::stream<vec_t> outStream("output_stream");
#pragma HLS STREAM variable = outStream depth = 64
    int vSize = size / NUM_WORDS;
#pragma HLS dataflow
    compute_add(in1, in2, outStream, vSize);
    write_result(out, outStream, vSize);
}
}
