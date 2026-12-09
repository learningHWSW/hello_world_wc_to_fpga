// vadd_persist (v2, dataflow): started once; per job a header line on in1 (31:0 lines, 63:32 cmd: 0 add / STOP), then data.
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

struct job_t {   // read_add -> write_out, one per header
    uint32_t lines;
    bool stop;
};

// reads every header and the job's data lines, adds them (one line per cycle); stops after STOP
static void read_add(hls::stream<line_t>& in1, hls::stream<line_t>& in2, hls::stream<job_t>& jobs,
                     hls::stream<vec_t>& sums) {
job_loop:
    for (;;) {
#pragma HLS LOOP_TRIPCOUNT min = 1 max = 1000
        line_t h = in1.read();
        job_t j;
        j.lines = h.range(31, 0);
        j.stop = h.range(63, 32) == PERSIST_CMD_STOP;
        jobs.write(j);
        if (j.stop) break;
    add:
        for (uint32_t i = 0; i < j.lines; i++) {
#pragma HLS LOOP_TRIPCOUNT min = 1 max = 256
#pragma HLS PIPELINE II = 1
            sums.write(unpack(in1.read()) + unpack(in2.read()));
        }
    }
}

// writes each job's sums to out from line 0 and counts the job once written; stops after STOP
static void write_out(hls::stream<job_t>& jobs, hls::stream<vec_t>& sums, vec_t* out, uint32_t* jobs_done) {
    uint32_t n = 0;
    *jobs_done = 0;
job_loop:
    for (;;) {
#pragma HLS LOOP_TRIPCOUNT min = 1 max = 1000
        job_t j = jobs.read();
        if (j.stop) break;
    mem_wr:
        for (uint32_t i = 0; i < j.lines; i++) {
#pragma HLS LOOP_TRIPCOUNT min = 1 max = 256
#pragma HLS PIPELINE II = 1
            out[i] = sums.read();
        }
        *jobs_done = ++n;
    }
}

extern "C" {

void vadd_persist(hls::stream<line_t>& in1, hls::stream<line_t>& in2, vec_t* out, uint32_t* jobs_done) {
#pragma HLS INTERFACE axis port = in1
#pragma HLS INTERFACE axis port = in2
#pragma HLS INTERFACE m_axi port = out bundle = gmem2 max_write_burst_length = 64 num_write_outstanding = 32
#pragma HLS INTERFACE s_axilite port = jobs_done
    hls::stream<job_t> jobs("jobs");
    hls::stream<vec_t> sums("sums");
#pragma HLS STREAM variable = jobs depth = 4
#pragma HLS STREAM variable = sums depth = 64
#pragma HLS DATAFLOW
    read_add(in1, in2, jobs, sums);
    write_out(jobs, sums, out, jobs_done);
}
}
