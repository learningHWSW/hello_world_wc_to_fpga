// Throughput of sc_bar alone (make rtlsim-scbar): an AXI master on S00 (250 MHz, as the XDMA bridge's M_AXI_B)
// sends back-to-back writes of +len beats (64 B each) to the push windows' range; M00 (200 MHz, the hub) always
// accepts and answers at once. Prints writes and GB/s taken at S00 in the steady state.
// Plusargs: +len=N (beats per write, default 1 = one CPU line), +maxout=N (writes in flight, default 32),
// +nwr=N (writes, default 4000), +ids=1 (AWID cycles 0..15 instead of always 0).
`timescale 1ns / 1ps
module tb_sc_bar;
    logic aclk = 0, aclk_win = 0, aresetn = 0;
    always #2.0 aclk = ~aclk;       // 250 MHz
    always #2.5 aclk_win = ~aclk_win;   // 200 MHz

    // ---- S00 master
    logic [63:0] s_awaddr = 0;  logic [7:0] s_awlen = 0;  logic [3:0] s_awid = 0;
    logic s_awvalid = 0, s_wvalid = 0, s_wlast = 0;
    logic [511:0] s_wdata = 0;
    wire s_awready, s_wready, s_bvalid, s_arready, s_rvalid, s_rlast;
    wire [3:0] s_bid, s_rid;  wire [1:0] s_bresp, s_rresp;  wire [511:0] s_rdata;
    // ---- M00 slave (hub)
    wire [63:0] m_awaddr;  wire [7:0] m_awlen;  wire m_awvalid, m_wvalid, m_wlast, m_bready;
    wire [511:0] m_wdata;  wire [63:0] m_wstrb;
    logic m_bvalid = 0;
    // ---- M01 slave (control; unused)
    wire c_awvalid, c_wvalid, c_wlast, c_bready;
    logic c_bvalid = 0;

    scb_wrapper dut (
        .aclk(aclk), .aclk_win(aclk_win), .aresetn(aresetn),
        .S00_AXI_awaddr(s_awaddr), .S00_AXI_awburst(2'b01), .S00_AXI_awcache(4'd0), .S00_AXI_awid(s_awid),
        .S00_AXI_awlen(s_awlen), .S00_AXI_awlock(1'b0), .S00_AXI_awprot(3'd0), .S00_AXI_awqos(4'd0),
        .S00_AXI_awready(s_awready), .S00_AXI_awsize(3'd6), .S00_AXI_awvalid(s_awvalid),
        .S00_AXI_wdata(s_wdata), .S00_AXI_wlast(s_wlast), .S00_AXI_wready(s_wready), .S00_AXI_wstrb({64{1'b1}}),
        .S00_AXI_wvalid(s_wvalid),
        .S00_AXI_bid(s_bid), .S00_AXI_bready(1'b1), .S00_AXI_bresp(s_bresp), .S00_AXI_bvalid(s_bvalid),
        .S00_AXI_araddr(64'd0), .S00_AXI_arburst(2'b01), .S00_AXI_arcache(4'd0), .S00_AXI_arid(4'd0),
        .S00_AXI_arlen(8'd0), .S00_AXI_arlock(1'b0), .S00_AXI_arprot(3'd0), .S00_AXI_arqos(4'd0),
        .S00_AXI_arready(s_arready), .S00_AXI_arsize(3'd6), .S00_AXI_arvalid(1'b0),
        .S00_AXI_rdata(s_rdata), .S00_AXI_rid(s_rid), .S00_AXI_rlast(s_rlast), .S00_AXI_rready(1'b1),
        .S00_AXI_rresp(s_rresp), .S00_AXI_rvalid(s_rvalid),
        .M00_AXI_awaddr(m_awaddr), .M00_AXI_awburst(), .M00_AXI_awcache(), .M00_AXI_awlen(m_awlen),
        .M00_AXI_awlock(), .M00_AXI_awprot(), .M00_AXI_awqos(), .M00_AXI_awready(1'b1), .M00_AXI_awsize(),
        .M00_AXI_awvalid(m_awvalid), .M00_AXI_wdata(m_wdata), .M00_AXI_wlast(m_wlast), .M00_AXI_wready(1'b1),
        .M00_AXI_wstrb(m_wstrb), .M00_AXI_wvalid(m_wvalid), .M00_AXI_bready(m_bready), .M00_AXI_bresp(2'b00),
        .M00_AXI_bvalid(m_bvalid), .M00_AXI_araddr(), .M00_AXI_arburst(), .M00_AXI_arcache(), .M00_AXI_arlen(),
        .M00_AXI_arlock(), .M00_AXI_arprot(), .M00_AXI_arqos(), .M00_AXI_arready(1'b1), .M00_AXI_arsize(),
        .M00_AXI_arvalid(), .M00_AXI_rdata(512'd0), .M00_AXI_rlast(1'b0), .M00_AXI_rready(), .M00_AXI_rresp(2'b00),
        .M00_AXI_rvalid(1'b0),
        .M01_AXI_awaddr(), .M01_AXI_awburst(), .M01_AXI_awcache(), .M01_AXI_awlen(), .M01_AXI_awlock(),
        .M01_AXI_awprot(), .M01_AXI_awqos(), .M01_AXI_awready(1'b1), .M01_AXI_awsize(), .M01_AXI_awvalid(c_awvalid),
        .M01_AXI_wdata(), .M01_AXI_wlast(c_wlast), .M01_AXI_wready(1'b1), .M01_AXI_wstrb(), .M01_AXI_wvalid(c_wvalid),
        .M01_AXI_bready(c_bready), .M01_AXI_bresp(2'b00), .M01_AXI_bvalid(c_bvalid), .M01_AXI_araddr(),
        .M01_AXI_arburst(), .M01_AXI_arcache(), .M01_AXI_arlen(), .M01_AXI_arlock(), .M01_AXI_arprot(),
        .M01_AXI_arqos(), .M01_AXI_arready(1'b1), .M01_AXI_arsize(), .M01_AXI_arvalid(), .M01_AXI_rdata(512'd0),
        .M01_AXI_rlast(1'b0), .M01_AXI_rready(), .M01_AXI_rresp(2'b00), .M01_AXI_rvalid(1'b0));

    int len = 1, maxout = 32, nwr = 4000, ids = 0;
    longint unsigned cyc = 0;
    always @(posedge aclk) cyc++;

    // ---- M00: answer each burst once its last beat is in (one B per cycle at most)
    int m_bpend = 0;
    longint unsigned m_beats = 0;
    always @(posedge aclk_win) begin
        if (m_wvalid) m_beats++;
        if (m_wvalid && m_wlast) m_bpend++;
        if (m_bvalid && m_bready) m_bpend--;
        if (!m_bvalid || m_bready) m_bvalid <= (m_bpend > 0) && !(m_bvalid && m_bready && m_bpend == 1);
    end
    int c_bpend = 0;
    always @(posedge aclk) begin
        if (c_wvalid && c_wlast) c_bpend++;
        if (c_bvalid && c_bready) c_bpend--;
        if (!c_bvalid || c_bready) c_bvalid <= (c_bpend > 0) && !(c_bvalid && c_bready && c_bpend == 1);
        if (c_awvalid) $display("unexpected write on M01");
    end

    // ---- S00 master: AW when fewer than maxout writes are in flight; W at most one write ahead of AW
    int aw_n = 0, w_beats = 0, b_n = 0, beat = 0;
    longint unsigned c_first = 0, c_lo = 0, c_hi = 0;   // cycles of steady-state window
    int lo_mark, hi_mark;
    always @(posedge aclk) begin
        if (!aresetn) begin s_awvalid <= 0; s_wvalid <= 0; end
        else begin
            if (s_awvalid && s_awready) begin aw_n++; if (aw_n == 1) c_first = cyc; end
            if (s_wvalid && s_wready) begin
                w_beats++;
                if (w_beats == lo_mark) c_lo = cyc;
                if (w_beats == hi_mark) c_hi = cyc;
            end
            if (s_bvalid) b_n++;
            // AW (aw_n = writes accepted so far, including this cycle's): next one if in-flight room is left
            if (!s_awvalid || s_awready) begin
                if (aw_n < nwr && aw_n - b_n < maxout) begin
                    s_awvalid <= 1;
                    s_awaddr  <= (aw_n * len * 64) % (1 << 20);
                    s_awlen   <= len - 1;
                    s_awid    <= ids ? aw_n[3:0] : 4'd0;
                end else s_awvalid <= 0;
            end
            // W (w_beats = beats accepted so far): beats of accepted writes, plus one write ahead
            if (!s_wvalid || s_wready) begin
                if (w_beats < nwr * len && w_beats < (aw_n + 1) * len) begin
                    s_wvalid <= 1;
                    s_wdata  <= w_beats;
                    s_wlast  <= (w_beats % len) == len - 1;
                end else s_wvalid <= 0;
            end
        end
    end

    initial begin
        void'($value$plusargs("len=%d", len));
        void'($value$plusargs("maxout=%d", maxout));
        void'($value$plusargs("nwr=%d", nwr));
        void'($value$plusargs("ids=%d", ids));
        lo_mark = nwr * len / 4;
        hi_mark = nwr * len * 3 / 4;
        repeat (40) @(posedge aclk);
        aresetn = 1;
        repeat (40) @(posedge aclk);
        wait (b_n >= nwr);
        repeat (20) @(posedge aclk);
        $display("SCBAR len=%0d maxout=%0d ids=%0d: %0d writes, %0d beats in, %0d beats out, %0d B", len, maxout, ids,
                 aw_n, w_beats, m_beats, b_n);
        $display("SCBAR steady state: %0.2f cycles (250 MHz) per write, %0.2f per beat -> %0.2f GB/s",
                 real'(c_hi - c_lo) / ((hi_mark - lo_mark) / real'(len)), real'(c_hi - c_lo) / (hi_mark - lo_mark),
                 (hi_mark - lo_mark) * 64.0 / ((c_hi - c_lo) * 4.0));
        $finish;
    end
    initial begin #2ms; $display("SCBAR timeout: %0d writes, %0d beats, %0d B", aw_n, w_beats, b_n); $finish; end
endmodule
