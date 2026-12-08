// RTL simulation of vadd_push (the exported ap_ctrl_chain dataflow RTL, build/hls_vadd_push/sol/impl/verilog), in
// xsim, with the same stream sources / AXI write slave (rtl_tb_common.svh) and AXI-Lite master (rtl_tb_axil.svh) as
// tb_persist_rtl.sv. Every call is driven as start_overhead_v1 does it (start-first):
//   out_r (0x10/0x14) + size (0x1c, 32-bit words) + ap_start, then the data on in1 / in2, poll ap_done, ap_continue
// Phases:
//   1. the C-sim job sequence as separate calls: 4096 / 64 / 0 / 4 / 1 lines, each to its own out address (+ a guard
//      line that must stay unwritten)
//   2. reset (ap_rst_n) while idle, then one call: the kernel works again
//   3. timing: no random stalls, N calls of L lines one after the other, each with the full handshake:
//        per call  = cycles for one whole call in this testbench (register accesses take a few cycles here, ~1 us
//                    each over PCIe on the card, so this is a lower bound)
//        start..done = cycles from the kernel's internal ap_start to its ap_done (data queued at ap_start): compare
//                    with the cycles/job of tb_persist_rtl.sv / tb_free_rtl.sv phase 3
// Prints "RTLSIM PASS" or "RTLSIM FAIL n".
//   make rtlsim-push
`timescale 1ns / 1ps
module tb_push_rtl;
    localparam logic [63:0] BASE = 64'h0000_1000_0000_0000 + 64'h1f_6000_0000;   // HOSTB + a host physical address
    localparam logic [5:0] R_CTRL = 6'h00, R_OUT_LO = 6'h10, R_OUT_HI = 6'h14, R_SIZE = 6'h1c;
    localparam logic [31:0] AP_START = 32'h1, AP_DONE = 32'h2, AP_IDLE = 32'h4, AP_CONTINUE = 32'h10;

    `include "rtl_tb_common.svh"
    `include "rtl_tb_axil.svh"

    // one v1 call: args + ap_start, then the data (queued for the stream sources), ap_done poll, ap_continue
    task automatic call(logic [63:0] out, int lines, ref logic [511:0] a[$], ref logic [511:0] b[$]);
        logic [31:0] st;
        int t = 0;
        axil_write(R_OUT_LO, out[31:0]);
        axil_write(R_OUT_HI, out[63:32]);
        axil_write(R_SIZE, lines * 16);
        axil_write(R_CTRL, AP_START);
        for (int i = 0; i < lines; i++) begin q1.push_back(a[i]); q2.push_back(b[i]); end
        do begin axil_read(R_CTRL, st); t++; end while (!(st & AP_DONE) && t < 50000);
        if (!(st & AP_DONE)) begin errs++; $display("call of %0d lines: no ap_done", lines); end
        axil_write(R_CTRL, AP_CONTINUE);
    endtask

    // kernel-internal start..done, measured on the DUT's own handshake signals
    longint unsigned k_start = 0, k_sum = 0, k_calls = 0;
    logic k_busy = 0;
    always @(posedge clk) begin
        if (dut.ap_start && !k_busy) begin k_busy <= 1; k_start <= cyc; end
        if (k_busy && dut.ap_done) begin k_busy <= 0; k_sum <= k_sum + (cyc - k_start); k_calls <= k_calls + 1; end
    end

    vadd_push dut (
        .ap_clk(clk), .ap_rst_n(rst_n), .interrupt(),
        .in1_TDATA(d1), .in1_TVALID(v1), .in1_TREADY(r1),
        .in2_TDATA(d2), .in2_TVALID(v2), .in2_TREADY(r2),
        .m_axi_gmem2_AWVALID(awvalid), .m_axi_gmem2_AWREADY(awready), .m_axi_gmem2_AWADDR(awaddr),
        .m_axi_gmem2_AWID(), .m_axi_gmem2_AWLEN(awlen), .m_axi_gmem2_AWSIZE(awsize), .m_axi_gmem2_AWBURST(awburst),
        .m_axi_gmem2_AWLOCK(), .m_axi_gmem2_AWCACHE(), .m_axi_gmem2_AWPROT(), .m_axi_gmem2_AWQOS(),
        .m_axi_gmem2_AWREGION(), .m_axi_gmem2_AWUSER(),
        .m_axi_gmem2_WVALID(wvalid), .m_axi_gmem2_WREADY(wready), .m_axi_gmem2_WDATA(wdata),
        .m_axi_gmem2_WSTRB(wstrb), .m_axi_gmem2_WLAST(wlast), .m_axi_gmem2_WID(), .m_axi_gmem2_WUSER(),
        .m_axi_gmem2_ARVALID(arvalid), .m_axi_gmem2_ARREADY(1'b1), .m_axi_gmem2_ARADDR(araddr),
        .m_axi_gmem2_ARID(), .m_axi_gmem2_ARLEN(), .m_axi_gmem2_ARSIZE(), .m_axi_gmem2_ARBURST(),
        .m_axi_gmem2_ARLOCK(), .m_axi_gmem2_ARCACHE(), .m_axi_gmem2_ARPROT(), .m_axi_gmem2_ARQOS(),
        .m_axi_gmem2_ARREGION(), .m_axi_gmem2_ARUSER(),
        .m_axi_gmem2_RVALID(1'b0), .m_axi_gmem2_RREADY(), .m_axi_gmem2_RDATA('0), .m_axi_gmem2_RLAST(1'b0),
        .m_axi_gmem2_RID(1'b0), .m_axi_gmem2_RUSER(1'b0), .m_axi_gmem2_RRESP(2'b00),
        .m_axi_gmem2_BVALID(bvalid), .m_axi_gmem2_BREADY(bready), .m_axi_gmem2_BRESP(2'b00),
        .m_axi_gmem2_BID(1'b0), .m_axi_gmem2_BUSER(1'b0),
        .s_axi_control_AWVALID(c_awvalid), .s_axi_control_AWREADY(c_awready), .s_axi_control_AWADDR(c_awaddr),
        .s_axi_control_WVALID(c_wvalid), .s_axi_control_WREADY(c_wready), .s_axi_control_WDATA(c_wdata),
        .s_axi_control_WSTRB(4'hF),
        .s_axi_control_ARVALID(c_arvalid), .s_axi_control_ARREADY(c_arready), .s_axi_control_ARADDR(c_araddr),
        .s_axi_control_RVALID(c_rvalid), .s_axi_control_RREADY(1'b1), .s_axi_control_RDATA(c_rdata),
        .s_axi_control_RRESP(c_rresp),
        .s_axi_control_BVALID(c_bvalid), .s_axi_control_BREADY(1'b1), .s_axi_control_BRESP(c_bresp));

    // ------------------------------------------------------------------ test
    int jobs[5] = '{4096, 64, 0, 4, 1};
    initial begin
        logic [511:0] a[$], b[$], r[$];
        logic [31:0] st;
        longint unsigned nxt, at;
        repeat (20) @(posedge clk);
        rst_n = 1;
        repeat (5) @(posedge clk);

        // ---- phase 1: the job sequence as separate calls, each to its own address
        nxt = 0;
        for (int j = 0; j < 5; j++) begin
            int bad = 0;
            at = BASE + nxt * 64;
            nxt += jobs[j] + 1;   // + a guard line
            a.delete(); b.delete(); r.delete();
            for (int i = 0; i < jobs[j]; i++) begin
                a.push_back(rnd_line());
                b.push_back(rnd_line());
                r.push_back(vadd(a[i], b[i]));
            end
            call(at, jobs[j], a, b);
            for (int i = 0; i < jobs[j]; i++)
                if (!mem.exists((at >> 6) + i) || mem[(at >> 6) + i] != r[i]) bad++;
            if (mem.exists((at >> 6) + jobs[j])) begin errs++; $display("job %0d wrote past its end", j); end
            if (bad) begin errs++; $display("job %0d: %0d of %0d lines wrong", j, bad, jobs[j]); end
            else $display("job %0d: %0d lines ok (ap_start .. ap_done .. ap_continue)", j, jobs[j]);
        end
        if (q1.size() || q2.size() || v1 || v2) begin errs++; $display("streams not drained"); end
        if (beats != 4096 + 64 + 4 + 1) begin errs++; $display("%0d beats written, expected %0d", beats, 4096 + 64 + 4 + 1); end
        axil_read(R_CTRL, st);
        if (!(st & AP_IDLE)) begin errs++; $display("phase 1: not idle at the end (ctrl %h)", st); end

        // ---- phase 2: reset while idle, then one call
        repeat (10) @(posedge clk);
        rst_n = 0;
        repeat (10) @(posedge clk);
        rst_n = 1;
        repeat (5) @(posedge clk);
        mem.delete();
        a.delete(); b.delete();
        a.push_back(rnd_line());
        b.push_back(rnd_line());
        call(BASE + 4096, 1, a, b);
        if (!mem.exists((BASE + 4096) >> 6) || mem[(BASE + 4096) >> 6] != vadd(a[0], b[0])) begin
            errs++; $display("phase 2: call after reset wrong");
        end else $display("phase 2: call after reset ok");

        // ---- phase 3: timing, no stalls, N calls of L lines one after the other
        stalls = 0;
        begin
            int L[3] = '{1, 16, 256};
            int N = 20;
            for (int s = 0; s < 3; s++) begin
                longint unsigned c0, k0, kn;
                a.delete(); b.delete();
                for (int i = 0; i < L[s]; i++) begin a.push_back(rnd_line()); b.push_back(rnd_line()); end
                repeat (5) @(posedge clk);
                c0 = cyc;
                k0 = k_sum;
                kn = k_calls;
                for (int n = 0; n < N; n++) call(BASE, L[s], a, b);
                @(posedge clk);
                $display("phase 3: %0d calls x %0d lines: %0.1f cycles/call in this testbench, start..done %0.1f cycles (%0d for data, %0.1f overhead)",
                         N, L[s], real'(cyc - c0) / N, real'(k_sum - k0) / (k_calls - kn), L[s],
                         real'(k_sum - k0) / (k_calls - kn) - L[s]);
            end
        end

        if (errs) $display("RTLSIM FAIL %0d", errs);
        else $display("RTLSIM PASS");
        $finish;
    end
    initial begin
        #5ms;
        $display("RTLSIM FAIL global timeout");
        $finish;
    end
endmodule
