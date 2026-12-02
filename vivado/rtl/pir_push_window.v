// pir_push_window.v -- bridge-mode PIR input for one protoxl PE (Option 2: CPU push, no doorbell, no credit).
//
//   CPU --WC 64 B lines (any order)--> PCIe BAR --XDMA AXI bridge--> [s_axi]  this module  [m_axis] --> protoxl
//                                                                               |   ^
//                                                                  [m_axi] spill ring in HBM
//
// The CPU streams PIR as full 64 B lines to a 1 MB address window that it walks linearly and wraps. Write-
// combining buffers may drain out of order, so:
//   [A] Reorder: lines land in a RB_LINES-entry buffer indexed by address, with a valid bit per 32 B half and a
//       lap tag. Lines are released strictly in address order. A write whose slot still holds an unreleased
//       line (previous lap) is held off with WREADY low.
//   [B] Elastic store with HBM spill: in ONCHIP mode released lines go to a small on-chip FIFO (absorbs short
//       kernel stalls); when it is full the mode switches to SPILL and new lines go to a ring in HBM. The output
//       drains the on-chip FIFO, then the ring; once every spilled line has been delivered the mode switches
//       back. On-chip lines are always older than spilled ones, so the output stays in PIR order without any
//       run bookkeeping.
//   [C] Output: lines as AXIS beats (TKEEP all ones, TLAST 0). An iteration ends with a marker beat (TLAST 1,
//       TKEEP 0, no data) once the output has emitted the line count the CPU recorded for that iteration.
//
// The CPU never reads anything and there is no doorbell or credit: the module sees every write and every
// consumed beat. Backpressure reaches the CPU only when the on-chip FIFO and the HBM ring are both full.
//
// s_axi address map (offsets within this PE's 2 MB window; only addr[20:0] is decoded):
//   0x00_0000 .. 0x0F_FFFF  data: line n of the stream goes to offset (n % 16384) * 64
//   0x10_0000 .. 0x10_0FFF  end table: iteration i writes one 64 B line at 0x10_0000 + (i % 64) * 64:
//                           bytes 0-7 = stream line count at the end of iteration i, bytes 8-11 = i + 1
//   0x10_1000 .. 0x10_1FFF  registers (64-bit, full-qword writes):
//       0x00 CTRL        RW  bit 0: soft reset of the stream state (pulse; only while idle)
//                            bit 1: discard mode (link test): lines are accepted, reordered and counted in
//                                   LINES_IN, then dropped; nothing reaches the kernel. Soft-reset when leaving it.
//       0x08 SPILL_BASE  RW  HBM byte address of the spill ring (4 KB aligned)
//       0x10 SPILL_LOG   RW  log2 of the ring size in lines (>= 6); below 6 disables spilling
//       0x40 LINES_IN    R   lines released in order into [B]
//       0x48 LINES_OUT   R   data lines emitted on m_axis
//       0x50 SPILLED     R   lines written to the HBM ring
//       0x58 STATE       R   bit 0 mode (1 = SPILL), bits 31:16 on-chip count, bits 63:32 mode switches
//       0x60 ERRORS      R   bit 0 partial-half strobe, bit 1 end before data, bit 2 unmapped write
//       0x68 ITERS       R   iterations ended (markers emitted)

`timescale 1ns/1ps
`default_nettype none

// First-word-fall-through FIFO; the memory uses a registered read (block RAM / URAM friendly).
module ppw_fifo #(parameter W = 8, parameter LOG = 4) (
    input  wire         clk,
    input  wire         rst,
    input  wire         push,
    input  wire [W-1:0] din,
    input  wire         pop,
    output reg  [W-1:0] dout,
    output reg          dvalid,
    output wire [LOG:0] count,      // entries held, including dout
    output wire         full
);
    reg [W-1:0] mem [0:(1<<LOG)-1];
    reg [LOG:0] wp, rp;
    wire [LOG:0] ram_cnt = wp - rp;
    wire ram_empty = (ram_cnt == 0);
    wire load = (!dvalid || pop) && !ram_empty;
    assign count = ram_cnt + (dvalid ? 1'b1 : 1'b0);
    assign full  = (ram_cnt == (1 << LOG));
    always @(posedge clk) begin
        if (push && !full) mem[wp[LOG-1:0]] <= din;
        if (load) dout <= mem[rp[LOG-1:0]];
    end
    always @(posedge clk) begin
        if (rst) begin
            wp <= 0; rp <= 0; dvalid <= 1'b0;
        end else begin
            if (push && !full) wp <= wp + 1'b1;
            if (load) rp <= rp + 1'b1;
            if (load) dvalid <= 1'b1; else if (pop) dvalid <= 1'b0;
        end
    end
