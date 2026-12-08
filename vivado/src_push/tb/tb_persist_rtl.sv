// RTL simulation of vadd_persist (the exported ap_ctrl_chain RTL, build/hls_vadd_persist/sol/impl/verilog), in xsim,
// with the same stream sources and AXI write slave as tb_free_rtl.sv (rtl_tb_common.svh), plus an AXI4-Lite master
// (rtl_tb_axil.svh) for s_axi_control (out_r 0x10/0x14, jobs_done 0x1c, ap_ctrl 0x00), driven as start_overhead_v2 does.
// Phases:
//   1. the C-sim sequence (tb_persist.cpp): out_r + ap_start once; jobs of 4096 / 64 / 0 / 4 / 1 lines queued back to
//      back (all written from out line 0, so the final image is all jobs applied in order); STOP header ->
//      ap_done; jobs_done = 5; ap_continue -> idle
//   2. a second execution (ap_start again, new out address): 1 job, STOP, jobs_done = 1
//   3. throughput: no random stalls, N back-to-back jobs of L lines in one execution -> cycles per job
//      (the same measurement as tb_free_rtl.sv phase 3, so the two kernels compare directly)
// Prints "RTLSIM PASS" or "RTLSIM FAIL n".
//   make rtlsim-persist
`timescale 1ns / 1ps
module tb_persist_rtl;
    localparam logic [31:0] STOP = 32'h53544f50;
    localparam logic [63:0] BASE = 64'h0000_1000_0000_0000 + 64'h1f_6000_0000;   // HOSTB + a host physical address
    localparam logic [5:0] R_CTRL = 6'h00, R_OUT_LO = 6'h10, R_OUT_HI = 6'h14, R_JOBS = 6'h1c;
    localparam logic [31:0] AP_START = 32'h1, AP_DONE = 32'h2, AP_IDLE = 32'h4, AP_CONTINUE = 32'h10;

    `include "rtl_tb_common.svh"

    `include "rtl_tb_axil.svh"

    task automatic start(logic [63:0] out);
        logic [31:0] st;
        int t = 0;
        axil_write(R_OUT_LO, out[31:0]);
        axil_write(R_OUT_HI, out[63:32]);
        axil_write(R_CTRL, AP_START);
        do begin axil_read(R_CTRL, st); t++; end while ((st & AP_IDLE) && t < 100);
        if (st & AP_IDLE) begin errs++; $display("ap_start: kernel still idle"); end
    endtask
    // STOP header, wait for ap_done, read jobs_done, ap_continue; returns jobs_done
    task automatic stop(output logic [31:0] jobs);
        logic [31:0] st;
        int t = 0;
        q1.push_back(header(0, STOP, 0));
        do begin axil_read(R_CTRL, st); t++; end while (!(st & AP_DONE) && t < 20000);
        if (!(st & AP_DONE)) begin errs++; $display("STOP: no ap_done"); end
        axil_read(R_JOBS, jobs);
        axil_write(R_CTRL, AP_CONTINUE);
        axil_read(R_CTRL, st);
        if (!(st & AP_IDLE) || (st & AP_DONE)) begin errs++; $display("after ap_continue: ctrl %h, not idle", st); end
    endtask

    vadd_persist dut (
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
    int jobs[5] = '{4096, 64, 0, 4, 1};   // longest first: every job leaves a visible part of the final image
    logic [511:0] expect_l[longint unsigned];
    initial begin
        logic [31:0] done;
        repeat (20) @(posedge clk);
        rst_n = 1;
        repeat (5) @(posedge clk);

        // ---- phase 1: one execution, the C-sim job sequence back to back, STOP
        start(BASE);
        for (int j = 0; j < 5; j++) begin
            q1.push_back(header(jobs[j], 0, 0));
            for (int i = 0; i < jobs[j]; i++) begin
                logic [511:0] a, b;   // (xelab 2023.2 crashes on a local initialized by a function call)
                a = rnd_line();
                b = rnd_line();
                q1.push_back(a);
                q2.push_back(b);
                expect_l[i] = vadd(a, b);   // later jobs overwrite earlier ones from line 0
            end
        end
        stop(done);
        begin
            int bad = 0;
            for (int i = 0; i < 4096; i++)
                if (!mem.exists((BASE >> 6) + i) || mem[(BASE >> 6) + i] != expect_l[i]) bad++;
            if (mem.exists((BASE >> 6) + 4096)) begin errs++; $display("phase 1: write past the longest job"); end
            if (bad) begin errs++; $display("phase 1: %0d of 4096 lines of the final image wrong", bad); end
            else $display("phase 1: final image of 5 jobs ok (4096 lines)");
        end
        if (done != 5) begin errs++; $display("phase 1: jobs_done %0d, want 5", done); end
        else $display("phase 1: STOP -> ap_done, jobs_done = 5");
        if (q1.size() || q2.size() || v1 || v2) begin errs++; $display("streams not drained"); end
        if (beats != 4096 + 64 + 4 + 1) begin errs++; $display("%0d beats written, expected %0d", beats, 4096 + 64 + 4 + 1); end

        // ---- phase 2: a second execution with a new out address
        mem.delete();
        start(BASE + 4096);
        begin
            logic [511:0] a, b;
            a = rnd_line();
            b = rnd_line();
            q1.push_back(header(1, 0, 0));
            q1.push_back(a);
            q2.push_back(b);
            stop(done);
            if (!mem.exists((BASE + 4096) >> 6) || mem[(BASE + 4096) >> 6] != vadd(a, b)) begin
                errs++; $display("phase 2 job wrong");
            end else if (done != 1) begin
                errs++; $display("phase 2: jobs_done %0d, want 1", done);
            end else $display("phase 2: second ap_start, 1 job ok, jobs_done = 1");
        end

        // ---- phase 3: per-job cycles, no stalls anywhere, N jobs of L lines back to back, one execution
        stalls = 0;
        start(BASE);
        begin
            int L[3] = '{1, 16, 256};
            int N = 20;
            for (int s = 0; s < 3; s++) begin
                longint unsigned c0, c1, b0;
                repeat (5) @(posedge clk);
                for (int n = 0; n < N; n++) begin
                    q1.push_back(header(L[s], 0, 0));
                    for (int i = 0; i < L[s]; i++) begin q1.push_back(rnd_line()); q2.push_back(rnd_line()); end
                end
                b0 = beats;
                c0 = cyc;
                wait (q1.size() == 0);
                while (beats - b0 < N * L[s] || bpend || bvalid) @(posedge clk);
                c1 = cyc;
                $display("phase 3: %0d jobs x %0d lines back to back: %0d cycles = %0.1f cycles/job (%0d for data, %0.1f overhead)",
                         N, L[s], c1 - c0, real'(c1 - c0) / N, L[s], real'(c1 - c0) / N - L[s]);
            end
        end
        stop(done);
        if (done != 60) begin errs++; $display("phase 3: jobs_done %0d, want 60", done); end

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
