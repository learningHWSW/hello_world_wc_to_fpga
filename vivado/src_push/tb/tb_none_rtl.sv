// xsim RTL test of vadd_none (make rtlsim-none): calls back to back (header + data, as start_overhead_v2 sends
// them), reset while idle, cycles per call. HLS cosim does not support ap_ctrl_none with m_axi, hence this testbench.
`timescale 1ns / 1ps
module tb_none_rtl;
    localparam logic [63:0] BASE = 64'h0000_1000_0000_0000 + 64'h1f_6000_0000;   // HOSTB + a host physical address

    `include "rtl_tb_common.svh"

    vadd_none dut (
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

    // one call: header {size in words, out} on in1, then the data on both streams
    task automatic call(logic [63:0] out, int lines, ref logic [511:0] a[$], ref logic [511:0] b[$]);
        q1.push_back(header(lines * 16, 0, out));
        for (int i = 0; i < lines; i++) begin q1.push_back(a[i]); q2.push_back(b[i]); end
    endtask

    // ------------------------------------------------------------------ test
    int lines[5] = '{256, 64, 0, 4, 1};   // tb_none.cpp's sizes in lines
    longint unsigned at[5];
    logic [511:0] A[5][$], B[5][$];
    initial begin
        longint unsigned nxt = 0;
        repeat (20) @(posedge clk);
        rst_n = 1;
        repeat (5) @(posedge clk);

        // ---- phase 1: all calls queued back to back, random stalls everywhere
        for (int j = 0; j < 5; j++) begin
            at[j] = BASE + nxt * 64;
            nxt += lines[j] + 1;   // + a guard line that must stay unwritten
            for (int i = 0; i < lines[j]; i++) begin
                logic [511:0] x, y;   // (xelab 2023.2 crashes on a local initialized by a function call)
                x = rnd_line();
                y = rnd_line();
                A[j].push_back(x);
                B[j].push_back(y);
            end
            call(at[j], lines[j], A[j], B[j]);
        end
        wait_line(at[4], 200000);
        for (int j = 0; j < 5; j++) begin
            int bad = 0;
            for (int i = 0; i < lines[j]; i++)
                if (!mem.exists((at[j] >> 6) + i) || mem[(at[j] >> 6) + i] != vadd(A[j][i], B[j][i])) bad++;
            if (mem.exists((at[j] >> 6) + lines[j])) begin errs++; $display("call %0d wrote past its end", j); end
            if (bad) begin errs++; $display("call %0d: %0d of %0d lines wrong", j, bad, lines[j]); end
            else $display("call %0d: %0d lines ok", j, lines[j]);
        end
        if (q1.size() || q2.size() || v1 || v2) begin errs++; $display("streams not drained"); end
        if (beats != 256 + 64 + 4 + 1) begin errs++; $display("%0d beats written, expected %0d", beats, 256 + 64 + 4 + 1); end

        // ---- phase 2: reset while idle; the kernel restarts by itself
        repeat (10) @(posedge clk);
        rst_n = 0;
        repeat (10) @(posedge clk);
        rst_n = 1;
        repeat (5) @(posedge clk);
        mem.delete();
        begin
            logic [511:0] a[$], b[$];
            logic [511:0] x, y;
            x = rnd_line();
            y = rnd_line();
            a.push_back(x);
            b.push_back(y);
            call(BASE + 4096, 1, a, b);
            wait_line(BASE + 4096, 20000);
            if (!mem.exists((BASE + 4096) >> 6) || mem[(BASE + 4096) >> 6] != vadd(x, y)) begin
                errs++; $display("phase 2: call after reset wrong");
            end else $display("phase 2: call after reset ok");
        end

        // ---- phase 3: cycles per call, no stalls, N calls of L lines one after the other (as tb_push_rtl.sv)
        stalls = 0;
        begin
            int L[3] = '{1, 16, 256};
            int N = 20;
            for (int s = 0; s < 3; s++) begin
                logic [511:0] a[$], b[$];
                longint unsigned c0, b0;
                for (int i = 0; i < L[s]; i++) begin a.push_back(rnd_line()); b.push_back(rnd_line()); end
                mem.delete();
                repeat (5) @(posedge clk);
                b0 = beats;
                c0 = cyc;
                for (int n = 0; n < N; n++) call(BASE + 64'h10000 * (n + 1), L[s], a, b);
                wait (q1.size() == 0);
                while (beats - b0 < N * L[s] || bpend || bvalid) @(posedge clk);
                $display("phase 3: %0d calls x %0d lines back to back: %0.1f cycles/call (%0d for data, %0.1f overhead)",
                         N, L[s], real'(cyc - c0) / N, L[s], real'(cyc - c0) / N - L[s]);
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
