// -----------------------------------------------------------------------------
// Module: pl_comm_top_fixed_cfg
// Function: Fixed-configuration wrapper of pl_comm_top for board bring-up.
// Notes:
//   - TX/RX are enabled by default for loopback bring-up.
//   - clk_io drives the ADC/DAC side processing path and is forwarded to board IO.
//   - clk_axi drives the AXI/DMA side processing path.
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
    parameter integer ENABLE_BER = 0,
    parameter integer BER_SELFTEST = 0,
    parameter integer FIXED_TX_GAIN_Q8 = 1536
) (
    (* X_INTERFACE_PARAMETER = "XIL_INTERFACENAME clk_io" *)
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 clk_io CLK" *)
    input  wire                      clk_io,
    (* X_INTERFACE_PARAMETER = "XIL_INTERFACENAME clk_axi, ASSOCIATED_BUSIF m_axis_rx" *)
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 clk_axi CLK" *)
    input  wire                      clk_axi,
    output wire                      clk_adc,
    output wire                      clk_dac,
    (* X_INTERFACE_PARAMETER = "XIL_INTERFACENAME rst_n, POLARITY ACTIVE_LOW" *)
    (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 rst_n RST" *)
    input  wire                      rst_n,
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

    localparam [1:0] TX_MODE_SEL_FIXED   = 2'd0;
    localparam [1:0] QPSK_MODE_SEL_FIXED = FIXED_QPSK_MODE_SEL[1:0];
    localparam [1:0] QPSK_CFG_SYM_FIXED  = 2'b00;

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
        .tx_en(FIXED_TX_EN != 0),
        .rx_en(FIXED_RX_EN != 0),
        .tx_mode_sel(TX_MODE_SEL_FIXED),
        .tx_const_data({DAC_DW{1'b0}}),
        .tx_src_sel(1'b1),
        .qpsk_en(1'b1),
        .qpsk_mode_sel(QPSK_MODE_SEL_FIXED),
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
        .m_axis_rx_tdata(m_axis_rx_tdata),
        .m_axis_rx_tkeep(m_axis_rx_tkeep),
        .m_axis_rx_tvalid(m_axis_rx_tvalid),
        .m_axis_rx_tready(m_axis_rx_tready),
        .m_axis_rx_tlast(m_axis_rx_tlast)
    );

endmodule
