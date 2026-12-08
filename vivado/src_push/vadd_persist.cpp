/*
 * vadd_persist: persistent version of vadd_push for the kernel-start overhead test (version 2).
 *
 * The host sets ap_start ONCE. The kernel then stays in a loop and waits on its input streams (the push windows
 * fed by the CPU's write-combining stores into BAR0). Each job is announced in-band by a header line on in1, so
 * no control register is touched per job: no args, no ap_start, no ap_done, no ap_continue.
 *
 *   CPU --WC 64 B lines--> BAR0 --> hub --> push window 2 --AXIS--> vadd_persist.in1  (header, then data)
 *                                       --> push window 3 --AXIS--> vadd_persist.in2  (data)
 *   vadd_persist.out --m_axi--> XDMA S_AXI_B --> host memory   (host polls the result itself)
 *
 * Header line (first 64 B line of every job on in1, little endian):
 *   bits  31:0   lines : number of 512-bit data lines that follow on in1 AND on in2 (0 = empty job)
 *   bits  63:32  cmd   : 0 = add job, PERSIST_CMD_STOP = leave the loop (ap_done is raised)
 * Job: out[i] = in1[i] + in2[i] (16 x uint32 per line), i = 0 .. lines-1, written to `out` from line 0.
 * jobs_done (s_axilite, read-only) = number of jobs run; the register is latched at ap_done, so the host reads it
 * after STOP and checks that every job ran in this one execution.
 *
 * Compute is the same as vadd_push (same unpack / add, one line per cycle).
 */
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
