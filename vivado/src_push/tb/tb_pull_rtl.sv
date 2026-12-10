// xsim RTL test of vadd_pull (make rtlsim-pull): calls as start_overhead_v3 makes them (in1 / in2 / out / size +
// ap_start, ap_done poll, ap_continue), the inputs read from a memory model that answers each read burst after a
// fixed delay (a PCIe read round trip). Phase 1: random stalls everywhere, results checked. Phase 2: reset, one
// call. Phase 3: no stalls, a 1.5 us read delay: cycles from ap_start to ap_done, i.e. whether the kernel keeps
// both inputs streaming at one line per cycle with that many reads in flight.
`timescale 1ns / 1ps

// AXI4 read slave for one m_axi port: a sparse memory (line address -> 512 bits), bursts answered in order after
// `lat` cycles, random stalls on AR and R when `stalls` is set
module tb_rd_slave (
    input  wire          clk,
    input  wire          rst_n,
    input  wire          stalls,
    input  wire [31:0]   lat,
    input  wire          arvalid,
    output logic         arready,
    input  wire [63:0]   araddr,
    input  wire [7:0]    arlen,
    input  wire [2:0]    arsize,
    input  wire [1:0]    arburst,
    output logic         rvalid,
    input  wire          rready,
    output logic [511:0] rdata,
    output logic         rlast
);
    logic [511:0] mem[longint unsigned];
    typedef struct { longint unsigned line; int n; longint unsigned due; } req_t;
    req_t q[$];
    int beat = 0, errs = 0, max_out = 0;
    longint unsigned cyc = 0, bursts = 0;
    always @(posedge clk) begin
        cyc++;
        if (!rst_n) begin
            rvalid <= 0; arready <= 0; rlast <= 0;
            q.delete();
            beat = 0;
        end else begin
            arready <= !stalls || $urandom % 3 != 0;
            if (arvalid && arready) begin
                if (arsize != 3'd6 || arburst != 2'b01) begin errs++; $display("AR size %0d burst %0d", arsize, arburst); end
                if (araddr[5:0] != 0) begin errs++; $display("AR %h not 64 B aligned", araddr); end
                if ((araddr & 64'hFFF) + (arlen + 1) * 64 > 4096) begin errs++; $display("AR %h len %0d crosses 4 KB", araddr, arlen); end
                q.push_back('{araddr >> 6, arlen + 1, cyc + lat});
                bursts++;
                if (q.size() > max_out) max_out = q.size();
            end
            if (rvalid && rready) begin
                beat++;
                if (beat == q[0].n) begin beat = 0; void'(q.pop_front()); end
            end
            if (!rvalid || rready) begin
                if (q.size() && q[0].due <= cyc && (!stalls || $urandom % 4 != 0)) begin
                    rvalid <= 1;
                    rdata  <= mem.exists(q[0].line + beat) ? mem[q[0].line + beat] : '0;
                    rlast  <= (beat == q[0].n - 1);
                end else rvalid <= 0;
            end
        end
    end
endmodule

module tb_pull_rtl;
    localparam logic [63:0] HOST = 64'h0000_1000_0000_0000 + 64'h1f_4000_0000;   // HOSTB + a host physical address
    localparam logic [63:0] IN1 = HOST, IN2 = HOST + 64'h1000_0000, OUT = HOST + 64'h2000_0000;
    localparam logic [5:0] R_CTRL = 6'h00, R_IN1 = 6'h10, R_IN2 = 6'h1c, R_OUT = 6'h28, R_SIZE = 6'h34;
    localparam logic [31:0] AP_START = 32'h1, AP_DONE = 32'h2, AP_IDLE = 32'h4, AP_CONTINUE = 32'h10;

    `include "rtl_tb_common.svh"
    `include "rtl_tb_axil.svh"

    logic [31:0] lat = 20;
    wire ar0v, ar0r, r0v, r0r, r0l, ar1v, ar1r, r1v, r1r, r1l;
    wire [63:0] ar0a, ar1a;  wire [7:0] ar0l, ar1l;  wire [2:0] ar0s, ar1s;  wire [1:0] ar0b, ar1b;
    wire [511:0] r0d, r1d;
    wire aw0v, w0v, aw1v, w1v;
    tb_rd_slave rd0 (.clk(clk), .rst_n(rst_n), .stalls(stalls), .lat(lat), .arvalid(ar0v), .arready(ar0r),
        .araddr(ar0a), .arlen(ar0l), .arsize(ar0s), .arburst(ar0b), .rvalid(r0v), .rready(r0r), .rdata(r0d), .rlast(r0l));
    tb_rd_slave rd1 (.clk(clk), .rst_n(rst_n), .stalls(stalls), .lat(lat), .arvalid(ar1v), .arready(ar1r),
        .araddr(ar1a), .arlen(ar1l), .arsize(ar1s), .arburst(ar1b), .rvalid(r1v), .rready(r1r), .rdata(r1d), .rlast(r1l));

`define RD_PORT(n, arv, arr, ara, arl, ars, arb, rv, rr, rd, rl, awv, wv) \
        .m_axi_gmem``n``_AWVALID(awv), .m_axi_gmem``n``_AWREADY(1'b1), .m_axi_gmem``n``_AWADDR(), \
        .m_axi_gmem``n``_AWID(), .m_axi_gmem``n``_AWLEN(), .m_axi_gmem``n``_AWSIZE(), .m_axi_gmem``n``_AWBURST(), \
        .m_axi_gmem``n``_AWLOCK(), .m_axi_gmem``n``_AWCACHE(), .m_axi_gmem``n``_AWPROT(), .m_axi_gmem``n``_AWQOS(), \
        .m_axi_gmem``n``_AWREGION(), .m_axi_gmem``n``_AWUSER(), \
        .m_axi_gmem``n``_WVALID(wv), .m_axi_gmem``n``_WREADY(1'b1), .m_axi_gmem``n``_WDATA(), \
        .m_axi_gmem``n``_WSTRB(), .m_axi_gmem``n``_WLAST(), .m_axi_gmem``n``_WID(), .m_axi_gmem``n``_WUSER(), \
        .m_axi_gmem``n``_ARVALID(arv), .m_axi_gmem``n``_ARREADY(arr), .m_axi_gmem``n``_ARADDR(ara), \
        .m_axi_gmem``n``_ARID(), .m_axi_gmem``n``_ARLEN(arl), .m_axi_gmem``n``_ARSIZE(ars), \
        .m_axi_gmem``n``_ARBURST(arb), .m_axi_gmem``n``_ARLOCK(), .m_axi_gmem``n``_ARCACHE(), \
        .m_axi_gmem``n``_ARPROT(), .m_axi_gmem``n``_ARQOS(), .m_axi_gmem``n``_ARREGION(), .m_axi_gmem``n``_ARUSER(), \
        .m_axi_gmem``n``_RVALID(rv), .m_axi_gmem``n``_RREADY(rr), .m_axi_gmem``n``_RDATA(rd), \
        .m_axi_gmem``n``_RLAST(rl), .m_axi_gmem``n``_RID(1'b0), .m_axi_gmem``n``_RUSER(1'b0), \
        .m_axi_gmem``n``_RRESP(2'b00), .m_axi_gmem``n``_BVALID(1'b0), .m_axi_gmem``n``_BREADY(), \
        .m_axi_gmem``n``_BRESP(2'b00), .m_axi_gmem``n``_BID(1'b0), .m_axi_gmem``n``_BUSER(1'b0)
    vadd_pull dut (
        .ap_clk(clk), .ap_rst_n(rst_n), .interrupt(),
        `RD_PORT(0, ar0v, ar0r, ar0a, ar0l, ar0s, ar0b, r0v, r0r, r0d, r0l, aw0v, w0v),
        `RD_PORT(1, ar1v, ar1r, ar1a, ar1l, ar1s, ar1b, r1v, r1r, r1d, r1l, aw1v, w1v),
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
        .m_axi_gmem2_BID(1'b0), .m_axi_gmem2_BUSER(1'b0),
        .s_axi_control_AWVALID(c_awvalid), .s_axi_control_AWREADY(c_awready), .s_axi_control_AWADDR(c_awaddr),
        .s_axi_control_WVALID(c_wvalid), .s_axi_control_WREADY(c_wready), .s_axi_control_WDATA(c_wdata),
        .s_axi_control_WSTRB(4'hF),
        .s_axi_control_ARVALID(c_arvalid), .s_axi_control_ARREADY(c_arready), .s_axi_control_ARADDR(c_araddr),
        .s_axi_control_RVALID(c_rvalid), .s_axi_control_RREADY(1'b1), .s_axi_control_RDATA(c_rdata),
        .s_axi_control_RRESP(c_rresp),
        .s_axi_control_BVALID(c_bvalid), .s_axi_control_BREADY(1'b1), .s_axi_control_BRESP(c_bresp));
`undef RD_PORT

    always @(posedge clk) if (rst_n && (aw0v || w0v || aw1v || w1v)) begin errs++; $display("write on an input port"); end

    // kernel-internal start..done, on the DUT's own handshake signals
    longint unsigned k_start = 0, k_last = 0;
    logic k_busy = 0;
    always @(posedge clk) begin
        if (dut.ap_start && !k_busy) begin k_busy <= 1; k_start <= cyc; end
        if (k_busy && dut.ap_done) begin k_busy <= 0; k_last <= cyc - k_start; end
    end

    // one v3 call: addresses + size + ap_start, ap_done poll, ap_continue
    task automatic call(logic [63:0] in1, logic [63:0] in2, logic [63:0] out, int lines);
        logic [31:0] st;
        int t = 0;
        axil_write(R_IN1, in1[31:0]);      axil_write(R_IN1 + 4, in1[63:32]);
        axil_write(R_IN2, in2[31:0]);      axil_write(R_IN2 + 4, in2[63:32]);
        axil_write(R_OUT, out[31:0]);      axil_write(R_OUT + 4, out[63:32]);
        axil_write(R_SIZE, lines * 16);
        axil_write(R_CTRL, AP_START);
        do begin axil_read(R_CTRL, st); t++; end while (!(st & AP_DONE) && t < 200000);
        if (!(st & AP_DONE)) begin errs++; $display("call of %0d lines: no ap_done", lines); end
        axil_write(R_CTRL, AP_CONTINUE);
    endtask
    // fill in1 / in2 at their bases with random lines; check out = in1 + in2 and the guard line after it
    task automatic fill(logic [63:0] in1, logic [63:0] in2, int lines);
        for (int i = 0; i < lines; i++) begin
            rd0.mem[(in1 >> 6) + i] = rnd_line();
            rd1.mem[(in2 >> 6) + i] = rnd_line();
        end
    endtask
    task automatic check(logic [63:0] in1, logic [63:0] in2, logic [63:0] out, int lines, string what);
        int bad = 0;
        for (int i = 0; i < lines; i++)
            if (!mem.exists((out >> 6) + i) || mem[(out >> 6) + i] != vadd(rd0.mem[(in1 >> 6) + i], rd1.mem[(in2 >> 6) + i])) bad++;
        if (mem.exists((out >> 6) + lines)) begin errs++; $display("%s wrote past its end", what); end
        if (bad) begin errs++; $display("%s: %0d of %0d lines wrong", what, bad, lines); end
        else $display("%s: %0d lines ok", what, lines);
    endtask

    int jobs[5] = '{1024, 64, 0, 4, 1};
    initial begin
        repeat (20) @(posedge clk);
        rst_n = 1;
        repeat (5) @(posedge clk);

        // ---- phase 1: calls of several sizes, each at its own addresses, random stalls on every port
        for (int j = 0; j < 5; j++) begin
            logic [63:0] o;
            o = OUT + j * 64'h10_0000;
            fill(IN1 + j * 64'h10_0000, IN2 + j * 64'h10_0000, jobs[j]);
            call(IN1 + j * 64'h10_0000, IN2 + j * 64'h10_0000, o, jobs[j]);
            check(IN1 + j * 64'h10_0000, IN2 + j * 64'h10_0000, o, jobs[j], $sformatf("call %0d", j));
        end

        // ---- phase 2: reset while idle, then one call
        repeat (10) @(posedge clk);
        rst_n = 0;
        repeat (10) @(posedge clk);
        rst_n = 1;
        repeat (5) @(posedge clk);
        mem.delete();
        fill(IN1 + 64'h100_0000, IN2 + 64'h100_0000, 16);
        call(IN1 + 64'h100_0000, IN2 + 64'h100_0000, OUT + 64'h100_0000, 16);
        check(IN1 + 64'h100_0000, IN2 + 64'h100_0000, OUT + 64'h100_0000, 16, "phase 2: call after reset");

        // ---- phase 3: no stalls, reads answered after 1.5 us (300 cycles at 200 MHz): start..done per size
        stalls = 0;
        lat = 300;
        for (int s = 0; s < 3; s++) begin
            int L;
            logic [63:0] b;
            L = s == 0 ? 16 : s == 1 ? 256 : 4096;
            b = 64'h200_0000 * (s + 1);
            mem.delete();
            fill(IN1 + b, IN2 + b, L);
            rd0.max_out = 0;
            rd1.max_out = 0;
            call(IN1 + b, IN2 + b, OUT + b, L);
            check(IN1 + b, IN2 + b, OUT + b, L, $sformatf("phase 3: %0d lines", L));
            $display("phase 3: %0d lines, reads answered after %0d cycles: start..done %0d cycles = %0d + %0d for the data (%0.2f lines/cycle per input), up to %0d / %0d bursts in flight",
                     L, lat, k_last, lat, k_last - lat, real'(L) / (k_last - lat), rd0.max_out, rd1.max_out);
        end

        if (rd0.errs || rd1.errs) errs++;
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
