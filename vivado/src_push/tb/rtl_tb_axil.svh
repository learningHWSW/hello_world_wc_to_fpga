// AXI4-Lite master for an HLS s_axi_control port (`include'd after rtl_tb_common.svh in tb_persist_rtl.sv /
// tb_push_rtl.sv). Connect c_* to s_axi_control_*; BREADY / RREADY / WSTRB are tied in the instance (1 / 1 / F).
// Each access takes a few kernel cycles here (over PCIe on the card: ~1 us).
    // ------------------------------------------------------------------ AXI4-Lite master (s_axi_control)
    logic [5:0] c_awaddr = 0, c_araddr = 0;
    logic c_awvalid = 0, c_wvalid = 0, c_arvalid = 0;
    logic [31:0] c_wdata = 0;
    wire c_awready, c_wready, c_bvalid, c_arready, c_rvalid;
    wire [31:0] c_rdata;
    wire [1:0] c_bresp, c_rresp;
    task automatic axil_write(logic [5:0] a, logic [31:0] d);
        @(posedge clk);
        c_awaddr <= a;
        c_wdata <= d;
        c_awvalid <= 1;
        c_wvalid <= 1;
        fork
            begin do @(posedge clk); while (!c_awready); c_awvalid <= 0; end
            begin do @(posedge clk); while (!c_wready); c_wvalid <= 0; end
        join
        do @(posedge clk); while (!c_bvalid);   // BREADY is tied high
    endtask
    task automatic axil_read(logic [5:0] a, output logic [31:0] d);
        @(posedge clk);
        c_araddr <= a;
        c_arvalid <= 1;
        do @(posedge clk); while (!c_arready);
        c_arvalid <= 0;
        do @(posedge clk); while (!c_rvalid);   // RREADY is tied high
        d = c_rdata;
    endtask
