// RTL simulation of vadd_free (the exported ap_ctrl_none RTL, build/hls_vadd_free/sol/impl/verilog), in xsim.
// Vitis HLS cosim refuses ap_ctrl_none designs with an m_axi port [COSIM 212-345], so this drives the RTL itself:
//   - two AXI4-Stream sources (in1: headers + data, in2: data) with random TVALID gaps
//   - an AXI4 write slave with random AWREADY / WREADY / BVALID delays, storing every beat in a sparse memory and
//     checking AXI rules (64 B beats, INCR, no 4 KB crossing, full strobes, WLAST on the last beat, no reads)
// Phases:
//   1. the C-sim sequence (tb_free.cpp): STAT, jobs of 4096 / 64 / 0 / 4 / 1 lines queued back to back (the
//      kernel must restart by itself after every job: no ap_start exists), STAT; addresses above 4 GB as on the card
//   2. reset (ap_rst_n) while idle: the job counter must restart at 0, and the kernel must run again by itself
//   3. throughput: no random stalls, N back-to-back jobs of L lines -> cycles per job (the per-job overhead)
// Prints "RTLSIM PASS" or "RTLSIM FAIL n".
//   make rtlsim-free
`timescale 1ns / 1ps
module tb_free_rtl;
    localparam logic [31:0] STAT = 32'h54415453;
    localparam logic [63:0] BASE = 64'h0000_1000_0000_0000 + 64'h1f_6000_0000;   // HOSTB + a host physical address
    localparam logic [511:0] UNWRITTEN = '0;

    `include "rtl_tb_common.svh"

    vadd_free dut (
        .ap_clk(clk), .ap_rst_n(rst_n),
        .in1_TDATA(d1), .in1_TVALID(v1), .in1_TREADY(r1),
        .in2_TDATA(d2), .in2_TVALID(v2), .in2_TREADY(r2),
        .m_axi_gmem2_AWVALID(awvalid), .m_axi_gmem2_AWREADY(awready), .m_axi_gmem2_AWADDR(awaddr),
        .m_axi_gmem2_AWID(), .m_axi_gmem2_AWLEN(awlen), .m_axi_gmem2_AWSIZE(awsize), .m_axi_gmem2_AWBURST(awburst),
        .m_axi_gmem2_AWLOCK(), .m_axi_gmem2_AWCACHE(), .m_axi_gmem2_AWPROT(), .m_axi_gmem2_AWQOS(),
        .m_axi_gmem2_AWREGION(), .m_axi_gmem2_AWUSER(),
        .m_axi_gmem2_WVALID(wvalid), .m_axi_gmem2_WREADY(wready), .m_axi_gmem2_WDATA(wdata),
        .m_axi_gmem2_WSTRB(wstrb), .m_axi_gmem2_WLAST(wlast), .m_axi_gmem2_WID(), .m_axi_gmem2_WUSER(),
        .m_axi_gmem2_ARVALID(arvalid), .m_axi_gmem2_ARREADY(1'b1), .m_axi_gmem2_ARADDR(araddr),
        .m_axi_gmem2_ARID(), .m_axi_gmem2_ARLEN(arlen), .m_axi_gmem2_ARSIZE(arsize), .m_axi_gmem2_ARBURST(arburst),
        .m_axi_gmem2_ARLOCK(), .m_axi_gmem2_ARCACHE(), .m_axi_gmem2_ARPROT(), .m_axi_gmem2_ARQOS(),
        .m_axi_gmem2_ARREGION(), .m_axi_gmem2_ARUSER(),
        .m_axi_gmem2_RVALID(1'b0), .m_axi_gmem2_RREADY(rready), .m_axi_gmem2_RDATA('0), .m_axi_gmem2_RLAST(1'b0),
        .m_axi_gmem2_RID(1'b0), .m_axi_gmem2_RUSER(1'b0), .m_axi_gmem2_RRESP(2'b00),
        .m_axi_gmem2_BVALID(bvalid), .m_axi_gmem2_BREADY(bready), .m_axi_gmem2_BRESP(2'b00),
        .m_axi_gmem2_BID(1'b0), .m_axi_gmem2_BUSER(1'b0));

    task automatic check_stat(logic [63:0] addr, int want, string what);
        logic [511:0] s = mem.exists(addr >> 6) ? mem[addr >> 6] : UNWRITTEN;
        if (s[31:0] != STAT || s[63:32] != want || s[511:64] != 0) begin
            errs++;
            $display("%s: STAT line magic %h jobs %0d (want %0d)", what, s[31:0], s[63:32], want);
        end else $display("%s: STAT ok, jobs = %0d", what, want);
    endtask

    // ------------------------------------------------------------------ test
    int jobs[5] = '{4096, 64, 0, 4, 1};
    longint unsigned at[5];
    logic [511:0] ref_q[$];   // expected lines of all jobs, job j from ref_at[j]
    int ref_at[5];
    initial begin
        longint unsigned nxt;
        repeat (20) @(posedge clk);
        rst_n = 1;
        repeat (5) @(posedge clk);

        // ---- phase 1: C-sim sequence, all jobs queued back to back
        q1.push_back(header(0, STAT, BASE));
        nxt = 2;
        for (int j = 0; j < 5; j++) begin
            at[j] = BASE + nxt * 64;
            nxt += jobs[j] + 1;   // + a guard line that must stay unwritten
            q1.push_back(header(jobs[j], 0, at[j]));
            ref_at[j] = ref_q.size();
            for (int i = 0; i < jobs[j]; i++) begin
                logic [511:0] a, b;   // (xelab 2023.2 crashes on a local initialized by a function call)
                a = rnd_line();
                b = rnd_line();
                q1.push_back(a);
                q2.push_back(b);
                ref_q.push_back(vadd(a, b));
            end
        end
        q1.push_back(header(0, STAT, BASE + 64));
        wait_line(BASE + 64, 200000);
        check_stat(BASE, 0, "phase 1 first STAT");
        check_stat(BASE + 64, 5, "phase 1 last STAT");
        for (int j = 0; j < 5; j++) begin
            int bad = 0;
            for (int i = 0; i < jobs[j]; i++)
                if (!mem.exists((at[j] >> 6) + i) || mem[(at[j] >> 6) + i] != ref_q[ref_at[j] + i]) bad++;
            if (mem.exists((at[j] >> 6) + jobs[j])) begin errs++; $display("job %0d wrote past its end", j); end
            if (bad) begin errs++; $display("job %0d: %0d of %0d lines wrong", j, bad, jobs[j]); end
            else $display("job %0d: %0d lines ok", j, jobs[j]);
        end
        if (q1.size() || q2.size() || v1 || v2) begin errs++; $display("streams not drained"); end
        if (beats != 2 + 4096 + 64 + 4 + 1) begin errs++; $display("%0d beats written, expected %0d", beats, 2 + 4096 + 64 + 4 + 1); end

        // ---- phase 2: reset while idle; the kernel restarts by itself and its job counter is 0 again
        repeat (10) @(posedge clk);
        rst_n = 0;
        repeat (10) @(posedge clk);
        rst_n = 1;
        repeat (5) @(posedge clk);
        mem.delete();
        begin
            logic [511:0] a, b;
            a = rnd_line();
            b = rnd_line();
            q1.push_back(header(1, 0, BASE + 4096));
            q1.push_back(a);
            q2.push_back(b);
            q1.push_back(header(0, STAT, BASE));
            wait_line(BASE, 20000);
            check_stat(BASE, 1, "phase 2 after reset");
            if (!mem.exists((BASE + 4096) >> 6) || mem[(BASE + 4096) >> 6] != vadd(a, b)) begin
                errs++; $display("phase 2 job wrong");
            end
        end

        // ---- phase 3: per-job cycles, no stalls anywhere, N jobs of L lines back to back
        stalls = 0;
        begin
            int L[3] = '{1, 16, 256};
            int N = 20;
            for (int s = 0; s < 3; s++) begin
                longint unsigned c0, c1, b0;
                mem.delete();
                repeat (5) @(posedge clk);
                for (int n = 0; n < N; n++) begin
                    q1.push_back(header(L[s], 0, BASE + 64'h10000 * (n + 1)));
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
