`timescale 1ns/1ps

module tb_pl_ctrl_siggen;

reg clk = 1'b0;
reg rst_n = 1'b0;
always #5 clk = ~clk; // 100 MHz

// AXI4-Lite signals
reg  [6:0]  awaddr  = 7'd0;
reg  [2:0]  awprot  = 3'd0;
reg         awvalid = 1'b0;
wire        awready;
reg  [31:0] wdata   = 32'd0;
reg  [3:0]  wstrb   = 4'hF;
reg         wvalid  = 1'b0;
wire        wready;
wire [1:0]  bresp;
wire        bvalid;
reg         bready  = 1'b0;
reg  [6:0]  araddr  = 7'd0;
reg  [2:0]  arprot  = 3'd0;
reg         arvalid = 1'b0;
wire        arready;
wire [31:0] rdata;
wire [1:0]  rresp;
wire        rvalid;
reg         rready  = 1'b0;

wire        ctrl_tx_en;
wire        ctrl_rx_en;
wire [1:0]  ctrl_tx_mode;
wire        ctrl_ber_en;
wire        ctrl_ber_selftest;
wire [1:0]  ctrl_qpsk_mode_sel;
wire [15:0] ctrl_tx_gain_q8;
wire [11:0] ctrl_sine_amp;
wire [23:0] ctrl_sine_phase_inc;
wire [11:0] ctrl_dc_code;

pl_ctrl_axi_lite u_ctrl (
    .s_axi_aclk          (clk),
    .s_axi_aresetn       (rst_n),
    .s_axi_awaddr        (awaddr),
    .s_axi_awprot        (awprot),
    .s_axi_awvalid       (awvalid),
    .s_axi_awready       (awready),
    .s_axi_wdata         (wdata),
    .s_axi_wstrb         (wstrb),
    .s_axi_wvalid        (wvalid),
    .s_axi_wready        (wready),
    .s_axi_bresp         (bresp),
    .s_axi_bvalid        (bvalid),
    .s_axi_bready        (bready),
    .s_axi_araddr        (araddr),
    .s_axi_arprot        (arprot),
    .s_axi_arvalid       (arvalid),
    .s_axi_arready       (arready),
    .s_axi_rdata         (rdata),
    .s_axi_rresp         (rresp),
    .s_axi_rvalid        (rvalid),
    .s_axi_rready        (rready),
    .ctrl_tx_en          (ctrl_tx_en),
    .ctrl_rx_en          (ctrl_rx_en),
    .ctrl_tx_mode        (ctrl_tx_mode),
    .ctrl_ber_en         (ctrl_ber_en),
    .ctrl_ber_selftest   (ctrl_ber_selftest),
    .ctrl_qpsk_mode_sel  (ctrl_qpsk_mode_sel),
    .ctrl_tx_gain_q8     (ctrl_tx_gain_q8),
    .ctrl_sine_amp       (ctrl_sine_amp),
    .ctrl_sine_phase_inc (ctrl_sine_phase_inc),
    .ctrl_dc_code        (ctrl_dc_code),
    .mon_rx_status       (8'd0),
    .mon_rx_lock         (1'b0),
    .mon_rx_sync         (1'b0),
    .mon_freq_word       (32'd0),
    .mon_adc_min         (10'd0),
    .mon_adc_max         (10'd0),
    .mon_adc_clip        (12'd0),
    .mon_ber_start       (),
    .mon_ber_stop        (),
    .mon_ber_use_selftest(),
    .mon_ber_target_bits (),
    .mon_ber_running     (1'b0),
    .mon_ber_done        (1'b0),
    .mon_ber_total_bits  (48'd0),
    .mon_ber_err_bits    (32'd0),
    .mon_ber_frame_cnt   (32'd0),
    .mon_ber_loss_cnt    (16'd0),
    .mon_ber_elapsed_ms  (32'd0),
    .mon_cap_start       (),
    .mon_cap_src_sel     (),
    .mon_cap_len_words   (),
    .mon_cap_busy        (1'b0),
    .mon_cap_done        (1'b0),
    .mon_cap_active_src  (2'd0),
    .mon_cap_captured_words(14'd0),
    .mon_bram_rd_addr    (),
    .mon_bram_rd_data    (32'd0)
);

// TX datapath under test (mirrors pl_comm_top TX mux + ad9762_driver)
wire [11:0] tx_test_data, tx_sine_data, tx_qpsk_data;
wire        tx_test_valid, tx_sine_valid, tx_qpsk_valid;
wire        tx_test_ready, tx_sine_ready, tx_qpsk_ready;
wire [1:0]  qpsk_sym;
wire        qpsk_sym_valid, qpsk_sym_ready;
wire [52:0] observe_tx;
wire [11:0] dac_data;
wire        tx_ready;

wire tx_qpsk_en = ctrl_tx_en && (ctrl_tx_mode == 2'd0);
wire tx_sine_en = ctrl_tx_en && (ctrl_tx_mode == 2'd1);
wire tx_dc_en   = ctrl_tx_en && (ctrl_tx_mode == 2'd2);

tx_test_pattern #(.DW(12)) u_dc (
    .clk(clk), .rst_n(rst_n), .en(tx_dc_en),
    .mode_sel(2'd0), .cfg_const(ctrl_dc_code),
    .m_data(tx_test_data), .m_valid(tx_test_valid), .m_ready(tx_test_ready)
);

tx_sine_dds #(.DAC_DW(12), .PHASE_W(24)) u_sine (
    .clk(clk), .rst_n(rst_n), .en(tx_sine_en),
    .cfg_phase_inc(ctrl_sine_phase_inc), .cfg_amp(ctrl_sine_amp),
    .m_data(tx_sine_data), .m_valid(tx_sine_valid), .m_ready(tx_sine_ready)
);

qpsk_test_gen u_gen (
    .clk(clk), .rst_n(rst_n), .en(tx_qpsk_en),
    .mode_sel(ctrl_qpsk_mode_sel), .cfg_sym(2'b00),
    .m_sym(qpsk_sym), .m_valid(qpsk_sym_valid), .m_ready(qpsk_sym_ready)
);

qpsk_tx_single_dac #(.USE_CFG_GAIN(1)) u_qpsk (
    .clk(clk), .rst_n(rst_n),
    .s_sym(qpsk_sym), .s_valid(qpsk_sym_valid), .s_ready(qpsk_sym_ready),
    .cfg_rrc_beta_sel(2'd2), .cfg_phase_inc(24'h11EB85),
    .cfg_tx_gain_q8(ctrl_tx_gain_q8),
    .m_data(tx_qpsk_data), .m_valid(tx_qpsk_valid), .m_ready(tx_qpsk_ready),
    .observe_tx(observe_tx)
);

wire [11:0] tx_data  = tx_qpsk_en ? tx_qpsk_data :
                       tx_sine_en ? tx_sine_data :
                       tx_dc_en   ? tx_test_data : 12'd2048;
wire        tx_valid = tx_qpsk_en ? tx_qpsk_valid :
                       tx_sine_en ? tx_sine_valid :
                       tx_dc_en   ? tx_test_valid : 1'b0;
assign tx_qpsk_ready = tx_qpsk_en ? tx_ready : 1'b0;
assign tx_sine_ready = tx_sine_en ? tx_ready : 1'b0;
assign tx_test_ready = tx_dc_en   ? tx_ready : 1'b0;

ad9762_driver #(.DW(12), .HOLD_LAST(0), .UPDATE_NEGEDGE(1)) u_dac (
    .clk_dac(clk), .rst_n(rst_n),
    .s_data(tx_data), .s_valid(tx_valid), .s_ready(tx_ready),
    .dac_data(dac_data)
);

task axi_write;
    input [3:0]  addr;
    input [31:0] data;
    begin
        @(posedge clk);
        awaddr  <= addr;
        awvalid <= 1'b1;
        wdata   <= data;
        wstrb   <= 4'hF;
        wvalid  <= 1'b1;
        bready  <= 1'b1;
        fork
            begin : wait_aw
                @(posedge clk);
                while (!awready) @(posedge clk);
                awvalid <= 1'b0;
            end
            begin : wait_w
                @(posedge clk);
                while (!wready) @(posedge clk);
                wvalid <= 1'b0;
            end
        join
        while (!bvalid) @(posedge clk);
        @(posedge clk);
        bready <= 1'b0;
    end
endtask

task axi_read;
    input  [3:0]  addr;
    output [31:0] data;
    begin
        @(posedge clk);
        araddr  <= addr;
        arvalid <= 1'b1;
        rready  <= 1'b1;
        @(posedge clk);
        while (!arready) @(posedge clk);
        arvalid <= 1'b0;
        while (!rvalid) @(posedge clk);
        data = rdata;
        @(posedge clk);
        rready <= 1'b0;
    end
endtask

integer i, mn, mx, zc, prev_ge;
reg [31:0] rd;

initial begin
    rst_n = 1'b0;
    repeat (10) @(posedge clk);
    rst_n = 1'b1;
    repeat (5) @(posedge clk);

    // 1. Verify readback magic ID
    axi_read(4'hC, rd);
    if (rd[31:16] !== 16'h5150 || rd[11:0] !== 12'd2048) begin
        $display("FAIL: REG_DC default mismatch: 0x%08X", rd);
        $finish;
    end
    $display("PASS [1]: AXI-Lite magic=0x%04X dc_default=%0d", rd[31:16], rd[11:0]);

    // 2. TX disabled -> DAC must hold analog 0V (2048)
    axi_write(4'h0, 32'h0000_0080); // tx_en=0, rx_en=0, qpsk_mode=2
    repeat (10) @(posedge clk);
    if (dac_data !== 12'd2048) begin
        $display("FAIL: TX idle dac_data=%0d expected 2048", dac_data);
        $finish;
    end
    $display("PASS [2]: TX disabled holds midscale 2048 (analog 0V)");

    // 3. DC mode -> 3072 then 512
    axi_write(4'hC, 32'd3072);
    axi_write(4'h0, 32'h0000_0089); // tx_en=1, tx_mode=2 (DC)
    repeat (10) @(posedge clk);
    if (dac_data !== 12'd3072) begin
        $display("FAIL: DC 3072 got %0d", dac_data);
        $finish;
    end
    axi_write(4'hC, 32'd512);
    repeat (10) @(posedge clk);
    if (dac_data !== 12'd512) begin
        $display("FAIL: DC 512 got %0d", dac_data);
        $finish;
    end
    $display("PASS [3]: DC mode tracks 3072 and 512 accurately");

    // 4. Sine DDS mode: 7 MHz (0x11EB85), amp=1000
    axi_write(4'h8, 32'h0011_EB85);
    axi_write(4'h4, (32'd1000 << 16) | 32'd1536);
    axi_write(4'h0, 32'h0000_0085); // tx_en=1, tx_mode=1 (SINE)
    repeat (20) @(posedge clk);
    mn = 4095; mx = 0; zc = 0; prev_ge = (dac_data >= 12'd2048);
    for (i = 0; i < 1000; i = i + 1) begin
        @(posedge clk);
        if (dac_data < mn) mn = dac_data;
        if (dac_data > mx) mx = dac_data;
        if ((dac_data >= 12'd2048) && !prev_ge) zc = zc + 1;
        prev_ge = (dac_data >= 12'd2048);
    end
    // 7 MHz in 1000 clocks (10 us) = 70 rising zero-crossings
    if (mn < 1040 || mn > 1056 || mx < 3040 || mx > 3056 || zc < 69 || zc > 71) begin
        $display("FAIL: Sine 7MHz amp=1000 got min=%0d max=%0d zc=%0d", mn, mx, zc);
        $finish;
    end
    $display("PASS [4]: Sine 7MHz amp=1000 min=%0d max=%0d rising_zc=%0d/10us", mn, mx, zc);

    // 5. Sine DDS mode: 2 MHz (0x051EB8), amp=2000
    axi_write(4'h8, 32'h0005_1EB8);
    axi_write(4'h4, (32'd2000 << 16) | 32'd1536);
    repeat (20) @(posedge clk);
    mn = 4095; mx = 0; zc = 0; prev_ge = (dac_data >= 12'd2048);
    for (i = 0; i < 1000; i = i + 1) begin
        @(posedge clk);
        if (dac_data < mn) mn = dac_data;
        if (dac_data > mx) mx = dac_data;
        if ((dac_data >= 12'd2048) && !prev_ge) zc = zc + 1;
        prev_ge = (dac_data >= 12'd2048);
    end
    if (mn < 40 || mn > 56 || mx < 4040 || mx > 4056 || zc < 19 || zc > 21) begin
        $display("FAIL: Sine 2MHz amp=2000 got min=%0d max=%0d zc=%0d", mn, mx, zc);
        $finish;
    end
    $display("PASS [5]: Sine 2MHz amp=2000 min=%0d max=%0d rising_zc=%0d/10us", mn, mx, zc);

    // 6. QPSK business mode: dynamic gain 1536 -> 768
    axi_write(4'h4, (32'd1000 << 16) | 32'd1536);
    axi_write(4'h0, 32'h0000_0081); // tx_en=1, tx_mode=0 (PRBS), qpsk_mode=2
    repeat (600) @(posedge clk);
    mn = 4095; mx = 0;
    for (i = 0; i < 1500; i = i + 1) begin
        @(posedge clk);
        if (dac_data < mn) mn = dac_data;
        if (dac_data > mx) mx = dac_data;
    end
    $display("INFO: QPSK gain=1536 span=%0d [%0d..%0d]", mx - mn, mn, mx);
    if ((mx - mn) < 2500) begin
        $display("FAIL: QPSK gain=1536 span too small");
        $finish;
    end
    axi_write(4'h4, (32'd1000 << 16) | 32'd768);
    repeat (20) @(posedge clk);
    mn = 4095; mx = 0;
    for (i = 0; i < 1500; i = i + 1) begin
        @(posedge clk);
        if (dac_data < mn) mn = dac_data;
        if (dac_data > mx) mx = dac_data;
    end
    $display("INFO: QPSK gain=768  span=%0d [%0d..%0d]", mx - mn, mn, mx);
    if ((mx - mn) > 2000 || (mx - mn) < 1000) begin
        $display("FAIL: QPSK gain=768 span unexpected");
        $finish;
    end
    $display("PASS [6]: QPSK business dynamic gain verified");
    $display("ALL TESTS PASSED!");
    $finish;
end

endmodule
