// -----------------------------------------------------------------------------
// Module: pl_comm_top_fixed_cfg
// Function: Wrapper of pl_comm_top for Zynq BD with lightweight AXI4-Lite
//           PS->PL control registers (mode, frequency, amplitude, DC, TX/RX, BER).
// Notes:
//   - Reset values of the AXI4-Lite control registers match FIXED_* parameters,
//     so standalone JTAG/simulation usage without PS writes remains compatible.
//   - clk_io drives the ADC/DAC side processing path and is forwarded to board IO.
//   - clk_axi drives the AXI/DMA side and the S_AXI_CTRL control register bank.
// -----------------------------------------------------------------------------
module pl_comm_top_fixed_cfg #(
    parameter integer ADC_DW = 10,
    parameter integer DAC_DW = 12,
    parameter integer RX_DW = 16,
    parameter integer FIFO_DEPTH = 2048,
    parameter integer PKT_LEN = 100000,
    parameter integer FIXED_TX_EN = 1,
    parameter integer FIXED_RX_EN = 1,
    parameter integer FIXED_QPSK_MODE_SEL = 2,
    parameter integer ENABLE_BER = 1,
    parameter integer BER_SELFTEST = 0,
    parameter integer FIXED_TX_GAIN_Q8 = 1536,
    parameter integer FIXED_TX_MODE = 0,
    parameter integer FIXED_SINE_AMP = 1247,
    parameter integer FIXED_SINE_PHASE_INC = 1174405, // 24'h11EB85 = 7.000 MHz @ 100 MHz
    parameter integer FIXED_DC_CODE = 2048
) (
    (* X_INTERFACE_PARAMETER = "XIL_INTERFACENAME clk_io" *)
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 clk_io CLK" *)
    input  wire                      clk_io,
    (* X_INTERFACE_PARAMETER = "XIL_INTERFACENAME clk_axi, ASSOCIATED_BUSIF m_axis_rx:S_AXI_CTRL, ASSOCIATED_RESET rst_n" *)
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 clk_axi CLK" *)
    input  wire                      clk_axi,
    output wire                      clk_adc,
    output wire                      clk_dac,
    (* X_INTERFACE_PARAMETER = "XIL_INTERFACENAME rst_n, POLARITY ACTIVE_LOW" *)
    (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 rst_n RST" *)
    input  wire                      rst_n,
    // AXI4-Lite Slave Control Interface (PS -> PL)
    (* X_INTERFACE_PARAMETER = "XIL_INTERFACENAME S_AXI_CTRL, PROTOCOL AXI4LITE, DATA_WIDTH 32" *)
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI_CTRL AWADDR" *)
    input  wire [6:0]                s_axi_ctrl_awaddr,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI_CTRL AWPROT" *)
    input  wire [2:0]                s_axi_ctrl_awprot,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI_CTRL AWVALID" *)
    input  wire                      s_axi_ctrl_awvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI_CTRL AWREADY" *)
    output wire                      s_axi_ctrl_awready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI_CTRL WDATA" *)
    input  wire [31:0]               s_axi_ctrl_wdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI_CTRL WSTRB" *)
    input  wire [3:0]                s_axi_ctrl_wstrb,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI_CTRL WVALID" *)
    input  wire                      s_axi_ctrl_wvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI_CTRL WREADY" *)
    output wire                      s_axi_ctrl_wready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI_CTRL BRESP" *)
    output wire [1:0]                s_axi_ctrl_bresp,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI_CTRL BVALID" *)
    output wire                      s_axi_ctrl_bvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI_CTRL BREADY" *)
    input  wire                      s_axi_ctrl_bready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI_CTRL ARADDR" *)
    input  wire [6:0]                s_axi_ctrl_araddr,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI_CTRL ARPROT" *)
    input  wire [2:0]                s_axi_ctrl_arprot,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI_CTRL ARVALID" *)
    input  wire                      s_axi_ctrl_arvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI_CTRL ARREADY" *)
    output wire                      s_axi_ctrl_arready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI_CTRL RDATA" *)
    output wire [31:0]               s_axi_ctrl_rdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI_CTRL RRESP" *)
    output wire [1:0]                s_axi_ctrl_rresp,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI_CTRL RVALID" *)
    output wire                      s_axi_ctrl_rvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI_CTRL RREADY" *)
    input  wire                      s_axi_ctrl_rready,
    // Board ADC / DAC & AXI-Stream RX
    input  wire [ADC_DW-1:0]         adc_data,
    output wire [DAC_DW-1:0]         dac_data,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 m_axis_rx TDATA" *)
    output wire [RX_DW-1:0]          m_axis_rx_tdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 m_axis_rx TKEEP" *)
    output wire [((RX_DW+7)/8)-1:0]  m_axis_rx_tkeep,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 m_axis_rx TVALID" *)
    output wire                      m_axis_rx_tvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 m_axis_rx TREADY" *)
    input  wire                      m_axis_rx_tready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 m_axis_rx TLAST" *)
    output wire                      m_axis_rx_tlast,
    output wire [1:0]                rx_sym,
    output wire                      rx_valid,
    output wire                      rx_lock,
    output wire                      rx_sync,
    output wire                      scope_tx_bit,
    output wire                      scope_rx_bit,
    output wire                      ber_data,
    output wire                      ber_sck,
    output wire                      ber_nss,
    output wire [4:0]                observe_ber,
    output wire [52:0]               observe_tx,
    output wire [36:0]               observe_ddc,
    output wire [40:0]               observe_rrc,
    output wire [36:0]               observe_agc,
    output wire [36:0]               observe_timing,
    output wire [36:0]               observe_carrier,
    output wire [31:0]               observe_frequency_word,
    output wire [7:0]                observe_rx_status
);

    localparam [1:0] TX_MODE_SEL_FIXED = 2'd0; // tx_test_pattern mode 0 = DC const
    localparam [1:0] QPSK_CFG_SYM_FIXED = 2'b00;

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

    // Telemetry / BER / Snapshot monitor interconnect
    wire [ADC_DW-1:0] mon_adc_sample;
    wire              mon_adc_valid;
    wire [1:0]        mon_frame_sym;
    wire              mon_frame_valid;
    wire              mon_frame_start;
    wire              mon_ber_start;
    wire              mon_ber_stop;
    wire              mon_ber_use_selftest;
    wire [47:0]       mon_ber_target_bits;
    wire              mon_ber_running;
    wire              mon_ber_done;
    wire [47:0]       mon_ber_total_bits;
    wire [31:0]       mon_ber_err_bits;
    wire [31:0]       mon_ber_frame_cnt;
    wire [15:0]       mon_ber_loss_cnt;
    wire [31:0]       mon_ber_elapsed_ms;
    wire [9:0]        mon_adc_min;
    wire [9:0]        mon_adc_max;
    wire [11:0]       mon_adc_clip;
    wire              mon_cap_start;
    wire [1:0]        mon_cap_src_sel;
    wire [13:0]       mon_cap_len_words;
    wire              mon_cap_busy;
    wire              mon_cap_done;
    wire [1:0]        mon_cap_active_src;
    wire [13:0]       mon_cap_captured_words;
    wire [12:0]       mon_bram_rd_addr;
    wire [31:0]       mon_bram_rd_data;

    pl_ctrl_axi_lite #(
        .C_S_AXI_ADDR_WIDTH (7),
        .C_S_AXI_DATA_WIDTH (32),
        .DEF_TX_EN          (FIXED_TX_EN),
        .DEF_RX_EN          (FIXED_RX_EN),
        .DEF_TX_MODE        (FIXED_TX_MODE[1:0]),
        .DEF_BER_EN         (ENABLE_BER),
        .DEF_BER_SELFTEST   (BER_SELFTEST),
        .DEF_QPSK_MODE_SEL  (FIXED_QPSK_MODE_SEL[1:0]),
        .DEF_TX_GAIN_Q8     (FIXED_TX_GAIN_Q8[15:0]),
        .DEF_SINE_AMP       (FIXED_SINE_AMP[11:0]),
        .DEF_SINE_PHASE_INC (FIXED_SINE_PHASE_INC[23:0]),
        .DEF_DC_CODE        (FIXED_DC_CODE[11:0])
    ) u_pl_ctrl_axi_lite (
        .s_axi_aclk             (clk_axi),
        .s_axi_aresetn          (rst_n),
        .s_axi_awaddr           (s_axi_ctrl_awaddr),
        .s_axi_awprot           (s_axi_ctrl_awprot),
        .s_axi_awvalid          (s_axi_ctrl_awvalid),
        .s_axi_awready          (s_axi_ctrl_awready),
        .s_axi_wdata            (s_axi_ctrl_wdata),
        .s_axi_wstrb            (s_axi_ctrl_wstrb),
        .s_axi_wvalid           (s_axi_ctrl_wvalid),
        .s_axi_wready           (s_axi_ctrl_wready),
        .s_axi_bresp            (s_axi_ctrl_bresp),
        .s_axi_bvalid           (s_axi_ctrl_bvalid),
        .s_axi_bready           (s_axi_ctrl_bready),
        .s_axi_araddr           (s_axi_ctrl_araddr),
        .s_axi_arprot           (s_axi_ctrl_arprot),
        .s_axi_arvalid          (s_axi_ctrl_arvalid),
        .s_axi_arready          (s_axi_ctrl_arready),
        .s_axi_rdata            (s_axi_ctrl_rdata),
        .s_axi_rresp            (s_axi_ctrl_rresp),
        .s_axi_rvalid           (s_axi_ctrl_rvalid),
        .s_axi_rready           (s_axi_ctrl_rready),
        .ctrl_tx_en             (ctrl_tx_en),
        .ctrl_rx_en             (ctrl_rx_en),
        .ctrl_tx_mode           (ctrl_tx_mode),
        .ctrl_ber_en            (ctrl_ber_en),
        .ctrl_ber_selftest      (ctrl_ber_selftest),
        .ctrl_qpsk_mode_sel     (ctrl_qpsk_mode_sel),
        .ctrl_tx_gain_q8        (ctrl_tx_gain_q8),
        .ctrl_sine_amp          (ctrl_sine_amp),
        .ctrl_sine_phase_inc    (ctrl_sine_phase_inc),
        .ctrl_dc_code           (ctrl_dc_code),
        .mon_rx_status          (observe_rx_status),
        .mon_rx_lock            (rx_lock),
        .mon_rx_sync            (rx_sync),
        .mon_freq_word          (observe_frequency_word),
        .mon_adc_min            (mon_adc_min),
        .mon_adc_max            (mon_adc_max),
        .mon_adc_clip           (mon_adc_clip),
        .mon_ber_start          (mon_ber_start),
        .mon_ber_stop           (mon_ber_stop),
        .mon_ber_use_selftest   (mon_ber_use_selftest),
        .mon_ber_target_bits    (mon_ber_target_bits),
        .mon_ber_running        (mon_ber_running),
        .mon_ber_done           (mon_ber_done),
        .mon_ber_total_bits     (mon_ber_total_bits),
        .mon_ber_err_bits       (mon_ber_err_bits),
        .mon_ber_frame_cnt      (mon_ber_frame_cnt),
        .mon_ber_loss_cnt       (mon_ber_loss_cnt),
        .mon_ber_elapsed_ms     (mon_ber_elapsed_ms),
        .mon_cap_start          (mon_cap_start),
        .mon_cap_src_sel        (mon_cap_src_sel),
        .mon_cap_len_words      (mon_cap_len_words),
        .mon_cap_busy           (mon_cap_busy),
        .mon_cap_done           (mon_cap_done),
        .mon_cap_active_src     (mon_cap_active_src),
        .mon_cap_captured_words (mon_cap_captured_words),
        .mon_bram_rd_addr       (mon_bram_rd_addr),
        .mon_bram_rd_data       (mon_bram_rd_data)
    );

    rx_web_monitor u_rx_web_monitor (
        .clk                (clk_axi),
        .rst_n              (rst_n),
        .adc_sample         (mon_adc_sample),
        .adc_valid          (mon_adc_valid),
        .rx_lock            (rx_lock),
        .frame_sym          (mon_frame_sym),
        .frame_valid        (mon_frame_valid),
        .frame_start        (mon_frame_start),
        .observe_carrier    (observe_carrier),
        .observe_timing     (observe_timing),
        .ber_start_pulse    (mon_ber_start),
        .ber_stop_pulse     (mon_ber_stop),
        .ber_use_selftest   (mon_ber_use_selftest),
        .ber_target_bits    (mon_ber_target_bits),
        .ber_running        (mon_ber_running),
        .ber_done           (mon_ber_done),
        .ber_total_bits     (mon_ber_total_bits),
        .ber_err_bits       (mon_ber_err_bits),
        .ber_frame_cnt      (mon_ber_frame_cnt),
        .ber_loss_cnt       (mon_ber_loss_cnt),
        .ber_elapsed_ms     (mon_ber_elapsed_ms),
        .adc_stat_min       (mon_adc_min),
        .adc_stat_max       (mon_adc_max),
        .adc_stat_clip      (mon_adc_clip),
        .cap_start_pulse    (mon_cap_start),
        .cap_src_sel        (mon_cap_src_sel),
        .cap_len_words      (mon_cap_len_words),
        .cap_busy           (mon_cap_busy),
        .cap_done           (mon_cap_done),
        .cap_active_src     (mon_cap_active_src),
        .cap_captured_words (mon_cap_captured_words),
        .bram_rd_addr       (mon_bram_rd_addr),
        .bram_rd_data       (mon_bram_rd_data)
    );

    // Register control signals in clk_io domain for clean timing
    reg        io_tx_en;
    reg        io_rx_en;
    reg [1:0]  io_tx_mode;
    reg        io_ber_en;
    reg        io_ber_selftest;
    reg [1:0]  io_qpsk_mode_sel;
    reg [15:0] io_tx_gain_q8;
    reg [11:0] io_sine_amp;
    reg [23:0] io_sine_phase_inc;
    reg [11:0] io_dc_code;

    always @(posedge clk_io or negedge rst_n) begin
        if (!rst_n) begin
            io_tx_en          <= (FIXED_TX_EN != 0);
            io_rx_en          <= (FIXED_RX_EN != 0);
            io_tx_mode        <= FIXED_TX_MODE[1:0];
            io_ber_en         <= (ENABLE_BER != 0);
            io_ber_selftest   <= (BER_SELFTEST != 0);
            io_qpsk_mode_sel  <= FIXED_QPSK_MODE_SEL[1:0];
            io_tx_gain_q8     <= FIXED_TX_GAIN_Q8[15:0];
            io_sine_amp       <= FIXED_SINE_AMP[11:0];
            io_sine_phase_inc <= FIXED_SINE_PHASE_INC[23:0];
            io_dc_code        <= FIXED_DC_CODE[11:0];
        end else begin
            io_tx_en          <= ctrl_tx_en;
            io_rx_en          <= ctrl_rx_en;
            io_tx_mode        <= ctrl_tx_mode;
            io_ber_en         <= ctrl_ber_en;
            io_ber_selftest   <= ctrl_ber_selftest;
            io_qpsk_mode_sel  <= ctrl_qpsk_mode_sel;
            io_tx_gain_q8     <= ctrl_tx_gain_q8;
            io_sine_amp       <= ctrl_sine_amp;
            io_sine_phase_inc <= ctrl_sine_phase_inc;
            io_dc_code        <= ctrl_dc_code;
        end
    end

    pl_comm_top #(
        .ADC_DW(ADC_DW),
        .DAC_DW(DAC_DW),
        .RX_DW(RX_DW),
        .FIFO_DEPTH(FIFO_DEPTH),
        .PKT_LEN(PKT_LEN),
        .ENABLE_BER(ENABLE_BER),
        .BER_SELFTEST(BER_SELFTEST),
        .TX_GAIN_Q8(FIXED_TX_GAIN_Q8)
    ) u_pl_comm_top (
        .clk_io(clk_io),
        .clk_adc(clk_adc),
        .clk_axi(clk_axi),
        .clk_dac(clk_dac),
        .rst_n(rst_n),
        .adc_data(adc_data),
        .dac_data(dac_data),
        .tx_en(io_tx_en),
        .rx_en(io_rx_en),
        .tx_mode_sel(TX_MODE_SEL_FIXED),
        .tx_const_data(io_dc_code),
        .tx_src_sel(1'b1),
        .tx_sig_mode(io_tx_mode),
        .cfg_tx_gain_q8(io_tx_gain_q8),
        .cfg_sine_phase_inc(io_sine_phase_inc),
        .cfg_sine_amp(io_sine_amp),
        .cfg_ber_en(io_ber_en),
        .cfg_ber_selftest(io_ber_selftest),
        .qpsk_en(1'b1),
        .qpsk_mode_sel(io_qpsk_mode_sel),
        .qpsk_cfg_sym(QPSK_CFG_SYM_FIXED),
        .qpsk_src_sel(1'b0),
        .qpsk_sym_data(2'b00),
        .qpsk_sym_valid(1'b0),
        .qpsk_sym_ready(),
        .rx_sym(rx_sym),
        .rx_valid(rx_valid),
        .rx_lock(rx_lock),
        .rx_sync(rx_sync),
        .scope_tx_bit(scope_tx_bit),
        .scope_rx_bit(scope_rx_bit),
        .ber_data(ber_data),
        .ber_sck(ber_sck),
        .ber_nss(ber_nss),
        .observe_ber(observe_ber),
        .observe_tx(observe_tx),
        .observe_ddc(observe_ddc),
        .observe_rrc(observe_rrc),
        .observe_agc(observe_agc),
        .observe_timing(observe_timing),
        .observe_carrier(observe_carrier),
        .observe_frequency_word(observe_frequency_word),
        .observe_rx_status(observe_rx_status),
        .mon_adc_sample(mon_adc_sample),
        .mon_adc_valid(mon_adc_valid),
        .mon_frame_sym(mon_frame_sym),
        .mon_frame_valid(mon_frame_valid),
        .mon_frame_start(mon_frame_start),
        .m_axis_rx_tdata(m_axis_rx_tdata),
        .m_axis_rx_tkeep(m_axis_rx_tkeep),
        .m_axis_rx_tvalid(m_axis_rx_tvalid),
        .m_axis_rx_tready(m_axis_rx_tready),
        .m_axis_rx_tlast(m_axis_rx_tlast)
    );

endmodule
