/*
 * vadd_free: free-running version of vadd_persist for the kernel-start overhead test (version 3).
 *
 * ap_ctrl_none: the kernel has NO control interface at all: no s_axi_control, no ap_start / ap_done / ap_idle /
 * ap_continue, no argument registers. It runs from reset: the generated RTL ties its internal start high, so the
 * function body below (ONE job) is executed again as soon as it returns, forever. The host never touches BAR2 for
 * it; everything, including the output address, arrives in-band on the input streams.
 *
 *   CPU --WC 64 B lines--> BAR0 --> hub --> push window 4 --AXIS--> vadd_free.in1  (header, then data)
 *                                       --> push window 5 --AXIS--> vadd_free.in2  (data)
 *   vadd_free.out --m_axi (offset=off)--> XDMA S_AXI_B --> host memory   (host polls the result itself)
 *
 * Header line (first 64 B line of every job on in1, little endian):
 *   bits  31:0   lines : number of 512-bit data lines that follow on in1 AND on in2 (0 = empty job)
 *   bits  63:32  cmd   : 0 = add job, FREE_CMD_STAT = write the status line (no data follows)
 *   bits 127:64  addr  : AXI byte address of out (64 B aligned) = S_AXI_B window base + host physical address
 * Add job:  out[i] = in1[i] + in2[i] (16 x uint32 per line), i = 0 .. lines-1, written from addr.
 * STAT:     one 64 B line written to addr: word 0 = FREE_CMD_STAT, word 1 = jobs (add jobs run since reset,
 *           mod 2^32), the other words 0. This replaces vadd_persist's jobs_done register (and its ap_done).
 *
 * out has offset=off: the m_axi master's base address is 0, so the in-band addr is the bus address itself.
 * Compute is the same as vadd_push / vadd_persist (same unpack / add, one line per cycle).
 * There is no STOP: the kernel only stops with the reset of the window clock domain (PCIe link reset or reload).
 */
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
