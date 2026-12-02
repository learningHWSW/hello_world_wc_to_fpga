// pir_bypass_hub: the bypass BAR's single AXI4 slave, fanning writes out to the 8 push windows by address.
//
// Replaces the SmartConnect 1 -> 8 (sc_bypass). SmartConnect serializes every switch of the write path from one
// slave to another (~167 ns per switch at 250 / 200 MHz, simulated; 8 CPU threads interleaving their windows line
// by line fell to 0.38 GB/s, 0.5 GB/s measured on the card). The hub is one slave for the whole 16 MB, so no such
// switch exists: one line per cycle into any mix of windows.
//
//   writes : AW and W queues (4 entries) -> dispatch in order: window p = awaddr[23:21] (2 MB per window); the
//            burst's AW and its W beats go into window p's output queues (4 entries each, registered outputs).
//            The hub answers B itself when a burst's last beat is dispatched (in order, OKAY); the windows' own B
//            responses are accepted and dropped. Posted-write semantics: everything dispatched to a window
//            reaches it in order; a window that holds off (WREADY low) stalls the hub, as it stalled the
//            SmartConnect.
//   reads  : one at a time (window registers; status only): AR to window p, its R beats back to the slave port.
// Single clock (the window clock); the bypass clock conversion stays in a SmartConnect 1 -> 1 in front.
`timescale 1ns/1ps
`default_nettype none
module pir_bypass_hub #(
    parameter IDW = 4,
    parameter NPE = 8
) (
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF s_axi:m0_axi:m1_axi:m2_axi:m3_axi:m4_axi:m5_axi:m6_axi:m7_axi, ASSOCIATED_RESET aresetn" *)
    input  wire            aclk,
    input  wire            aresetn,

    input  wire [IDW-1:0]  s_axi_awid,
    input  wire [63:0]     s_axi_awaddr,
    input  wire [7:0]      s_axi_awlen,
    input  wire [2:0]      s_axi_awsize,
    input  wire [1:0]      s_axi_awburst,
    input  wire            s_axi_awvalid,
    output wire            s_axi_awready,
    input  wire [511:0]    s_axi_wdata,
    input  wire [63:0]     s_axi_wstrb,
    input  wire            s_axi_wlast,
    input  wire            s_axi_wvalid,
    output wire            s_axi_wready,
    output wire [IDW-1:0]  s_axi_bid,
    output wire [1:0]      s_axi_bresp,
    output wire            s_axi_bvalid,
    input  wire            s_axi_bready,
    input  wire [IDW-1:0]  s_axi_arid,
    input  wire [63:0]     s_axi_araddr,
    input  wire [7:0]      s_axi_arlen,
    input  wire [2:0]      s_axi_arsize,
    input  wire [1:0]      s_axi_arburst,
    input  wire            s_axi_arvalid,
    output wire            s_axi_arready,
    output reg  [IDW-1:0]  s_axi_rid,
    output reg  [511:0]    s_axi_rdata,
    output reg  [1:0]      s_axi_rresp,
    output reg             s_axi_rlast,
    output reg             s_axi_rvalid,
    input  wire            s_axi_rready,

`define HUB_MPORT(n) \
    output wire [IDW-1:0]  m``n``_axi_awid, \
    output wire [63:0]     m``n``_axi_awaddr, \
    output wire [7:0]      m``n``_axi_awlen, \
    output wire [2:0]      m``n``_axi_awsize, \
    output wire [1:0]      m``n``_axi_awburst, \
    output wire            m``n``_axi_awvalid, \
    input  wire            m``n``_axi_awready, \
    output wire [511:0]    m``n``_axi_wdata, \
    output wire [63:0]     m``n``_axi_wstrb, \
    output wire            m``n``_axi_wlast, \
    output wire            m``n``_axi_wvalid, \
    input  wire            m``n``_axi_wready, \
    input  wire [IDW-1:0]  m``n``_axi_bid, \
    input  wire [1:0]      m``n``_axi_bresp, \
    input  wire            m``n``_axi_bvalid, \
    output wire            m``n``_axi_bready, \
    output wire [IDW-1:0]  m``n``_axi_arid, \
    output wire [63:0]     m``n``_axi_araddr, \
    output wire [7:0]      m``n``_axi_arlen, \
    output wire [2:0]      m``n``_axi_arsize, \
    output wire [1:0]      m``n``_axi_arburst, \
    output wire            m``n``_axi_arvalid, \
    input  wire            m``n``_axi_arready, \
    input  wire [IDW-1:0]  m``n``_axi_rid, \
    input  wire [511:0]    m``n``_axi_rdata, \
    input  wire [1:0]      m``n``_axi_rresp, \
    input  wire            m``n``_axi_rlast, \
    input  wire            m``n``_axi_rvalid, \
    output wire            m``n``_axi_rready
    `HUB_MPORT(0), `HUB_MPORT(1), `HUB_MPORT(2), `HUB_MPORT(3),
    `HUB_MPORT(4), `HUB_MPORT(5), `HUB_MPORT(6), `HUB_MPORT(7)
);
`undef HUB_MPORT
    wire rst = !aresetn;
    localparam AWW = IDW + 64 + 8;                 // {id, addr, len}
    localparam WW  = 512 + 64 + 1;                 // {last, strb, data}

    // ------------------------------------------------------------------ input queues
    wire [AWW-1:0] awq_dout; wire awq_dvalid, awq_full; wire [2:0] awq_cnt_u; wire awq_pop;
    ppw_fifo #(.W(AWW), .LOG(2)) u_awq (.clk(aclk), .rst(rst), .push(s_axi_awvalid && s_axi_awready),
        .din({s_axi_awid, s_axi_awaddr, s_axi_awlen}), .pop(awq_pop),
        .dout(awq_dout), .dvalid(awq_dvalid), .count(awq_cnt_u), .full(awq_full));
    assign s_axi_awready = !awq_full;
    wire [WW-1:0] wq_dout; wire wq_dvalid, wq_full; wire [2:0] wq_cnt_u; wire wq_pop;
    ppw_fifo #(.W(WW), .LOG(2)) u_wq (.clk(aclk), .rst(rst), .push(s_axi_wvalid && s_axi_wready),
        .din({s_axi_wlast, s_axi_wstrb, s_axi_wdata}), .pop(wq_pop),
        .dout(wq_dout), .dvalid(wq_dvalid), .count(wq_cnt_u), .full(wq_full));
    assign s_axi_wready = !wq_full;

    wire [IDW-1:0] h_id   = awq_dout[AWW-1 -: IDW];
    wire [63:0]    h_addr = awq_dout[8 +: 64];
    wire [7:0]     h_len  = awq_dout[7:0];
    wire [2:0]     h_p    = h_addr[23:21];
    wire           h_last = wq_dout[WW-1];

    // ------------------------------------------------------------------ per-window output queues
    wire [NPE-1:0] oaw_full, ow_full, oaw_dvalid, ow_dvalid, oaw_pop, ow_pop;
    wire [AWW-1:0] oaw_dout [0:NPE-1];
    wire [WW-1:0]  ow_dout  [0:NPE-1];
    reg  [NPE-1:0] oaw_push, ow_push;
    wire [NPE-1:0] m_awready, m_wready;
    genvar g;
    generate for (g = 0; g < NPE; g = g + 1) begin : g_out
        wire [2:0] c1, c2;
        ppw_fifo #(.W(AWW), .LOG(2)) u_oaw (.clk(aclk), .rst(rst), .push(oaw_push[g]), .din(awq_dout),
            .pop(oaw_pop[g]), .dout(oaw_dout[g]), .dvalid(oaw_dvalid[g]), .count(c1), .full(oaw_full[g]));
        ppw_fifo #(.W(WW), .LOG(2)) u_ow (.clk(aclk), .rst(rst), .push(ow_push[g]), .din(wq_dout),
            .pop(ow_pop[g]), .dout(ow_dout[g]), .dvalid(ow_dvalid[g]), .count(c2), .full(ow_full[g]));
        assign oaw_pop[g] = oaw_dvalid[g] && m_awready[g];
        assign ow_pop[g]  = ow_dvalid[g]  && m_wready[g];
    end endgenerate

    // ------------------------------------------------------------------ dispatch (in order, one beat per cycle)
    // B responses the hub owes, in order
    wire [IDW-1:0] bq_dout; wire bq_dvalid, bq_full; wire [4:0] bq_cnt_u;
    reg            bq_push;
    ppw_fifo #(.W(IDW), .LOG(4)) u_bq (.clk(aclk), .rst(rst), .push(bq_push), .din(h_id),
        .pop(s_axi_bvalid && s_axi_bready), .dout(bq_dout), .dvalid(bq_dvalid), .count(bq_cnt_u), .full(bq_full));
    assign s_axi_bid = bq_dout;
    assign s_axi_bresp = 2'b00;
    assign s_axi_bvalid = bq_dvalid;

    reg aw_sent;                                   // the head burst's AW is already in its window's queue
    wire aw_go = awq_dvalid && !aw_sent && !oaw_full[h_p];
    wire aw_ok = aw_sent || aw_go;
    wire w_go  = awq_dvalid && aw_ok && wq_dvalid && !ow_full[h_p] && !(wq_dout[WW-1] && bq_full);
    assign wq_pop  = w_go;
    assign awq_pop = w_go && h_last;
    integer i;
    always @(*) begin
        for (i = 0; i < NPE; i = i + 1) begin
            oaw_push[i] = aw_go && (h_p == i);
            ow_push[i]  = w_go  && (h_p == i);
        end
        bq_push = w_go && h_last;
    end
    always @(posedge aclk) begin
        if (rst) aw_sent <= 1'b0;
        else if (w_go && h_last) aw_sent <= 1'b0;
        else if (aw_go) aw_sent <= 1'b1;
    end

    // ------------------------------------------------------------------ reads: one at a time
    reg            rd_busy, ar_out;
    reg  [2:0]     rd_p;
    reg  [IDW-1:0] rd_id;
    reg  [63:0]    rd_addr;
    reg  [7:0]     rd_len;
    wire [NPE-1:0] m_arready, m_rvalid, m_rlast;
    wire [511:0]   m_rdata [0:NPE-1];
    wire [1:0]     m_rresp [0:NPE-1];
    assign s_axi_arready = !rd_busy;
    wire r_take = rd_busy && !ar_out && m_rvalid[rd_p] && (!s_axi_rvalid || s_axi_rready);
    always @(posedge aclk) begin
        if (rst) begin
            rd_busy <= 1'b0; ar_out <= 1'b0; s_axi_rvalid <= 1'b0; s_axi_rlast <= 1'b0;
        end else begin
            if (s_axi_arvalid && s_axi_arready) begin
                rd_busy <= 1'b1; ar_out <= 1'b1;
                rd_p <= s_axi_araddr[23:21]; rd_id <= s_axi_arid; rd_addr <= s_axi_araddr; rd_len <= s_axi_arlen;
            end
            if (ar_out && m_arready[rd_p]) ar_out <= 1'b0;
            if (s_axi_rvalid && s_axi_rready) s_axi_rvalid <= 1'b0;
            if (r_take) begin
                s_axi_rvalid <= 1'b1;
                s_axi_rdata  <= m_rdata[rd_p];
                s_axi_rresp  <= m_rresp[rd_p];
                s_axi_rlast  <= m_rlast[rd_p];
                s_axi_rid    <= rd_id;
                if (m_rlast[rd_p]) rd_busy <= 1'b0;
            end
        end
    end

    // ------------------------------------------------------------------ master ports