endmodule

module pir_push_window #(
    parameter IDW      = 4,     // s_axi ID width
    parameter RB_LOG   = 9,     // reorder buffer: 512 lines (32 KB)
    parameter OC_LOG   = 9,     // on-chip FIFO: 512 lines (32 KB, block RAM); longer stalls go to HBM
    parameter PF_LOG   = 7,     // spill read prefetch: 128 lines (two 4 KB bursts)
    parameter SWB_LOG  = 7,     // spill write buffer: 128 lines
    parameter IDLE_FLUSH = 32   // flush a partial spill burst after this many idle cycles
) (
    input  wire              clk,
    input  wire              rstn,

    // AXI4 slave from the PCIe bridge (512-bit)
    input  wire [IDW-1:0]    s_awid,
    input  wire [63:0]       s_awaddr,
    input  wire [7:0]        s_awlen,
    input  wire [2:0]        s_awsize,
    input  wire [1:0]        s_awburst,
    input  wire              s_awvalid,
    output wire              s_awready,
    input  wire [511:0]      s_wdata,
    input  wire [63:0]       s_wstrb,
    input  wire              s_wlast,
    input  wire              s_wvalid,
    output wire              s_wready,
    output wire [IDW-1:0]    s_bid,
    output wire [1:0]        s_bresp,
    output wire              s_bvalid,
    input  wire              s_bready,
    input  wire [IDW-1:0]    s_arid,
    input  wire [63:0]       s_araddr,
    input  wire [7:0]        s_arlen,
    input  wire [2:0]        s_arsize,
    input  wire [1:0]        s_arburst,
    input  wire              s_arvalid,
    output wire              s_arready,
    output reg  [IDW-1:0]    s_rid,
    output reg  [511:0]      s_rdata,
    output wire [1:0]        s_rresp,
    output reg               s_rlast,
    output reg               s_rvalid,
    input  wire              s_rready,

    // AXI4-Stream to the protoxl kernel
    output reg  [511:0]      m_axis_tdata,
    output reg  [63:0]       m_axis_tkeep,
    output reg               m_axis_tlast,
    output reg               m_axis_tvalid,
    input  wire              m_axis_tready,

    // AXI4 master to HBM (spill ring)
    output reg  [63:0]       m_awaddr,
    output reg  [7:0]        m_awlen,
    output wire [2:0]        m_awsize,
    output wire [1:0]        m_awburst,
    output reg               m_awvalid,
    input  wire              m_awready,
    output wire [511:0]      m_wdata,
    output wire [63:0]       m_wstrb,
    output wire              m_wlast,
    output wire              m_wvalid,
    input  wire              m_wready,
    input  wire [1:0]        m_bresp,
    input  wire              m_bvalid,
    output wire              m_bready,
    output reg  [63:0]       m_araddr,
    output reg  [7:0]        m_arlen,
    output wire [2:0]        m_arsize,
    output wire [1:0]        m_arburst,
    output reg               m_arvalid,
    input  wire              m_arready,
    input  wire [511:0]      m_rdata,
    input  wire [1:0]        m_rresp,
    input  wire              m_rlast,
    input  wire              m_rvalid,
    output wire              m_rready
);
    localparam RB       = 1 << RB_LOG;
    localparam OC_DEPTH = 1 << OC_LOG;
    localparam PF_DEPTH = 1 << PF_LOG;
    localparam DATA_LOG = 14;                 // 1 MB data window = 16384 lines
    localparam TAG_W    = DATA_LOG - RB_LOG;
    localparam CW       = 48;                 // line counters

    wire rst_n_only = !rstn;
    reg  srst;                                // soft reset pulse (CTRL bit 0)
    reg  discard;                             // CTRL bit 1: drop released lines (PCIe write-bandwidth test)
    wire rst = rst_n_only | srst;

    // ------------------------------------------------------------------ registers
    reg [63:0] spill_base;
    reg [5:0]  spill_log;
    reg [2:0]  errors;
    reg [CW-1:0] lines_in, lines_out, spilled_total;
    reg [31:0] switches;
    reg [31:0] iters_done;

    // ================================================================== [A] write side + reorder
    // AW queue (FWFT) so write data can stream back to back.
    wire [IDW+64+8+3-1:0] awq_dout;
    wire awq_dvalid, awq_full;
    wire [2:0] awq_cnt_unused;
    reg  awq_pop;
    ppw_fifo #(.W(IDW+64+8+3), .LOG(2)) u_awq (
        .clk(clk), .rst(rst_n_only), .push(s_awvalid && s_awready),
        .din({s_awid, s_awaddr, s_awlen, s_awsize}), .pop(awq_pop),
        .dout(awq_dout), .dvalid(awq_dvalid), .count(awq_cnt_unused), .full(awq_full));
    assign s_awready = !awq_full;
    wire [IDW-1:0] aw_id   = awq_dout[IDW+64+8+3-1 -: IDW];
    wire [63:0]    aw_addr = awq_dout[64+8+3-1 -: 64];
    wire [7:0]     aw_len  = awq_dout[8+3-1 -: 8];
    wire [2:0]     aw_size = awq_dout[2:0];

    // Write beats are taken into a 4-entry FIFO first, so s_wready is a flop (FIFO not full) instead of the
    // decode of the reorder-buffer state: that combinational WREADY was the critical path into the SmartConnect.
    wire [512+64:0] wq_dout;
    wire wq_dvalid, wq_full;
    wire [2:0] wq_cnt_unused;
    wire w_take;                              // the head beat is consumed this cycle
    ppw_fifo #(.W(512+64+1), .LOG(2)) u_wq (
        .clk(clk), .rst(rst_n_only), .push(s_wvalid && s_wready), .din({s_wlast, s_wstrb, s_wdata}),
        .pop(w_take), .dout(wq_dout), .dvalid(wq_dvalid), .count(wq_cnt_unused), .full(wq_full));
    assign s_wready = !wq_full;
    wire         w_valid = wq_dvalid;
    wire [511:0] w_data  = wq_dout[511:0];
    wire [63:0]  w_strb  = wq_dout[575:512];
    wire         wq_last = wq_dout[576];
    reg [7:0] wbeat;                          // beat index within the current burst

    // ---- Stage D (decode): address arithmetic only, gated by queue-full flags (no reorder-buffer state).
    wire [20:0] d_boff = (aw_addr[20:0] & ~((21'd1 << aw_size) - 21'd1)) + ({13'd0, wbeat} << aw_size);
    wire d_wr_lo = &w_strb[31:0];
    wire d_wr_hi = &w_strb[63:32];
    // decoded beat: {qword full-strobe flags(8), last, id, in_data, in_end, in_reg, partial, wr_lo, wr_hi,
    //                line(DATA_LOG), e_idx(6)}
    localparam DQ_CW = 8 + 1 + IDW + 6 + DATA_LOG + 6;
    wire [7:0] d_qw;
    genvar gq;
    generate for (gq = 0; gq < 8; gq = gq + 1) begin : g_qw
        assign d_qw[gq] = &w_strb[gq*8 +: 8];
    end endgenerate
    wire [DQ_CW-1:0] d_ctrl = {d_qw, wq_last, aw_id,
                               (d_boff[20] == 1'b0), (d_boff[20:12] == 9'h100), (d_boff[20:12] == 9'h101),
                               ((|w_strb[31:0] && !d_wr_lo) || (|w_strb[63:32] && !d_wr_hi)), d_wr_lo, d_wr_hi,
                               d_boff[DATA_LOG+5:6], d_boff[11:6]};
    wire dq_full;
    wire d_fire = awq_dvalid && w_valid && !dq_full;
    assign w_take = d_fire;

    // ---- Decoded-beat queue: control fields in a FWFT FIFO (registered head, ~30 bits); the 512-bit data and
    // strobes in a plain register array read at the head index, so a commit-side stall moves pointers only.
    wire [DQ_CW-1:0] c_ctrl;
    wire c_dvalid;
    wire [2:0] dq_cnt_unused;
    wire c_fire;
    ppw_fifo #(.W(DQ_CW), .LOG(2)) u_dq (
        .clk(clk), .rst(rst_n_only), .push(d_fire), .din(d_ctrl), .pop(c_fire),
        .dout(c_ctrl), .dvalid(c_dvalid), .count(dq_cnt_unused), .full(dq_full));
    // The data array mirrors u_dq: 4 RAM entries + the registered head = 5 beats in flight at most.
    reg [511:0] dd_data [0:7];
    reg [2:0]   dd_wp, dd_rp;
    always @(posedge clk) begin
        if (d_fire) dd_data[dd_wp] <= w_data;
        if (rst_n_only) begin dd_wp <= 3'd0; dd_rp <= 3'd0; end
        else begin
            if (d_fire) dd_wp <= dd_wp + 3'd1;
            if (c_fire) dd_rp <= dd_rp + 3'd1;
        end
    end

    // ---- Stage C (commit) fields, all from registers.
    wire [7:0] c_qw = c_ctrl[DQ_CW-1 -: 8];
    wire c_last_i = c_ctrl[DQ_CW-9];
    wire [IDW-1:0] c_id = c_ctrl[DQ_CW-10 -: IDW];
    wire in_data  = c_ctrl[DATA_LOG+6+5];
    wire in_end   = c_ctrl[DATA_LOG+6+4];
    wire in_reg   = c_ctrl[DATA_LOG+6+3];
    wire partial  = c_ctrl[DATA_LOG+6+2];
    wire wr_lo    = c_ctrl[DATA_LOG+6+1];
    wire wr_hi    = c_ctrl[DATA_LOG+6+0];
    wire [DATA_LOG-1:0] w_line = c_ctrl[DATA_LOG+5:6];
    wire [5:0]    c_eidx  = c_ctrl[5:0];
    wire [511:0]  c_data  = dd_data[dd_rp];
    wire [RB_LOG-1:0]   w_slot = w_line[RB_LOG-1:0];
    wire [TAG_W-1:0]    w_tag  = w_line[DATA_LOG-1:RB_LOG];

    // Reorder buffer: two 256-bit halves, per-half valid, per-slot lap tag.
    reg [255:0] rb_lo [0:RB-1];
    reg [255:0] rb_hi [0:RB-1];
    reg [RB-1:0] v_lo, v_hi;
    reg [TAG_W-1:0] rb_tag [0:RB-1];

    // End table: 64 entries.
    reg [63:0] end_valid;
    reg [CW-1:0] end_line [0:63];
    reg [31:0]   end_tag  [0:63];
    wire [5:0]   e_idx = c_eidx;
    wire [31:0]  e_tag_in = c_data[95:64];
    reg  [31:0]  next_iter;                   // iteration whose end the output waits for
    reg          end_clear;                   // output stage consumed entry next_iter % 64 this cycle

    // Release-side signals used by the write-side conflict check.
    reg  [DATA_LOG-1:0] rel_line;
    wire [RB_LOG-1:0]   rel_slot = rel_line[RB_LOG-1:0];
    wire                rel_issue;

    wire slot_busy  = v_lo[w_slot] | v_hi[w_slot];
    wire data_block = (slot_busy && rb_tag[w_slot] != w_tag) ||          // previous lap not released yet
                      (wr_lo && v_lo[w_slot]) || (wr_hi && v_hi[w_slot]) ||
                      (rel_issue && rel_slot == w_slot);                  // being released this cycle
    // In discard mode end entries are accepted and dropped (no lines reach the output, so none could complete).
    // The tag check is registered: computed for the head beat each cycle and used the next, so an end-table write
    // takes one extra cycle (once per iteration) and the 32-bit compare is off the write-enable path. Safe because
    // between the check and the write the entry can only be cleared (end_clear, checked live below) -- the only
    // other writer of the end table is this commit, whose fire resets the check.
    reg  end_chk_q;
    wire end_tag_ok = !(end_valid[e_idx] && end_tag[e_idx] != e_tag_in);
    always @(posedge clk) begin
        if (rst || c_fire) end_chk_q <= 1'b0;
        else               end_chk_q <= c_dvalid && in_end && end_tag_ok;
    end
    wire end_block  = !discard && (!end_chk_q || (end_clear && next_iter[5:0] == e_idx));
    wire w_block    = (in_data && data_block) || (in_end && end_block);
    wire w_fire = c_dvalid && !w_block;       // commit the head beat
    assign c_fire = w_fire;
    wire w_last = c_last_i;

    // B queue
    wire [IDW-1:0] bq_dout;
    wire bq_dvalid, bq_full;
    wire [4:0] bq_cnt_unused;
    ppw_fifo #(.W(IDW), .LOG(4)) u_bq (
        .clk(clk), .rst(rst_n_only), .push(w_fire && w_last), .din(c_id),
        .pop(s_bvalid && s_bready), .dout(bq_dout), .dvalid(bq_dvalid), .count(bq_cnt_unused), .full(bq_full));
    assign s_bid = bq_dout;
    assign s_bresp = 2'b00;
    assign s_bvalid = bq_dvalid;
    // B entries are pushed at commit. Bursts between AW acceptance and their B entry: AW queue (5 incl. head) +
    // decoded queue (5 beats, so at most 5 burst ends) = 10 <= 17 (B queue incl. head), so a B entry always has room.

    always @(*) awq_pop = d_fire && wq_last;

    always @(posedge clk) begin
        if (rst_n_only) wbeat <= 8'd0;
        else if (d_fire) wbeat <= wq_last ? 8'd0 : wbeat + 8'd1;
    end

    // Data writes into the reorder buffer.
    always @(posedge clk) begin
        if (w_fire && in_data) begin
            if (wr_lo) rb_lo[w_slot] <= c_data[255:0];
            if (wr_hi) rb_hi[w_slot] <= c_data[511:256];
            if (wr_lo || wr_hi) rb_tag[w_slot] <= w_tag;
        end
    end
    always @(posedge clk) begin
        if (rst) begin
            v_lo <= {RB{1'b0}};
            v_hi <= {RB{1'b0}};
        end else begin
            if (rel_issue) begin
                v_lo[rel_slot] <= 1'b0;
                v_hi[rel_slot] <= 1'b0;
            end
            if (w_fire && in_data) begin       // never the slot being released (data_block)
                if (wr_lo) v_lo[w_slot] <= 1'b1;
                if (wr_hi) v_hi[w_slot] <= 1'b1;
            end
        end
    end

    // End-table writes.
    always @(posedge clk) begin
        if (w_fire && in_end) begin
            end_line[e_idx] <= c_data[CW-1:0];
            end_tag[e_idx]  <= e_tag_in;
        end
    end
    always @(posedge clk) begin
        if (rst) end_valid <= 64'd0;
        else begin
            if (end_clear) end_valid[next_iter[5:0]] <= 1'b0;
            if (w_fire && in_end && !discard) end_valid[e_idx] <= 1'b1;   // never the entry being cleared (end_block)
        end
    end

    // Register writes. A bridge may deliver an 8-byte store as a narrow beat or as a full-width beat with byte
    // strobes, so each fully-strobed qword lane of the beat writes register (line base + lane).
    integer ln;
    always @(posedge clk) begin
        if (rst_n_only) begin
            spill_base <= 64'd0;
            spill_log  <= 6'd0;
            srst       <= 1'b0;
            discard    <= 1'b0;
        end else begin
            srst <= 1'b0;
            if (w_fire && in_reg && c_eidx == 6'd0) begin
                for (ln = 0; ln < 8; ln = ln + 1) begin
                    if (c_qw[ln]) begin
                        case (ln)
                            0: begin srst <= c_data[0]; discard <= c_data[1]; end
                            1: spill_base <= c_data[64 +: 64];
                            2: spill_log  <= c_data[128 +: 6];
                            default: ;
                        endcase
                    end
                end
            end
        end
    end

    // ------------------------------------------------------------------ release in order
    // relq: in-order lines waiting for [B]. Issue a release only when relq has room for it.
    wire [511:0] relq_dout;
    wire relq_dvalid, relq_full;
    wire [2:0] relq_cnt;
    reg  rel_pend;                            // a read issued last cycle, pushing this cycle
    reg  [511:0] rel_data;
    wire relq_pop;
    wire rel_ready = v_lo[rel_slot] && v_hi[rel_slot] && (rb_tag[rel_slot] == rel_line[DATA_LOG-1:RB_LOG]);
    assign rel_issue = rel_ready && ((relq_cnt + rel_pend) < 3'd3);
    always @(posedge clk) begin
        if (rel_issue) rel_data <= {rb_hi[rel_slot], rb_lo[rel_slot]};
    end
    always @(posedge clk) begin
        if (rst) begin
            rel_line <= {DATA_LOG{1'b0}};
            rel_pend <= 1'b0;
        end else begin
            rel_pend <= rel_issue;
            if (rel_issue) rel_line <= rel_line + 1'b1;
        end
    end
    ppw_fifo #(.W(512), .LOG(2)) u_relq (
        .clk(clk), .rst(rst), .push(rel_pend), .din(rel_data), .pop(relq_pop),
        .dout(relq_dout), .dvalid(relq_dvalid), .count(relq_cnt), .full(relq_full));

    // ================================================================== [B] on-chip FIFO / HBM spill
    localparam ONCHIP = 1'b0, SPILL = 1'b1;
    reg mode;

    wire [511:0] oc_dout;
    wire oc_dvalid, oc_full;
    wire [OC_LOG:0] oc_cnt;
    wire oc_pop;
    wire oc_push;

    wire [511:0] swb_dout;
    wire swb_dvalid, swb_full;
    wire [SWB_LOG:0] swb_cnt;
    wire swb_pop;
    wire swb_push;

    // Spill ring accounting (lines, monotonic).
    reg [CW-1:0] sp_in;      // lines accepted into the spill path
    reg [CW-1:0] sp_wr;      // lines issued to HBM (AW)
    reg [CW-1:0] sp_commit;  // lines acknowledged by HBM (B)
    reg [CW-1:0] sp_rd;      // lines requested from HBM (AR)
    reg [CW-1:0] sp_pop;     // lines delivered to the output
    wire spill_en = (spill_log >= 6'd6);      // ring of at least one 4 KB burst, so bursts never wrap
    wire [CW-1:0] spill_cap = spill_en ? ({{(CW-1){1'b0}},1'b1} << spill_log) : {CW{1'b0}};
    // Ring room, registered for timing: computed with one line of margin, since at most one line is
    // accepted per cycle before the registered value catches up.
    reg  spill_room_q;
    always @(posedge clk) begin
        if (rst) spill_room_q <= 1'b0;
        else     spill_room_q <= spill_en && ((sp_in - sp_pop + 2'd2) <= spill_cap);
    end
    wire spill_room = spill_room_q && !swb_full;

    // Input routing by the current mode. Order needs no segment queue: on-chip lines are always older than
    // spilled ones and the two never interleave. ONCHIP: lines fill the on-chip FIFO; when it is full the mode
    // switches to SPILL and every new line goes to HBM. The output drains the on-chip FIFO first, then HBM;
    // once every spilled line has been delivered (so the on-chip FIFO is empty too) the mode switches back.
    wire accept = relq_dvalid && (discard || (mode == ONCHIP ? !oc_full : spill_room));
    wire keep   = accept && !discard;         // lines that continue into [B] (all of them unless discarding)
    assign relq_pop = accept;
    assign oc_push  = keep && (mode == ONCHIP);
    assign swb_push = keep && (mode == SPILL);

    wire oc_has    = (oc_cnt != 0);
    wire to_spill  = (mode == ONCHIP) && oc_full && spill_en;
    // Back only when nothing spilled is outstanding and no line enters the spill path this cycle (it would
    // otherwise be delivered after newer on-chip lines).
    wire to_onchip = (mode == SPILL) && (sp_pop == sp_in) && !swb_push && !oc_has;
    wire do_switch = to_spill || to_onchip;

    // Output side of [B]: on-chip first, then the HBM prefetch.
    wire pf_dvalid;
    wire [511:0] pf_dout;
    wire b_avail = oc_has ? oc_dvalid : pf_dvalid;
    wire b_pop;                                // driven by [C]
    assign oc_pop = b_pop && oc_has;
    wire pf_pop   = b_pop && !oc_has;
    wire [511:0] b_data = oc_has ? oc_dout : pf_dout;

    always @(posedge clk) begin
        if (rst) begin
            mode <= ONCHIP;
            switches <= 32'd0;
            lines_in <= {CW{1'b0}};
            sp_in <= {CW{1'b0}};
            spilled_total <= {CW{1'b0}};
        end else begin
            if (accept) lines_in <= lines_in + 1'b1;
            if (swb_push) begin sp_in <= sp_in + 1'b1; spilled_total <= spilled_total + 1'b1; end
            if (do_switch) begin
                mode <= ~mode;
                switches <= switches + 1'b1;
            end
        end
    end

    ppw_fifo #(.W(512), .LOG(OC_LOG)) u_oc (
        .clk(clk), .rst(rst), .push(oc_push), .din(relq_dout), .pop(oc_pop),
        .dout(oc_dout), .dvalid(oc_dvalid), .count(oc_cnt), .full(oc_full));

    ppw_fifo #(.W(512), .LOG(SWB_LOG)) u_swb (
        .clk(clk), .rst(rst), .push(swb_push), .din(relq_dout), .pop(swb_pop),
        .dout(swb_dout), .dvalid(swb_dvalid), .count(swb_cnt), .full(swb_full));

    // ---------------------------------------------------------- spill write engine (4 KB-aligned bursts)
    assign m_awsize = 3'd6;
    assign m_awburst = 2'b01;
    assign m_wstrb = {64{1'b1}};
    assign m_bready = 1'b1;
    reg  [8:0] wb_left;                        // beats left in the current write burst
    reg        wb_active;
    assign m_wvalid = wb_active && swb_dvalid;
    assign m_wdata  = swb_dout;
    assign m_wlast  = (wb_left == 9'd1);
    assign swb_pop  = m_wvalid && m_wready;

    reg [7:0] idle_cnt;
    // The output waits on HBM data still sitting in the write buffer: flush the partial burst.
    wire starving = (mode == SPILL) && !oc_has && !pf_dvalid && (sp_commit == sp_rd);
    wire [6:0] wr_room = 7'd64 - {1'b0, sp_wr[5:0]};          // lines to the next 4 KB boundary
    wire [SWB_LOG:0] swb_free_cnt = swb_cnt;                   // lines buffered (none in flight before AW)
    wire flush = (idle_cnt >= IDLE_FLUSH) || starving;
    wire [6:0] wr_n = (swb_free_cnt >= wr_room) ? wr_room : swb_free_cnt[6:0];
    wire bl_full;
    wire wr_go = !wb_active && !m_awvalid && !bl_full && (swb_free_cnt != 0) && ((swb_free_cnt >= wr_room) || flush);

    // Burst lengths waiting for their B response.
    wire [6:0] bl_dout;
    wire bl_dvalid;
    wire [3:0] bl_cnt_unused;
    ppw_fifo #(.W(7), .LOG(3)) u_bl (
        .clk(clk), .rst(rst), .push(wr_go), .din(wr_n), .pop(m_bvalid),
        .dout(bl_dout), .dvalid(bl_dvalid), .count(bl_cnt_unused), .full(bl_full));

    wire [CW-1:0] ring_mask = spill_cap - 1'b1;

    always @(posedge clk) begin
        if (rst) begin
            m_awvalid <= 1'b0; wb_active <= 1'b0; wb_left <= 9'd0;
            sp_wr <= {CW{1'b0}}; sp_commit <= {CW{1'b0}};
            idle_cnt <= 8'd0;
        end else begin
            if (swb_push) idle_cnt <= 8'd0; else if (idle_cnt != 8'hFF) idle_cnt <= idle_cnt + 1'b1;

            if (wr_go) begin
                m_awaddr  <= spill_base + ({16'd0, sp_wr & ring_mask} << 6);
                m_awlen   <= {1'b0, wr_n} - 8'd1;
                m_awvalid <= 1'b1;
                wb_active <= 1'b1;
                wb_left   <= {2'b00, wr_n};
                sp_wr     <= sp_wr + wr_n;
            end else if (m_awvalid && m_awready) begin
                m_awvalid <= 1'b0;
            end
            if (swb_pop) begin
                wb_left <= wb_left - 1'b1;
                if (wb_left == 9'd1) wb_active <= 1'b0;
            end
            if (m_bvalid) sp_commit <= sp_commit + bl_dout;
        end
    end

    // ---------------------------------------------------------- spill read engine (prefetch into pf)
    assign m_arsize = 3'd6;
    assign m_arburst = 2'b01;
    assign m_rready = 1'b1;                    // prefetch space is reserved before each AR
    wire [PF_LOG:0] pf_cnt;
    wire pf_full;
    reg  [PF_LOG+1:0] rd_inflight;             // lines requested, not yet returned
    wire [CW-1:0] rd_avail = sp_commit - sp_rd;
    wire [6:0] rd_room = 7'd64 - {1'b0, sp_rd[5:0]};
    wire [PF_LOG+1:0] pf_space = PF_DEPTH - pf_cnt - rd_inflight;
    wire [6:0] rd_n0 = (rd_avail >= rd_room) ? rd_room : rd_avail[6:0];
    wire rd_go = !m_arvalid && (rd_avail != 0) && (pf_space >= rd_n0);
    wire r_fire = m_rvalid && m_rready;

    always @(posedge clk) begin
        if (rst) begin
            m_arvalid <= 1'b0; sp_rd <= {CW{1'b0}}; rd_inflight <= 0; sp_pop <= {CW{1'b0}};
        end else begin
            if (rd_go) begin
                m_araddr  <= spill_base + ({16'd0, sp_rd & ring_mask} << 6);
                m_arlen   <= {1'b0, rd_n0} - 8'd1;
                m_arvalid <= 1'b1;
                sp_rd     <= sp_rd + rd_n0;
            end else if (m_arvalid && m_arready) begin
                m_arvalid <= 1'b0;
            end
            rd_inflight <= rd_inflight + (rd_go ? rd_n0 : 7'd0) - (r_fire ? 1'b1 : 1'b0);
            if (pf_pop) sp_pop <= sp_pop + 1'b1;
        end
    end

    ppw_fifo #(.W(512), .LOG(PF_LOG)) u_pf (
        .clk(clk), .rst(rst), .push(r_fire), .din(m_rdata), .pop(pf_pop),
        .dout(pf_dout), .dvalid(pf_dvalid), .count(pf_cnt), .full(pf_full));

    // ================================================================== [C] AXIS output + end markers
    wire end_pend = end_valid[next_iter[5:0]] && (end_tag[next_iter[5:0]] == next_iter + 1);
    wire [CW-1:0] end_at = end_line[next_iter[5:0]];
    wire out_free = !m_axis_tvalid || m_axis_tready;
    wire emit_marker = out_free && end_pend && (end_at <= lines_out) && !discard;
    wire emit_data   = out_free && !emit_marker && b_avail;
    assign b_pop = emit_data;
    always @(*) end_clear = emit_marker;

    always @(posedge clk) begin
        if (rst) begin
            m_axis_tvalid <= 1'b0; m_axis_tlast <= 1'b0; m_axis_tkeep <= 64'd0;
            lines_out <= {CW{1'b0}}; next_iter <= 32'd0; iters_done <= 32'd0;
        end else begin
            if (emit_marker) begin
                m_axis_tdata  <= 512'd0;
                m_axis_tkeep  <= 64'd0;
                m_axis_tlast  <= 1'b1;
                m_axis_tvalid <= 1'b1;
                next_iter     <= next_iter + 1'b1;
                iters_done    <= iters_done + 1'b1;
            end else if (emit_data) begin
                m_axis_tdata  <= b_data;
                m_axis_tkeep  <= {64{1'b1}};
                m_axis_tlast  <= 1'b0;
                m_axis_tvalid <= 1'b1;
                lines_out     <= lines_out + 1'b1;
            end else if (m_axis_tready) begin
                m_axis_tvalid <= 1'b0;
            end
        end
    end

    // Errors (sticky): partial-half strobes, an end recorded before data already emitted, unmapped writes.
    always @(posedge clk) begin
        if (rst) errors <= 3'd0;
        else begin
            if (w_fire && in_data && partial) errors[0] <= 1'b1;
            if (emit_marker && end_at < lines_out) errors[1] <= 1'b1;
            if (w_fire && !in_data && !in_end && !in_reg) errors[2] <= 1'b1;
        end
    end

    // ================================================================== register reads (debug only)
    reg        rd_busy;
    reg [63:0] rd_addr;
    reg [7:0]  rd_left;
    reg [2:0]  rd_size;
    assign s_arready = !rd_busy;
    assign s_rresp = 2'b00;
    function [63:0] reg_val(input [8:0] q);
        case (q)
            9'h000: reg_val = {62'd0, discard, 1'b0};
            9'h001: reg_val = spill_base;
            9'h002: reg_val = {58'd0, spill_log};
            9'h008: reg_val = {{(64-CW){1'b0}}, lines_in};
            9'h009: reg_val = {{(64-CW){1'b0}}, lines_out};
            9'h00A: reg_val = {{(64-CW){1'b0}}, spilled_total};
            9'h00B: reg_val = {switches, {(16-OC_LOG-1){1'b0}}, oc_cnt, 15'd0, mode};
            9'h00C: reg_val = {61'd0, errors};
            9'h00D: reg_val = {32'd0, iters_done};
            default: reg_val = 64'd0;
        endcase
    endfunction
    wire [63:0] r_addr = (rd_addr & ~((64'd1 << rd_size) - 64'd1));
    // A read beat returns all eight qword registers of its 64 B line in their byte lanes.
    reg [511:0] r_line;
    integer rl;
    always @(*) begin
        for (rl = 0; rl < 8; rl = rl + 1) r_line[rl*64 +: 64] = reg_val({r_addr[11:6], rl[2:0]});
    end
    always @(posedge clk) begin
        if (rst_n_only) begin
            rd_busy <= 1'b0; s_rvalid <= 1'b0; s_rlast <= 1'b0;
        end else if (!rd_busy) begin
            if (s_arvalid) begin
                rd_busy <= 1'b1; rd_addr <= s_araddr; rd_left <= s_arlen; rd_size <= s_arsize; s_rid <= s_arid;
            end
        end else if (!s_rvalid || s_rready) begin
            if (s_rvalid && s_rlast) begin
                rd_busy <= 1'b0; s_rvalid <= 1'b0;
            end else begin
                s_rdata <= (r_addr[20:12] == 9'h101) ? r_line : 512'd0;
                s_rvalid <= 1'b1;
                s_rlast <= (rd_left == 8'd0);
                rd_left <= rd_left - 1'b1;
                rd_addr <= r_addr + (64'd1 << rd_size);
            end
        end
    end
endmodule

`default_nettype wire
