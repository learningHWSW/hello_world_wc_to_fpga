// Shared part of the xsim RTL testbenches tb_free_rtl.sv / tb_persist_rtl.sv (`include'd inside the module):
// clock / reset, two AXI4-Stream sources (q1 -> in1, q2 -> in2, random TVALID gaps while `stalls`), an AXI4 write
// slave with a sparse memory (random AWREADY / WREADY / BVALID delays, AXI rule checks: 64 B beats, INCR, no 4 KB
// crossing, full strobes, WLAST, no reads) and helpers. The including module connects the DUT to:
//   d1 v1 r1 / d2 v2 r2 (streams), awvalid awready awaddr awlen awsize awburst wvalid wready wdata wstrb wlast
//   bvalid bready arvalid araddr (m_axi), clk rst_n.
    logic clk = 0, rst_n = 0;
    always #1.667 clk = ~clk;   // 300 MHz
    int errs = 0;
    bit stalls = 1;             // random backpressure on / off
    longint unsigned cyc = 0;
    always @(posedge clk) cyc++;

    // ------------------------------------------------------------------ AXI4-Stream sources
    logic [511:0] q1[$], q2[$];
    logic [511:0] d1, d2;
    logic v1 = 0, v2 = 0;
    wire r1, r2;
    always @(posedge clk) begin
        if (!rst_n) v1 <= 0;
        else if (!v1 || r1) begin
            if (q1.size() && (!stalls || $urandom % 4 != 0)) begin d1 <= q1.pop_front(); v1 <= 1; end
            else v1 <= 0;
        end
        if (!rst_n) v2 <= 0;
        else if (!v2 || r2) begin
            if (q2.size() && (!stalls || $urandom % 4 != 0)) begin d2 <= q2.pop_front(); v2 <= 1; end
            else v2 <= 0;
        end
    end

    // ------------------------------------------------------------------ AXI4 write slave + memory
    wire awvalid, wvalid, wlast, bready, arvalid, rready;
    wire [63:0] awaddr, araddr;
    wire [7:0] awlen, arlen;
    wire [2:0] awsize, arsize;
    wire [1:0] awburst, arburst;
    wire [511:0] wdata;
    wire [63:0] wstrb;
    logic awready = 0, wready = 0, bvalid = 0;
    logic [511:0] mem[longint unsigned];   // by line address (byte address / 64)
    longint unsigned aw_a[$];
    int aw_n[$];
    logic [511:0] w_d[$];
    logic w_l[$];
    int beat = 0, bpend = 0;
    longint unsigned bursts = 0, beats = 0;
    always @(posedge clk) begin
        awready <= !stalls || $urandom % 3 != 0;
        wready <= !stalls || $urandom % 3 != 0;
        if (awvalid && awready) begin
            if (awsize != 3'd6 || awburst != 2'b01) begin errs++; $display("AW size %0d burst %0d", awsize, awburst); end
            if (awaddr[5:0] != 0) begin errs++; $display("AW addr %h not 64 B aligned", awaddr); end
            if ((awaddr & 64'hFFF) + (awlen + 1) * 64 > 4096) begin errs++; $display("AW %h len %0d crosses 4 KB", awaddr, awlen); end
            aw_a.push_back(awaddr >> 6);
            aw_n.push_back(awlen + 1);
        end
        if (wvalid && wready) begin
            if (wstrb != '1) begin errs++; $display("partial WSTRB %h", wstrb); end
            w_d.push_back(wdata);
            w_l.push_back(wlast);
        end
        while (aw_a.size() && w_d.size()) begin   // match W beats to bursts (W may run ahead of AW)
            mem[aw_a[0] + beat] = w_d.pop_front();
            beats++;
            if (w_l.pop_front() != (beat == aw_n[0] - 1)) begin errs++; $display("WLAST wrong at beat %0d of %0d", beat, aw_n[0]); end
            if (++beat == aw_n[0]) begin beat = 0; void'(aw_a.pop_front()); void'(aw_n.pop_front()); bpend++; bursts++; end
        end
        if (bvalid && bready) bpend--;
        if (!bvalid || bready) bvalid <= bpend > 0 && (!stalls || $urandom % 4 != 0);
        if (arvalid) begin errs++; $display("unexpected read at %h", araddr); end
        if (!rst_n) begin bvalid <= 0; bpend = 0; end
    end

    // ------------------------------------------------------------------ helpers
    function automatic logic [511:0] header(int lines, logic [31:0] cmd, logic [63:0] addr);
        logic [511:0] h = '0;
        h[31:0] = lines;
        h[63:32] = cmd;
        h[127:64] = addr;
        return h;
    endfunction
    function automatic logic [511:0] vadd(logic [511:0] a, logic [511:0] b);
        logic [511:0] s;
        for (int k = 0; k < 16; k++) s[32*k +: 32] = a[32*k +: 32] + b[32*k +: 32];
        return s;
    endfunction
    function automatic logic [511:0] rnd_line();
        logic [511:0] l;
        for (int k = 0; k < 16; k++) l[32*k +: 32] = $urandom;
        return l;
    endfunction
    // wait until the line at addr is written and every burst answered (or time out)
    task automatic wait_line(logic [63:0] addr, int tmo);
        int t = 0;
        while ((!mem.exists(addr >> 6) || bpend || bvalid) && t < tmo) begin @(posedge clk); t++; end
        if (t >= tmo) begin errs++; $display("timeout waiting for a write to %h", addr); end
    endtask
