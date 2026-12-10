// xsim system test of the FPGA input path (make rtlsim-sys, rtlsim-sys-gui), as the overhead bitstream wires it:
//
//   host writes --AXI4--> pir_bypass_hub --> push window 0 --AXIS--> vadd_push.in1   (v1: registers + ap_start)
//                                        \-> push window 1 --AXIS--> vadd_push.in2
//                                        \-> push window 2 --AXIS--> vadd_none.in1   (v2: header line, no registers)
//                                        \-> push window 3 --AXIS--> vadd_none.in2
//   vadd_push.out / vadd_none.out --m_axi--> memory models (always ready)
//
// The host side is driven like start_overhead_v1 / v2: per call the windows are soft-reset (untimed), then v1 writes
// out / size / ap_start over AXI-Lite and v2 one header line into window 2, then in1 / in2 go in 64-line (4 KiB)
// pieces, alternating windows; v1 then polls ap_done and writes ap_continue. Each 64 B line is one AXI write of one
// beat, as the XDMA bridge delivers a write-combined line.
//
// Not modeled: CPU, PCIe, XDMA, sc_bar (250 -> 200 MHz) and the host-memory path. The writer offers one line per
// cycle (12.8 GB/s at 200 MHz), so the rates printed are what the FPGA logic alone can take: a limit inside the hub,
// the windows or a kernel shows up here; one outside the FPGA logic does not.
// Plusargs: +gap=N (idle cycles after each line, to slow the writer), +shuffle=N (write order permuted in blocks of
// N lines, as write-combining buffers may drain out of order), +maxlines=N (largest call, lines per input),
// +burst=N (consecutive lines of a window merged into AXI bursts of up to N beats, never across 4 KB, as the PCIe
// side may merge lines into larger writes), +balign=1 (bursts also end at N-line boundaries), +hdrsep=1 (v2's header
// line always a burst of its own, as the CPU writes it on its own).
`timescale 1ns / 1ps

// AXI4 write slave with a sparse memory (one per kernel output), always ready
module tb_sys_mem (
    input  wire         clk,
    input  wire         rst_n,
    input  wire         awvalid,
    output wire         awready,
    input  wire [63:0]  awaddr,
    input  wire [7:0]   awlen,
    input  wire         wvalid,
    output wire         wready,
    input  wire [511:0] wdata,
    input  wire         wlast,
    output logic        bvalid,
    input  wire         bready
);
    assign awready = 1'b1;
    assign wready = 1'b1;
    logic [511:0] mem[longint unsigned];   // by line address
    longint unsigned aw_a[$];
    int aw_n[$];
    logic [511:0] w_d[$];
    int beat = 0, bpend = 0;
    longint unsigned beats = 0;
    always @(posedge clk) begin
        if (awvalid && awready) begin aw_a.push_back(awaddr >> 6); aw_n.push_back(awlen + 1); end
        if (wvalid && wready) w_d.push_back(wdata);
        while (aw_a.size() && w_d.size()) begin
            mem[aw_a[0] + beat] = w_d.pop_front();
            beats++;
            if (++beat == aw_n[0]) begin beat = 0; void'(aw_a.pop_front()); void'(aw_n.pop_front()); bpend++; end
        end
        if (bvalid && bready) bpend--;
        if (!bvalid || bready) bvalid <= bpend > 0;
        if (!rst_n) begin bvalid <= 0; bpend = 0; end
    end
endmodule

module tb_sys_rtl;
    localparam real NS = 5.0;                       // clk_win: 200 MHz (the bitstream's window / kernel clock)
    localparam logic [63:0] WIN = 64'h20_0000;       // 2 MB per window
    localparam logic [63:0] REGS = 64'h10_1000;      // window registers
    localparam logic [63:0] OUT1 = 64'h0000_1000_0000_0000 + 64'h1f_6000_0000;   // HOSTB + a host address
    localparam logic [63:0] OUT2 = OUT1 + 64'h400_0000;
    localparam logic [5:0] R_CTRL = 6'h00, R_OUT_LO = 6'h10, R_OUT_HI = 6'h14, R_SIZE = 6'h1c;
    localparam int CHUNK = 64;                       // lines per piece (host CHUNK = 4096 B)

    logic clk = 0, rst_n = 0;
    always #2.5 clk = ~clk;
    longint unsigned cyc = 0;
    always @(posedge clk) cyc++;
    int errs = 0;
    int ver = 0;                                     // version of the call in progress (for the waveform)
    int call_lines = 0;

    `include "rtl_tb_axil.svh"

    // ------------------------------------------------------------------ host writer -> hub s_axi
    typedef struct { logic [63:0] addr; logic [511:0] data; logic [63:0] strb; logic [7:0] len; logic last; } wr_t;
    wr_t aw_q[$], w_q[$];                            // AW: addr + len; W: data, strb, last
    logic        h_awvalid = 0, h_wvalid = 0, h_wlast = 0;
    logic [63:0] h_awaddr = 0, h_wstrb = 0;
    logic [7:0]  h_awlen = 0;
    logic [511:0] h_wdata = 0;
    wire         h_awready, h_wready, h_bvalid;
    int gap = 0, w_hold = 0;                         // W: one line per gap + 1 cycles at most
    longint unsigned n_aw = 0, n_w = 0;              // write bursts / beats taken by the hub
    always @(posedge clk) begin
        if (h_awvalid && h_awready) n_aw++;
        if (h_wvalid && h_wready) n_w++;
        if (h_awvalid && h_awready) h_awvalid <= 0;
        if (aw_q.size() && (!h_awvalid || h_awready)) begin
            automatic wr_t w = aw_q.pop_front();
            h_awaddr <= w.addr;
            h_awlen <= w.len;
            h_awvalid <= 1;
        end
        if (h_wvalid && h_wready) h_wvalid <= 0;
        if (w_hold) w_hold--;
        if (w_q.size() && (!h_wvalid || h_wready) && w_hold == 0) begin
            automatic wr_t w = w_q.pop_front();
            h_wdata <= w.data;
            h_wstrb <= w.strb;
            h_wlast <= w.last;
            h_wvalid <= 1;
            w_hold = gap;
        end
    end
    function automatic void put(wr_t w); w.len = 0; w.last = 1; aw_q.push_back(w); w_q.push_back(w); endfunction
    function automatic void put_burst(ref wr_t b[$]);   // consecutive lines of one window as one AXI burst
        wr_t a = b[0];
        a.len = b.size() - 1;
        aw_q.push_back(a);
        foreach (b[i]) begin wr_t w = b[i]; w.last = (i == b.size() - 1); w_q.push_back(w); end
    endfunction
    // "sfence": every queued write accepted by the hub
    task automatic drain();
        while (aw_q.size() || w_q.size() || h_awvalid || h_wvalid) @(posedge clk);
    endtask

    longint unsigned pos[4];                         // next stream line per window (host Windows::pos)
    function automatic wr_t line_wr(int p, logic [511:0] d);
        wr_t w;
        w.addr = p * WIN + (pos[p] % 16384) * 64;
        w.data = d;
        w.strb = '1;
        pos[p]++;
        return w;
    endfunction
    // window register write (64-bit, a full-width beat with that qword's strobes, as the bridge may deliver it)
    task automatic win_reg(int p, int off, logic [63:0] v);
        wr_t w;
        w.addr = p * WIN + REGS;
        w.data = '0;
        w.data[(off / 8) * 64 +: 64] = v;
        w.strb = '0;
        w.strb[(off / 8) * 8 +: 8] = 8'hFF;
        put(w);
    endtask
    task automatic win_reset(int p);   // host Windows::reset: spilling off, soft reset
        win_reg(p, 'h10, 0);
        win_reg(p, 'h00, 1);
        pos[p] = 0;
    endtask

    // ------------------------------------------------------------------ hub, windows, kernels
    wire [3:0]   m_awid [0:7];   wire [63:0]  m_awaddr [0:7]; wire [7:0]   m_awlen [0:7];
    wire [2:0]   m_awsize [0:7]; wire [1:0]   m_awburst [0:7]; wire        m_awvalid [0:7];
    wire         m_awready [0:7]; wire [511:0] m_wdata [0:7];  wire [63:0]  m_wstrb [0:7];
    wire         m_wlast [0:7];  wire         m_wvalid [0:7];  wire        m_wready [0:7];
    wire [3:0]   m_bid [0:7];    wire [1:0]   m_bresp [0:7];   wire        m_bvalid [0:7];
    wire         m_bready [0:7]; wire [3:0]   m_arid [0:7];    wire [63:0] m_araddr [0:7];
    wire [7:0]   m_arlen [0:7];  wire [2:0]   m_arsize [0:7];  wire [1:0]  m_arburst [0:7];
    wire         m_arvalid [0:7]; wire        m_arready [0:7]; wire [3:0]  m_rid [0:7];
    wire [511:0] m_rdata [0:7];  wire [1:0]   m_rresp [0:7];   wire        m_rlast [0:7];
    wire         m_rvalid [0:7]; wire         m_rready [0:7];
    for (genvar n = 4; n < 8; n++) begin : g_unused   // hub ports without a window
        assign m_awready[n] = 1'b1; assign m_wready[n] = 1'b1; assign m_bvalid[n] = 1'b0;
        assign m_bid[n] = '0; assign m_bresp[n] = '0; assign m_arready[n] = 1'b1; assign m_rvalid[n] = 1'b0;
        assign m_rid[n] = '0; assign m_rdata[n] = '0; assign m_rresp[n] = '0; assign m_rlast[n] = 1'b0;
    end

`define HUBC(n) \
    .m``n``_axi_awid(m_awid[n]), .m``n``_axi_awaddr(m_awaddr[n]), .m``n``_axi_awlen(m_awlen[n]), \
    .m``n``_axi_awsize(m_awsize[n]), .m``n``_axi_awburst(m_awburst[n]), .m``n``_axi_awvalid(m_awvalid[n]), \
    .m``n``_axi_awready(m_awready[n]), .m``n``_axi_wdata(m_wdata[n]), .m``n``_axi_wstrb(m_wstrb[n]), \
    .m``n``_axi_wlast(m_wlast[n]), .m``n``_axi_wvalid(m_wvalid[n]), .m``n``_axi_wready(m_wready[n]), \
    .m``n``_axi_bid(m_bid[n]), .m``n``_axi_bresp(m_bresp[n]), .m``n``_axi_bvalid(m_bvalid[n]), \
    .m``n``_axi_bready(m_bready[n]), .m``n``_axi_arid(m_arid[n]), .m``n``_axi_araddr(m_araddr[n]), \
    .m``n``_axi_arlen(m_arlen[n]), .m``n``_axi_arsize(m_arsize[n]), .m``n``_axi_arburst(m_arburst[n]), \
    .m``n``_axi_arvalid(m_arvalid[n]), .m``n``_axi_arready(m_arready[n]), .m``n``_axi_rid(m_rid[n]), \
    .m``n``_axi_rdata(m_rdata[n]), .m``n``_axi_rresp(m_rresp[n]), .m``n``_axi_rlast(m_rlast[n]), \
    .m``n``_axi_rvalid(m_rvalid[n]), .m``n``_axi_rready(m_rready[n])
    pir_bypass_hub #(.IDW(4), .NPE(8)) hub (
        .aclk(clk), .aresetn(rst_n),
        .s_axi_awid(4'd0), .s_axi_awaddr(h_awaddr), .s_axi_awlen(h_awlen), .s_axi_awsize(3'd6), .s_axi_awburst(2'b01),
        .s_axi_awvalid(h_awvalid), .s_axi_awready(h_awready),
        .s_axi_wdata(h_wdata), .s_axi_wstrb(h_wstrb), .s_axi_wlast(h_wlast), .s_axi_wvalid(h_wvalid),
        .s_axi_wready(h_wready), .s_axi_bid(), .s_axi_bresp(), .s_axi_bvalid(h_bvalid), .s_axi_bready(1'b1),
        .s_axi_arid(4'd0), .s_axi_araddr(64'd0), .s_axi_arlen(8'd0), .s_axi_arsize(3'd6), .s_axi_arburst(2'b01),
        .s_axi_arvalid(1'b0), .s_axi_arready(), .s_axi_rid(), .s_axi_rdata(), .s_axi_rresp(), .s_axi_rlast(),
        .s_axi_rvalid(), .s_axi_rready(1'b1),
        `HUBC(0), `HUBC(1), `HUBC(2), `HUBC(3), `HUBC(4), `HUBC(5), `HUBC(6), `HUBC(7));
`undef HUBC

    // window p's AXIS output
    wire [511:0] x_tdata [0:3];
    wire         x_tvalid [0:3], x_tready [0:3];
    wire         sp_valid [0:3];                    // spill master activity (must stay 0: spilling is off)
`define WINDOW(p) \
    wire sp_aw``p``, sp_w``p``, sp_ar``p``; \
    assign sp_valid[p] = sp_aw``p`` | sp_w``p`` | sp_ar``p``; \
    pir_push_window_bd #(.IDW(4)) w``p ( \
        .aclk(clk), .aresetn(rst_n), \
        .s_axi_awid(m_awid[p]), .s_axi_awaddr(m_awaddr[p]), .s_axi_awlen(m_awlen[p]), .s_axi_awsize(m_awsize[p]), \
        .s_axi_awburst(m_awburst[p]), .s_axi_awvalid(m_awvalid[p]), .s_axi_awready(m_awready[p]), \
        .s_axi_wdata(m_wdata[p]), .s_axi_wstrb(m_wstrb[p]), .s_axi_wlast(m_wlast[p]), .s_axi_wvalid(m_wvalid[p]), \
        .s_axi_wready(m_wready[p]), .s_axi_bid(m_bid[p]), .s_axi_bresp(m_bresp[p]), .s_axi_bvalid(m_bvalid[p]), \
        .s_axi_bready(m_bready[p]), .s_axi_arid(m_arid[p]), .s_axi_araddr(m_araddr[p]), .s_axi_arlen(m_arlen[p]), \
        .s_axi_arsize(m_arsize[p]), .s_axi_arburst(m_arburst[p]), .s_axi_arvalid(m_arvalid[p]), \
        .s_axi_arready(m_arready[p]), .s_axi_rid(m_rid[p]), .s_axi_rdata(m_rdata[p]), .s_axi_rresp(m_rresp[p]), \
        .s_axi_rlast(m_rlast[p]), .s_axi_rvalid(m_rvalid[p]), .s_axi_rready(m_rready[p]), \
        .m_axis_tdata(x_tdata[p]), .m_axis_tkeep(), .m_axis_tlast(), .m_axis_tvalid(x_tvalid[p]), \
        .m_axis_tready(x_tready[p]), \
        .m_axi_awaddr(), .m_axi_awlen(), .m_axi_awsize(), .m_axi_awburst(), .m_axi_awvalid(sp_aw``p``), \
        .m_axi_awready(1'b1), .m_axi_wdata(), .m_axi_wstrb(), .m_axi_wlast(), .m_axi_wvalid(sp_w``p``), \
        .m_axi_wready(1'b1), .m_axi_bresp(2'b00), .m_axi_bvalid(1'b0), .m_axi_bready(), .m_axi_araddr(), \
        .m_axi_arlen(), .m_axi_arsize(), .m_axi_arburst(), .m_axi_arvalid(sp_ar``p``), .m_axi_arready(1'b1), \
        .m_axi_rdata(512'd0), .m_axi_rresp(2'b00), .m_axi_rlast(1'b0), .m_axi_rvalid(1'b0), .m_axi_rready());
    `WINDOW(0) `WINDOW(1) `WINDOW(2) `WINDOW(3)
`undef WINDOW
    always @(posedge clk)
        for (int p = 0; p < 4; p++)
            if (rst_n && sp_valid[p]) begin errs++; $display("window %0d: spill traffic", p); end

    // kernel outputs -> memory models
    wire        k1_awvalid, k1_awready, k1_wvalid, k1_wready, k1_wlast, k1_bvalid, k1_bready, k1_arvalid;
    wire [63:0] k1_awaddr;  wire [7:0] k1_awlen;  wire [511:0] k1_wdata;
    wire        k2_awvalid, k2_awready, k2_wvalid, k2_wready, k2_wlast, k2_bvalid, k2_bready, k2_arvalid;
    wire [63:0] k2_awaddr;  wire [7:0] k2_awlen;  wire [511:0] k2_wdata;
    tb_sys_mem mem1 (.clk(clk), .rst_n(rst_n), .awvalid(k1_awvalid), .awready(k1_awready), .awaddr(k1_awaddr),
        .awlen(k1_awlen), .wvalid(k1_wvalid), .wready(k1_wready), .wdata(k1_wdata), .wlast(k1_wlast),
        .bvalid(k1_bvalid), .bready(k1_bready));
    tb_sys_mem mem2 (.clk(clk), .rst_n(rst_n), .awvalid(k2_awvalid), .awready(k2_awready), .awaddr(k2_awaddr),
        .awlen(k2_awlen), .wvalid(k2_wvalid), .wready(k2_wready), .wdata(k2_wdata), .wlast(k2_wlast),
        .bvalid(k2_bvalid), .bready(k2_bready));

    vadd_push v1 (
        .ap_clk(clk), .ap_rst_n(rst_n), .interrupt(),
        .in1_TDATA(x_tdata[0]), .in1_TVALID(x_tvalid[0]), .in1_TREADY(x_tready[0]),
        .in2_TDATA(x_tdata[1]), .in2_TVALID(x_tvalid[1]), .in2_TREADY(x_tready[1]),
        .m_axi_gmem2_AWVALID(k1_awvalid), .m_axi_gmem2_AWREADY(k1_awready), .m_axi_gmem2_AWADDR(k1_awaddr),
        .m_axi_gmem2_AWID(), .m_axi_gmem2_AWLEN(k1_awlen), .m_axi_gmem2_AWSIZE(), .m_axi_gmem2_AWBURST(),
        .m_axi_gmem2_AWLOCK(), .m_axi_gmem2_AWCACHE(), .m_axi_gmem2_AWPROT(), .m_axi_gmem2_AWQOS(),
        .m_axi_gmem2_AWREGION(), .m_axi_gmem2_AWUSER(),
        .m_axi_gmem2_WVALID(k1_wvalid), .m_axi_gmem2_WREADY(k1_wready), .m_axi_gmem2_WDATA(k1_wdata),
        .m_axi_gmem2_WSTRB(), .m_axi_gmem2_WLAST(k1_wlast), .m_axi_gmem2_WID(), .m_axi_gmem2_WUSER(),
        .m_axi_gmem2_ARVALID(k1_arvalid), .m_axi_gmem2_ARREADY(1'b1), .m_axi_gmem2_ARADDR(),
        .m_axi_gmem2_ARID(), .m_axi_gmem2_ARLEN(), .m_axi_gmem2_ARSIZE(), .m_axi_gmem2_ARBURST(),
        .m_axi_gmem2_ARLOCK(), .m_axi_gmem2_ARCACHE(), .m_axi_gmem2_ARPROT(), .m_axi_gmem2_ARQOS(),
        .m_axi_gmem2_ARREGION(), .m_axi_gmem2_ARUSER(),
        .m_axi_gmem2_RVALID(1'b0), .m_axi_gmem2_RREADY(), .m_axi_gmem2_RDATA('0), .m_axi_gmem2_RLAST(1'b0),
        .m_axi_gmem2_RID(1'b0), .m_axi_gmem2_RUSER(1'b0), .m_axi_gmem2_RRESP(2'b00),
        .m_axi_gmem2_BVALID(k1_bvalid), .m_axi_gmem2_BREADY(k1_bready), .m_axi_gmem2_BRESP(2'b00),
        .m_axi_gmem2_BID(1'b0), .m_axi_gmem2_BUSER(1'b0),
        .s_axi_control_AWVALID(c_awvalid), .s_axi_control_AWREADY(c_awready), .s_axi_control_AWADDR(c_awaddr),
        .s_axi_control_WVALID(c_wvalid), .s_axi_control_WREADY(c_wready), .s_axi_control_WDATA(c_wdata),
        .s_axi_control_WSTRB(4'hF),
        .s_axi_control_ARVALID(c_arvalid), .s_axi_control_ARREADY(c_arready), .s_axi_control_ARADDR(c_araddr),
        .s_axi_control_RVALID(c_rvalid), .s_axi_control_RREADY(1'b1), .s_axi_control_RDATA(c_rdata),
        .s_axi_control_RRESP(c_rresp),
        .s_axi_control_BVALID(c_bvalid), .s_axi_control_BREADY(1'b1), .s_axi_control_BRESP(c_bresp));

    vadd_none v2 (
        .ap_clk(clk), .ap_rst_n(rst_n),
        .in1_TDATA(x_tdata[2]), .in1_TVALID(x_tvalid[2]), .in1_TREADY(x_tready[2]),
        .in2_TDATA(x_tdata[3]), .in2_TVALID(x_tvalid[3]), .in2_TREADY(x_tready[3]),
        .m_axi_gmem2_AWVALID(k2_awvalid), .m_axi_gmem2_AWREADY(k2_awready), .m_axi_gmem2_AWADDR(k2_awaddr),
        .m_axi_gmem2_AWID(), .m_axi_gmem2_AWLEN(k2_awlen), .m_axi_gmem2_AWSIZE(), .m_axi_gmem2_AWBURST(),
        .m_axi_gmem2_AWLOCK(), .m_axi_gmem2_AWCACHE(), .m_axi_gmem2_AWPROT(), .m_axi_gmem2_AWQOS(),
        .m_axi_gmem2_AWREGION(), .m_axi_gmem2_AWUSER(),
        .m_axi_gmem2_WVALID(k2_wvalid), .m_axi_gmem2_WREADY(k2_wready), .m_axi_gmem2_WDATA(k2_wdata),
        .m_axi_gmem2_WSTRB(), .m_axi_gmem2_WLAST(k2_wlast), .m_axi_gmem2_WID(), .m_axi_gmem2_WUSER(),
        .m_axi_gmem2_ARVALID(k2_arvalid), .m_axi_gmem2_ARREADY(1'b1), .m_axi_gmem2_ARADDR(),
        .m_axi_gmem2_ARID(), .m_axi_gmem2_ARLEN(), .m_axi_gmem2_ARSIZE(), .m_axi_gmem2_ARBURST(),
        .m_axi_gmem2_ARLOCK(), .m_axi_gmem2_ARCACHE(), .m_axi_gmem2_ARPROT(), .m_axi_gmem2_ARQOS(),
        .m_axi_gmem2_ARREGION(), .m_axi_gmem2_ARUSER(),
        .m_axi_gmem2_RVALID(1'b0), .m_axi_gmem2_RREADY(), .m_axi_gmem2_RDATA('0), .m_axi_gmem2_RLAST(1'b0),
        .m_axi_gmem2_RID(1'b0), .m_axi_gmem2_RUSER(1'b0), .m_axi_gmem2_RRESP(2'b00),
        .m_axi_gmem2_BVALID(k2_bvalid), .m_axi_gmem2_BREADY(k2_bready), .m_axi_gmem2_BRESP(2'b00),
        .m_axi_gmem2_BID(1'b0), .m_axi_gmem2_BUSER(1'b0));

    always @(posedge clk)
        if (rst_n && (k1_arvalid || k2_arvalid)) begin errs++; $display("unexpected kernel read"); end

    // ------------------------------------------------------------------ per-call stall counters
    longint unsigned st_hub, st_win[4], st_krn[4];
    always @(posedge clk) begin
        if (h_wvalid && !h_wready) st_hub++;                                   // hub holds the writer off
        for (int p = 0; p < 4; p++) begin
            if (m_wvalid[p] && !m_wready[p]) st_win[p]++;                    // window p holds the hub off
            if (x_tvalid[p] && !x_tready[p]) st_krn[p]++;                    // window p has a line, kernel not taking it
        end
    end
    function automatic void clear_stalls();
        st_hub = 0;
        for (int p = 0; p < 4; p++) begin st_win[p] = 0; st_krn[p] = 0; end
    endfunction
    function automatic string stall_str(int p1, int p2);
        return $sformatf("hub %0d  win%0d %0d  win%0d %0d  kernel<-win%0d %0d  kernel<-win%0d %0d", st_hub, p1,
                         st_win[p1], p2, st_win[p2], p1, st_krn[p1], p2, st_krn[p2]);
    endfunction

    // ------------------------------------------------------------------ host calls
    int shuf = 1, burst = 1, balign = 0, hdrsep = 0;
    function automatic logic [511:0] rnd_line();
        logic [511:0] l;
        for (int k = 0; k < 16; k++) l[32*k +: 32] = $urandom;
        return l;
    endfunction
    function automatic logic [511:0] vadd(logic [511:0] a, logic [511:0] b);
        logic [511:0] s;
        for (int k = 0; k < 16; k++) s[32*k +: 32] = a[32*k +: 32] + b[32*k +: 32];
        return s;
    endfunction
    // the call's writes in host order (an optional header first, then 64-line pieces alternating w1 / w2),
    // permuted in blocks of `shuf` lines, then queued for the writer
    task automatic push_inputs(int w1, int w2, ref logic [511:0] a[$], ref logic [511:0] b[$], input bit hdr,
                               input logic [511:0] h);
        wr_t all[$];
        if (hdr) all.push_back(line_wr(w1, h));
        for (int off = 0; off < a.size(); off += CHUNK) begin
            for (int i = off; i < off + CHUNK && i < a.size(); i++) all.push_back(line_wr(w1, a[i]));
            for (int i = off; i < off + CHUNK && i < b.size(); i++) all.push_back(line_wr(w2, b[i]));
        end
        if (shuf > 1)
            for (int s = 0; s < all.size(); s += shuf) begin
                wr_t blk[$];
                for (int i = s; i < s + shuf && i < all.size(); i++) blk.push_back(all[i]);
                blk.shuffle();
                for (int i = 0; i < blk.size(); i++) all[s + i] = blk[i];
            end
        if (burst <= 1) foreach (all[i]) put(all[i]);
        else begin   // merge runs of consecutive lines of one window
            wr_t b[$];
            foreach (all[i]) begin
                bit merge = b.size() && b.size() < burst && all[i].addr == b[b.size() - 1].addr + 64 &&
                           all[i].addr[11:0] != 0 && !(balign && all[i].addr[6 +: 16] % burst == 0) &&
                           !(hdr && hdrsep && i == 1);
                if (!merge && b.size()) begin put_burst(b); b.delete(); end
                b.push_back(all[i]);
            end
            if (b.size()) put_burst(b);
        end
    endtask
    function automatic bit has(int k, longint unsigned line);   // output memory of kernel k (1 = v1, 2 = v2)
        return k == 1 ? mem1.mem.exists(line) : mem2.mem.exists(line);
    endfunction
    function automatic logic [511:0] get(int k, longint unsigned line);
        return k == 1 ? mem1.mem[line] : mem2.mem[line];
    endfunction
    task automatic wait_out(int k, logic [63:0] last);
        int t = 0;
        while (!has(k, last >> 6) && t < 2000000) begin @(posedge clk); t++; end
        if (t >= 2000000) begin errs++; $display("timeout waiting for the result at %h", last); end
    endtask
    task automatic check_out(int k, logic [63:0] base, ref logic [511:0] a[$], ref logic [511:0] b[$],
                             input string who);
        int bad = 0;
        for (int i = 0; i < a.size(); i++)
            if (!has(k, (base >> 6) + i) || get(k, (base >> 6) + i) != vadd(a[i], b[i])) bad++;
        if (has(k, (base >> 6) + a.size())) begin errs++; $display("%s wrote past its end", who); end
        if (bad) begin errs++; $display("%s: %0d of %0d lines wrong", who, bad, a.size()); end
    endtask
    function automatic real gbs(longint unsigned lines, longint unsigned cycles);
        return cycles ? lines * 64.0 / (cycles * NS) : 0.0;   // B / ns = GB/s
    endfunction
    function automatic string size_str(int lines);   // input size = in1 + in2
        longint unsigned b = 2 * lines * 64;
        if (b >= 1024 * 1024) return $sformatf("%0d MiB", b / (1024 * 1024));
        if (b >= 1024) return $sformatf("%0d KiB", b / 1024);
        return $sformatf("%0d B", b);
    endfunction

    task automatic call_v1(int L);
        logic [511:0] a[$], b[$];
        logic [31:0] st;
        longint unsigned t0, ts, tp, tr, td, te;
        for (int i = 0; i < L; i++) begin a.push_back(rnd_line()); b.push_back(rnd_line()); end
        win_reset(0); win_reset(1); drain();
        repeat (20) @(posedge clk);
        mem1.mem.delete();
        ver = 1; call_lines = L;
        clear_stalls();
        t0 = cyc;
        axil_write(R_OUT_LO, OUT1[31:0]);
        axil_write(R_OUT_HI, OUT1[63:32]);
        axil_write(R_SIZE, L * 16);
        axil_write(R_CTRL, 32'h1);                   // ap_start
        ts = cyc;
        push_inputs(0, 1, a, b, 0, '0);
        drain();
        tp = cyc;
        wait_out(1, OUT1 + (L - 1) * 64);
        tr = cyc;
        do axil_read(R_CTRL, st); while (!(st & 32'h2));
        td = cyc;
        axil_write(R_CTRL, 32'h10);                  // ap_continue
        te = cyc;
        ver = 0;
        check_out(1, OUT1, a, b, $sformatf("v1 %0d lines", L));
        $display("%9s | v1 | start %6d  push %7d  result %7d  done %7d  call %7d | push %6.2f GB/s | stalls: %s",
                 size_str(L), ts - t0, tp - t0, tr - t0, td - t0, te - t0, gbs(2 * L, tp - ts), stall_str(0, 1));
    endtask

    task automatic call_v2(int L);
        logic [511:0] a[$], b[$], h;
        longint unsigned t0, tp, tr;
        for (int i = 0; i < L; i++) begin a.push_back(rnd_line()); b.push_back(rnd_line()); end
        win_reset(2); win_reset(3); drain();
        repeat (20) @(posedge clk);
        mem2.mem.delete();
        h = '0;
        h[31:0] = L * 16;
        h[127:64] = OUT2;
        ver = 2; call_lines = L;
        clear_stalls();
        t0 = cyc;
        push_inputs(2, 3, a, b, 1, h);
        drain();
        tp = cyc;
        wait_out(2, OUT2 + (L - 1) * 64);
        tr = cyc;
        ver = 0;
        check_out(2, OUT2, a, b, $sformatf("v2 %0d lines", L));
        $display("%9s | v2 |                push %7d  result %7d                | push %6.2f GB/s | stalls: %s",
                 size_str(L), tp - t0, tr - t0, gbs(2 * L + 1, tp - t0), stall_str(2, 3));
    endtask

    // ------------------------------------------------------------------ test
    int sizes[9] = '{1, 4, 16, 32, 64, 256, 1024, 4096, 16384};   // lines per input (host SIZES: 64 B .. 1 MiB)
    initial begin
        automatic int maxlines = 16384;
        void'($value$plusargs("gap=%d", gap));
        void'($value$plusargs("shuffle=%d", shuf));
        void'($value$plusargs("maxlines=%d", maxlines));
        void'($value$plusargs("burst=%d", burst));
        void'($value$plusargs("balign=%d", balign));
        void'($value$plusargs("hdrsep=%d", hdrsep));
        repeat (20) @(posedge clk);
        rst_n = 1;
        repeat (20) @(posedge clk);
        $display("system sim: hub + windows 0-3 + vadd_push (v1) + vadd_none (v2), 200 MHz; writer: 1 line per %0d cycle(s)%s%s",
                 gap + 1, shuf > 1 ? $sformatf(", order shuffled in blocks of %0d", shuf) : "",
                 burst > 1 ? $sformatf(", bursts of up to %0d lines%s%s", burst, string'(balign ? " (aligned)" : ""),
                                       string'(hdrsep ? ", header alone" : "")) : "");
        $display("cycles from the call's start (t0); push GB/s = lines into the hub / push time (v1 from ap_start on)");
        $display("stalls (cycles): hub = writer held off, winN = window N held the hub off, kernel<-winN = line waiting for the kernel");
        foreach (sizes[s]) begin
            if (sizes[s] > maxlines) break;
            call_v1(sizes[s]);
            call_v2(sizes[s]);
        end
        if (w0.u.errors || w1.u.errors || w2.u.errors || w3.u.errors) begin
            errs++; $display("window errors: %b %b %b %b", w0.u.errors, w1.u.errors, w2.u.errors, w3.u.errors);
        end
        $display("hub took %0d write bursts, %0d beats (%0.2f beats per burst)", n_aw, n_w, real'(n_w) / n_aw);
        if (errs) $display("RTLSIM FAIL %0d", errs);
        else $display("RTLSIM PASS");
        $finish;
    end
endmodule
