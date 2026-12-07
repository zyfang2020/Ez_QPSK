`timescale 1ns/1ps

module tb_rx_web_monitor;

reg clk = 1'b0;
reg rst_n = 1'b0;
always #5 clk = ~clk; // 100 MHz

// AXI4-Lite 7-bit address bus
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

// Monitor interconnect
wire        ber_start, ber_stop, ber_use_selftest;
wire [47:0] ber_target_bits;
wire        ber_running, ber_done;
wire [47:0] ber_total_bits;
wire [31:0] ber_err_bits, ber_frame_cnt, ber_elapsed_ms;
wire [15:0] ber_loss_cnt;
wire [9:0]  adc_min, adc_max;
wire [11:0] adc_clip;
wire        cap_start, cap_busy, cap_done;
wire [1:0]  cap_src_sel, cap_active_src;
wire [13:0] cap_len_words, cap_captured_words;
wire [12:0] bram_rd_addr;
wire [31:0] bram_rd_data;

// Stimuli
reg  [9:0]  adc_sample = 10'd512;
reg         adc_valid  = 1'b1;
reg         rx_lock    = 1'b1;
reg  [1:0]  frame_sym  = 2'b00;
reg         frame_valid = 1'b0;
reg         frame_start = 1'b0;
reg  [36:0] obs_carrier = 37'd0;
reg  [36:0] obs_timing  = 37'd0;

pl_ctrl_axi_lite u_axi (
    .s_axi_aclk             (clk),
    .s_axi_aresetn          (rst_n),
    .s_axi_awaddr           (awaddr),
    .s_axi_awprot           (awprot),
    .s_axi_awvalid          (awvalid),
    .s_axi_awready          (awready),
    .s_axi_wdata            (wdata),
    .s_axi_wstrb            (wstrb),
    .s_axi_wvalid           (wvalid),
    .s_axi_wready           (wready),
    .s_axi_bresp            (bresp),
    .s_axi_bvalid           (bvalid),
    .s_axi_bready           (bready),
    .s_axi_araddr           (araddr),
    .s_axi_arprot           (arprot),
    .s_axi_arvalid          (arvalid),
    .s_axi_arready          (arready),
    .s_axi_rdata            (rdata),
    .s_axi_rresp            (rresp),
    .s_axi_rvalid           (rvalid),
    .s_axi_rready           (rready),
    .ctrl_tx_en             (),
    .ctrl_rx_en             (),
    .ctrl_tx_mode           (),
    .ctrl_ber_en            (),
    .ctrl_ber_selftest      (),
    .ctrl_qpsk_mode_sel     (),
    .ctrl_tx_gain_q8        (),
    .ctrl_sine_amp          (),
    .ctrl_sine_phase_inc    (),
    .ctrl_dc_code           (),
    .mon_rx_status          (8'hA5),
    .mon_rx_lock            (rx_lock),
    .mon_rx_sync            (1'b1),
    .mon_freq_word          (32'h0001_2345),
    .mon_adc_min            (adc_min),
    .mon_adc_max            (adc_max),
    .mon_adc_clip           (adc_clip),
    .mon_ber_start          (ber_start),
    .mon_ber_stop           (ber_stop),
    .mon_ber_use_selftest   (ber_use_selftest),
    .mon_ber_target_bits    (ber_target_bits),
    .mon_ber_running        (ber_running),
    .mon_ber_done           (ber_done),
    .mon_ber_total_bits     (ber_total_bits),
    .mon_ber_err_bits       (ber_err_bits),
    .mon_ber_frame_cnt      (ber_frame_cnt),
    .mon_ber_loss_cnt       (ber_loss_cnt),
    .mon_ber_elapsed_ms     (ber_elapsed_ms),
    .mon_cap_start          (cap_start),
    .mon_cap_src_sel        (cap_src_sel),
    .mon_cap_len_words      (cap_len_words),
    .mon_cap_busy           (cap_busy),
    .mon_cap_done           (cap_done),
    .mon_cap_active_src     (cap_active_src),
    .mon_cap_captured_words (cap_captured_words),
    .mon_bram_rd_addr       (bram_rd_addr),
    .mon_bram_rd_data       (bram_rd_data)
);

rx_web_monitor u_mon (
    .clk                (clk),
    .rst_n              (rst_n),
    .adc_sample         (adc_sample),
    .adc_valid          (adc_valid),
    .rx_lock            (rx_lock),
    .frame_sym          (frame_sym),
    .frame_valid        (frame_valid),
    .frame_start        (frame_start),
    .observe_carrier    (obs_carrier),
    .observe_timing     (obs_timing),
    .ber_start_pulse    (ber_start),
    .ber_stop_pulse     (ber_stop),
    .ber_use_selftest   (ber_use_selftest),
    .ber_target_bits    (ber_target_bits),
    .ber_running        (ber_running),
    .ber_done           (ber_done),
    .ber_total_bits     (ber_total_bits),
    .ber_err_bits       (ber_err_bits),
    .ber_frame_cnt      (ber_frame_cnt),
    .ber_loss_cnt       (ber_loss_cnt),
    .ber_elapsed_ms     (ber_elapsed_ms),
    .adc_stat_min       (adc_min),
    .adc_stat_max       (adc_max),
    .adc_stat_clip      (adc_clip),
    .cap_start_pulse    (cap_start),
    .cap_src_sel        (cap_src_sel),
    .cap_len_words      (cap_len_words),
    .cap_busy           (cap_busy),
    .cap_done           (cap_done),
    .cap_active_src     (cap_active_src),
    .cap_captured_words (cap_captured_words),
    .bram_rd_addr       (bram_rd_addr),
    .bram_rd_data       (bram_rd_data)
);

// Reference qpsk_test_gen in MODE_FRAME for exact bit-level BER verification
reg  gen_en    = 1'b0;
reg  gen_ready = 1'b0;
wire [1:0] gen_sym;
wire       gen_valid;
qpsk_test_gen u_ref_gen (
    .clk      (clk),
    .rst_n    (rst_n),
    .en       (gen_en),
    .mode_sel (2'd2),
    .cfg_sym  (2'b00),
    .m_sym    (gen_sym),
    .m_valid  (gen_valid),
    .m_ready  (gen_ready)
);

task axi_write;
    input [6:0]  addr;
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
            begin wait(awready); @(posedge clk); awvalid <= 1'b0; end
            begin wait(wready);  @(posedge clk); wvalid  <= 1'b0; end
        join
        wait(bvalid);
        @(posedge clk);
        bready <= 1'b0;
    end
endtask

task axi_read;
    input  [6:0]  addr;
    output [31:0] data;
    begin
        @(posedge clk);
        araddr  <= addr;
        arvalid <= 1'b1;
        rready  <= 1'b1;
        wait(arready);
        @(posedge clk);
        arvalid <= 1'b0;
        wait(rvalid);
        data = rdata;
        @(posedge clk);
        rready <= 1'b0;
    end
endtask

integer i, errs;
reg [31:0] rd, exp_w;
reg [9:0]  adc_e, adc_o;
reg [1:0]  inj_sym;

initial begin
    errs = 0;
    rst_n = 1'b0;
    repeat (10) @(posedge clk);
    rst_n = 1'b1;
    repeat (5) @(posedge clk);

    // 1. Check MAGIC & VERSION
    axi_read(7'h0C, rd);
    if (rd[31:16] !== 16'h5150) begin
        $display("[FAIL] MAGIC mismatch: 0x%08h", rd); errs = errs + 1;
    end
    axi_read(7'h10, rd);
    if (rd !== 32'h0002_0001) begin
        $display("[FAIL] VERSION mismatch: 0x%08h", rd); errs = errs + 1;
    end
    axi_read(7'h18, rd);
    if (rd !== 32'h0001_2345) begin
        $display("[FAIL] FREQ_WORD mismatch: 0x%08h", rd); errs = errs + 1;
    end
    $display("[OK] Magic / Version / Telemetry readback passed.");

    // 2. Test BER Engine in Selftest mode (target = 1024 bits = 2 frames)
    axi_write(7'h24, 32'd1024); // target lo
    axi_write(7'h28, 32'd0);    // target hi
    axi_write(7'h20, 32'b101);  // start=1, use_selftest=1
    wait(ber_done);
    repeat (4) @(posedge clk);
    axi_read(7'h2C, rd);
    if (rd !== 32'd1024) begin
        $display("[FAIL] Selftest BER total_bits=%0d expected 1024", rd); errs = errs + 1;
    end
    axi_read(7'h30, rd);
    if (rd !== 32'd0) begin
        $display("[FAIL] Selftest BER total_bits_hi=%0d expected 0", rd); errs = errs + 1;
    end
    axi_read(7'h34, rd);
    if (rd !== 32'd0) begin
        $display("[FAIL] Selftest BER errs=%0d expected 0", rd); errs = errs + 1;
    end
    axi_read(7'h38, rd);
    if (rd !== 32'd2) begin
        $display("[FAIL] Selftest BER frames=%0d expected 2", rd); errs = errs + 1;
    end
    $display("[OK] BER Engine selftest mode (1024 bits, 0 errs, 2 frames, auto-stop) passed.");

    // 3. Test BER Engine with live qpsk_test_gen stream + 3 injected bit errors
    axi_write(7'h24, 32'd1024);
    axi_write(7'h28, 32'd0);
    axi_write(7'h20, 32'b001); // start=1, use_selftest=0
    gen_en = 1'b1;
    // Drive 2 full 288-symbol frames (576 symbols) from qpsk_test_gen
    for (i = 0; i < 576; i = i + 1) begin
        @(posedge clk);
        gen_ready <= 1'b1;
        @(posedge clk);
        gen_ready <= 1'b0;
        #1; // wait for non-blocking m_sym update from qpsk_test_gen
        // Inject 1-bit error at i=40 (payload) and 2-bit error at i=330 (2nd frame payload)
        inj_sym = gen_sym;
        if (i == 40)  inj_sym = gen_sym ^ 2'b01; // +1 bit error
        if (i == 330) inj_sym = gen_sym ^ 2'b11; // +2 bit errors
        frame_sym   <= inj_sym;
        frame_valid <= 1'b1;
        frame_start <= ((i % 288) == 0);
        @(posedge clk);
        frame_valid <= 1'b0;
        frame_start <= 1'b0;
    end
    gen_en = 1'b0;
    repeat (5) @(posedge clk);
    axi_read(7'h20, rd);
    if (rd[1:0] !== 2'b10) begin
        $display("[FAIL] Live BER expected done=1 running=0, got 0x%08h", rd); errs = errs + 1;
    end
    axi_read(7'h2C, rd);
    if (rd !== 32'd1024) begin
        $display("[FAIL] Live BER total_bits=%0d expected 1024", rd); errs = errs + 1;
    end
    axi_read(7'h34, rd);
    if (rd !== 32'd3) begin
        $display("[FAIL] Live BER err_bits=%0d expected 3", rd); errs = errs + 1;
    end
    $display("[OK] Live PRBS7 BER verification (1024 bits, exact 3 injected bit errors) passed.");

    // 4. Test BRAM Snapshot src=0 (packed ADC samples: 16 words = 32 samples)
    adc_valid = 1'b0;
    @(posedge clk);
    // Start capture: src=0, len_words=16 => (16 << 3) | (0 << 1) | 1
    axi_write(7'h40, (32'd16 << 3) | 32'd1);
    for (i = 0; i < 32; i = i + 1) begin
        @(posedge clk);
        adc_sample <= 10'd100 + i[9:0];
        adc_valid  <= 1'b1;
    end
    @(posedge clk);
    adc_valid <= 1'b0;
    wait(cap_done);
    repeat (2) @(posedge clk);

    axi_write(7'h44, 32'd0); // reset read addr to 0
    for (i = 0; i < 16; i = i + 1) begin
        axi_read(7'h48, rd);
        adc_e = 10'd100 + (2*i);
        adc_o = 10'd100 + (2*i + 1);
        exp_w = {6'd0, adc_o, 6'd0, adc_e};
        if (rd !== exp_w) begin
            $display("[FAIL] ADC snap word %0d: got 0x%08h exp 0x%08h", i, rd, exp_w);
            errs = errs + 1;
        end
    end
    $display("[OK] BRAM ADC packed snapshot (16 words = 32 samples, auto-inc read) passed.");

    // 5. Test BRAM Snapshot src=1 (Constellation Carrier I/Q: 16 words)
    axi_write(7'h40, (32'd16 << 3) | (32'd1 << 1) | 32'd1);
    for (i = 0; i < 16; i = i + 1) begin
        @(posedge clk);
        // {carrier_valid, carrier_i[17:0], carrier_q[17:0]}
        obs_carrier <= {1'b1, (16'h1000 + i[15:0]), 2'b00, (16'h2000 + i[15:0]), 2'b00};
    end
    @(posedge clk);
    obs_carrier <= 37'd0;
    wait(cap_done);
    repeat (2) @(posedge clk);

    axi_write(7'h44, 32'd0);
    for (i = 0; i < 16; i = i + 1) begin
        axi_read(7'h48, rd);
        exp_w = {(16'h2000 + i[15:0]), (16'h1000 + i[15:0])};
        if (rd !== exp_w) begin
            $display("[FAIL] Carrier IQ word %0d: got 0x%08h exp 0x%08h", i, rd, exp_w);
            errs = errs + 1;
        end
    end
    $display("[OK] BRAM Carrier I/Q constellation snapshot (16 points) passed.");

    if (errs == 0) begin
        $display("[TB_RX_WEB_MONITOR][PASS] All checks passed with 0 errors.");
    end else begin
        $display("[TB_RX_WEB_MONITOR][FAIL] %0d errors detected.", errs);
        $fatal(1);
    end
    $finish;
end

endmodule