`define HUB_MCONN(n) \
    assign m``n``_axi_awid    = oaw_dout[n][AWW-1 -: IDW]; \
    assign m``n``_axi_awaddr  = oaw_dout[n][8 +: 64]; \
    assign m``n``_axi_awlen   = oaw_dout[n][7:0]; \
    assign m``n``_axi_awsize  = 3'd6; \
    assign m``n``_axi_awburst = 2'b01; \
    assign m``n``_axi_awvalid = oaw_dvalid[n]; \
    assign m_awready[n]       = m``n``_axi_awready; \
    assign m``n``_axi_wdata   = ow_dout[n][511:0]; \
    assign m``n``_axi_wstrb   = ow_dout[n][575:512]; \
    assign m``n``_axi_wlast   = ow_dout[n][WW-1]; \
    assign m``n``_axi_wvalid  = ow_dvalid[n]; \
    assign m_wready[n]        = m``n``_axi_wready; \
    assign m``n``_axi_bready  = 1'b1; \
    assign m``n``_axi_arid    = rd_id; \
    assign m``n``_axi_araddr  = rd_addr; \
    assign m``n``_axi_arlen   = rd_len; \
    assign m``n``_axi_arsize  = 3'd6; \
    assign m``n``_axi_arburst = 2'b01; \
    assign m``n``_axi_arvalid = ar_out && (rd_p == n); \
    assign m_arready[n]       = m``n``_axi_arready; \
    assign m_rvalid[n]        = m``n``_axi_rvalid; \
    assign m_rlast[n]         = m``n``_axi_rlast; \
    assign m_rdata[n]         = m``n``_axi_rdata; \
    assign m_rresp[n]         = m``n``_axi_rresp; \
    assign m``n``_axi_rready  = r_take && (rd_p == n);
    `HUB_MCONN(0) `HUB_MCONN(1) `HUB_MCONN(2) `HUB_MCONN(3)
    `HUB_MCONN(4) `HUB_MCONN(5) `HUB_MCONN(6) `HUB_MCONN(7)
`undef HUB_MCONN
endmodule
`default_nettype wire
