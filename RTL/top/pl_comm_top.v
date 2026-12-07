// -----------------------------------------------------------------------------
// 模块: pl_comm_top
// 功能: 当前阶段 PL 最小可运行通信链路顶层
// TX: (tx_test_pattern | qpsk_test_gen/external_sym -> qpsk_tx_single_dac) -> ad9762_driver
// RX: ad9215_capture -> async_fifo -> pkt_gen -> axis_to_dma_pkt -> AXIS DMA
// 说明:
//   - TX/RX 采用独立使能: tx_en / rx_en
//   - tx_en=0 时，ad9762_driver 在 HOLD_LAST=0 配置下持续输出 0 电平
// -----------------------------------------------------------------------------
module pl_comm_top #(
    parameter integer ADC_DW = 10,
    parameter integer DAC_DW = 12,
    parameter integer RX_DW = 16,
    parameter integer FIFO_DEPTH = 2048,
    parameter integer PKT_LEN = 100000,
    parameter integer ENABLE_BER = 0,
    parameter integer BER_SELFTEST = 0,
    parameter integer TX_GAIN_Q8 = 1536
) (
    // 时钟与全局复位
    // 当前约定：
    // - clk_axi 作为 AXI/DMA 时钟输入
    // - clk_io 作为 ADC/DAC 采样侧时钟输入
    // - clk_adc / clk_dac 直接转发 clk_io 到板外器件
    // - ADC 侧使用 clk_adc 的相反边沿做采样，以形成半周期错开
    input  wire                      clk_io,
    output wire                      clk_adc,
    input  wire                      clk_axi,
    output wire                      clk_dac,
    input  wire                      rst_n,
    // 板级 ADC / DAC 数据口
    input  wire [ADC_DW-1:0]         adc_data,
    output wire [DAC_DW-1:0]         dac_data,
    // TX/RX 总使能
    input  wire                      tx_en,
    input  wire                      rx_en,
    // TX 测试源配置
    input  wire [1:0]                tx_mode_sel,
    input  wire [DAC_DW-1:0]         tx_const_data,
    // TX 源选择: 0=tx_test_pattern, 1=QPSK 调制链
    input  wire                      tx_src_sel,
    // TX 信号模式: 0=QPSK业务, 1=纯正弦DDS, 2=直流/测试源, 3=静默(0V中点)
    input  wire [1:0]                tx_sig_mode,
    // 动态幅频与 BER 控制口
    input  wire [15:0]               cfg_tx_gain_q8,
    input  wire [23:0]               cfg_sine_phase_inc,
    input  wire [DAC_DW-1:0]         cfg_sine_amp,
    input  wire                      cfg_ber_en,
    input  wire                      cfg_ber_selftest,
    // QPSK 内部测试源配置
    input  wire                      qpsk_en,
    input  wire [1:0]                qpsk_mode_sel,
    input  wire [1:0]                qpsk_cfg_sym,
    // QPSK 符号输入选择: 0=内部 qpsk_test_gen, 1=预留流接口 qpsk_sym_*
    input  wire                      qpsk_src_sel,
    input  wire [1:0]                qpsk_sym_data,
    input  wire                      qpsk_sym_valid,
    output wire                      qpsk_sym_ready,
    // PL-side online RX payload stream and acquisition status.
    output wire [1:0]                rx_sym,
    output wire                      rx_valid,
    output wire                      rx_lock,
    output wire                      rx_sync,
    // Scope-friendly serial symbol outputs. Each accepted 2-bit QPSK symbol is
    // emitted MSB-first at 25 clocks/bit (4 Mbit/s at the fixed 100 MHz point).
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
    output wire [7:0]                observe_rx_status,
    // Un-gated monitor taps for on-chip web telemetry / BER / snapshot BRAM
    output wire [ADC_DW-1:0]         mon_adc_sample,
    output wire                      mon_adc_valid,
    output wire [1:0]                mon_frame_sym,
    output wire                      mon_frame_valid,
    output wire                      mon_frame_start,
    // 输出到 AXI DMA S2MM 的 AXIS 口
    output wire [RX_DW-1:0]          m_axis_rx_tdata,
    output wire [((RX_DW+7)/8)-1:0]  m_axis_rx_tkeep,
    output wire                      m_axis_rx_tvalid,
    input  wire                      m_axis_rx_tready,
    output wire                      m_axis_rx_tlast
);

wire rst_n_adc;
wire rst_n_axi;
wire rst_n_dac;

wire [DAC_DW-1:0] tx_test_data;
wire tx_test_valid;
wire tx_test_ready;

wire [DAC_DW-1:0] tx_qpsk_data;
wire tx_qpsk_valid;
wire tx_qpsk_ready;

wire [DAC_DW-1:0] tx_sine_data;
wire tx_sine_valid;
wire tx_sine_ready;

wire [DAC_DW-1:0] tx_data;
wire tx_valid;
wire tx_ready;
wire tx_test_path_en;
wire tx_qpsk_path_en;
wire tx_sine_path_en;

wire [1:0] qpsk_gen_sym;
wire qpsk_gen_valid;
wire qpsk_gen_ready;

wire [1:0] qpsk_mux_sym;
wire qpsk_mux_valid;
wire qpsk_mux_ready;

(* IOB = "TRUE" *) reg scope_tx_bit_reg;
(* IOB = "TRUE" *) reg scope_rx_bit_reg;
reg [1:0] scope_tx_sym_reg;
reg [1:0] scope_rx_sym_reg;
reg [4:0] scope_tx_bit_count;
reg [4:0] scope_rx_bit_count;
reg scope_tx_serial_active;
reg scope_rx_serial_active;

wire [RX_DW-1:0] cap_data;
wire cap_valid;
wire cap_ready;
wire cap_valid_gated;
wire [1:0] frame_sym;
wire frame_valid;
wire frame_start;

wire [RX_DW-1:0] fifo_data;
wire fifo_valid;
wire fifo_ready;

wire [RX_DW-1:0] pkt_data;
wire pkt_valid;
wire pkt_ready;
wire pkt_last;

localparam [23:0] QPSK_TX_PHASE_INC_DEFAULT = 24'h11EB85;
localparam [31:0] QPSK_RX_PHASE_INC_DEFAULT = 32'h11EB851F;

// ADC / DAC 板级时钟直接由独立的采样侧时钟输入驱动。
assign clk_adc = clk_io;
assign clk_dac = clk_io;

// 各时钟域复位同步
reset_sync u_reset_sync_adc (
    .clk(clk_adc),
    .rst_n_in(rst_n),
    .rst_n_out(rst_n_adc)
);

reset_sync u_reset_sync_axi (
    .clk(clk_axi),
    .rst_n_in(rst_n),
    .rst_n_out(rst_n_axi)
);

reset_sync u_reset_sync_dac (
    .clk(clk_dac),
    .rst_n_in(rst_n),
    .rst_n_out(rst_n_dac)
);

// TX: 产生测试/直流数据
tx_test_pattern #(
    .DW(DAC_DW)
) u_tx_test_pattern (
    .clk(clk_dac),
    .rst_n(rst_n_dac),
    .en(tx_test_path_en),
    .mode_sel(tx_mode_sel),
    .cfg_const(tx_const_data),
    .m_data(tx_test_data),
    .m_valid(tx_test_valid),
    .m_ready(tx_test_ready)
);

// TX: 高纯度调频调幅纯正弦波 DDS
tx_sine_dds #(
    .DAC_DW(DAC_DW),
    .PHASE_W(24)
) u_tx_sine_dds (
    .clk(clk_dac),
    .rst_n(rst_n_dac),
    .en(tx_sine_path_en),
    .cfg_phase_inc(cfg_sine_phase_inc),
    .cfg_amp(cfg_sine_amp),
    .m_data(tx_sine_data),
    .m_valid(tx_sine_valid),
    .m_ready(tx_sine_ready)
);

// TX: QPSK 内部符号源
qpsk_test_gen u_qpsk_test_gen (
    .clk(clk_dac),
    .rst_n(rst_n_dac),
    .en(tx_qpsk_path_en),
    .mode_sel(qpsk_mode_sel),
    .cfg_sym(qpsk_cfg_sym),
    .m_sym(qpsk_gen_sym),
    .m_valid(qpsk_gen_valid),
    .m_ready(qpsk_gen_ready)
);

// QPSK 符号输入复用（当前主要使用内部源；外部接口保留）
assign qpsk_mux_sym   = qpsk_src_sel ? qpsk_sym_data  : qpsk_gen_sym;
assign qpsk_mux_valid = tx_qpsk_path_en ? (qpsk_src_sel ? qpsk_sym_valid : qpsk_gen_valid) : 1'b0;
assign qpsk_gen_ready = ((!qpsk_src_sel) && tx_qpsk_path_en) ? qpsk_mux_ready : 1'b0;
assign qpsk_sym_ready = (qpsk_src_sel && tx_qpsk_path_en) ? qpsk_mux_ready : 1'b0;

// Serialize each accepted TX symbol MSB-first. The fixed design point is
// 100 MHz / 2 Msym/s, so each of the two bits occupies 25 clocks (4 Mbit/s).
always @(posedge clk_dac or negedge rst_n_dac) begin
    if (!rst_n_dac) begin
        scope_tx_bit_reg       <= 1'b0;
        scope_tx_sym_reg       <= 2'b00;
        scope_tx_bit_count     <= 5'd0;
        scope_tx_serial_active <= 1'b0;
    end else if (!tx_qpsk_path_en) begin
        scope_tx_bit_reg       <= 1'b0;
        scope_tx_sym_reg       <= 2'b00;
        scope_tx_bit_count     <= 5'd0;
        scope_tx_serial_active <= 1'b0;
    end else if (qpsk_mux_valid && qpsk_mux_ready) begin
        scope_tx_bit_reg       <= qpsk_mux_sym[1];
        scope_tx_sym_reg       <= qpsk_mux_sym;
        scope_tx_bit_count     <= 5'd0;
        scope_tx_serial_active <= 1'b1;
    end else if (scope_tx_serial_active) begin
        if (scope_tx_bit_count == 5'd24) begin
            scope_tx_bit_reg       <= scope_tx_sym_reg[0];
            scope_tx_serial_active <= 1'b0;
        end else begin
            scope_tx_bit_count <= scope_tx_bit_count + 5'd1;
        end
    end
end

assign scope_tx_bit = scope_tx_bit_reg;

// TX: QPSK 符号 -> 成型 -> 上变频 -> DAC 采样流
qpsk_tx_single_dac #(
    .DAC_DW(DAC_DW),
    .SYM_W(12),
    .MIX_W(18),
    .GAIN_W(22),
    .PHASE_W(24),
    .SHAPER_SPS(50),
    .SHAPER_BETA_SEL(2),
    .TX_GAIN_NUM(6),
    .TX_GAIN_Q8(TX_GAIN_Q8),
    .USE_CFG_GAIN(1)
) u_qpsk_tx_single_dac (
    .clk(clk_dac),
    .rst_n(rst_n_dac),
    .s_sym(qpsk_mux_sym),
    .s_valid(qpsk_mux_valid),
    .s_ready(qpsk_mux_ready),
    .cfg_rrc_beta_sel(2'd2),
    .cfg_phase_inc(QPSK_TX_PHASE_INC_DEFAULT),
    .cfg_tx_gain_q8(cfg_tx_gain_q8),
    .m_data(tx_qpsk_data),
    .m_valid(tx_qpsk_valid),
    .m_ready(tx_qpsk_ready),
    .observe_tx(observe_tx)
);

assign tx_qpsk_path_en = tx_en && (tx_sig_mode == 2'd0) && tx_src_sel && qpsk_en;
assign tx_sine_path_en = tx_en && (tx_sig_mode == 2'd1);
assign tx_test_path_en = tx_en && ((tx_sig_mode == 2'd2) || ((tx_sig_mode == 2'd0) && (!tx_src_sel)));

assign tx_data       = tx_qpsk_path_en ? tx_qpsk_data :
                       tx_sine_path_en ? tx_sine_data :
                       tx_test_path_en ? tx_test_data :
                       {1'b1, {(DAC_DW-1){1'b0}}};
assign tx_valid      = tx_qpsk_path_en ? tx_qpsk_valid :
                       tx_sine_path_en ? tx_sine_valid :
                       tx_test_path_en ? tx_test_valid :
                       1'b0;
assign tx_qpsk_ready = tx_qpsk_path_en ? tx_ready : 1'b0;
assign tx_sine_ready = tx_sine_path_en ? tx_ready : 1'b0;
assign tx_test_ready = tx_test_path_en ? tx_ready : 1'b0;

// TX: 推送到 DAC
ad9762_driver #(
    .DW(DAC_DW),
    .UPDATE_NEGEDGE(1),
    // TX 关闭时输出模拟 0 V 中点 (2048)，适配直流耦合后端
    .HOLD_LAST(0),
    .IDLE_DATA({1'b1, {(DAC_DW-1){1'b0}}})
) u_ad9762_driver (
    .clk_dac(clk_dac),
    .rst_n(rst_n_dac),
    .s_data(tx_data),
    .s_valid(tx_valid),
    .s_ready(tx_ready),
    .dac_data(dac_data)
);

// RX: ADC 并口适配为流
ad9215_capture #(
    .ADC_DW(ADC_DW),
    .OUT_DW(RX_DW),
    .SAMPLE_NEGEDGE(0)
) u_ad9215_capture (
    .clk_adc(clk_adc),
    .rst_n(rst_n_adc),
    .adc_data(adc_data),
    .m_data(cap_data),
    .m_valid(cap_valid),
    .m_ready(cap_ready)
);

assign cap_valid_gated = cap_valid & rx_en;

// RX: online QPSK demod branch. Register the negedge-captured ADC sample onto
// posedge clk_adc first so rx_adc_frontend gets a full 10 ns cycle instead of
// a 5 ns half-cycle path; the existing async FIFO/DMA path remains independent.
reg [ADC_DW-1:0] demod_adc_d1;
reg              demod_adc_v1;
always @(posedge clk_adc or negedge rst_n_adc) begin
    if (!rst_n_adc) begin
        demod_adc_d1 <= {ADC_DW{1'b0}};
        demod_adc_v1 <= 1'b0;
    end else begin
        demod_adc_d1 <= cap_data[ADC_DW-1:0];
        demod_adc_v1 <= cap_valid;
    end
end

qpsk_rx_demod #(
    .ADC_DW(ADC_DW),
    .PHASE_W(32)
) u_qpsk_rx_demod (
    .clk(clk_adc),
    .rst_n(rst_n_adc),
    .en(rx_en),
    .s_adc(demod_adc_d1),
    .s_valid(demod_adc_v1),
    .cfg_phase_inc(QPSK_RX_PHASE_INC_DEFAULT),
    .m_sym(rx_sym),
    .m_valid(rx_valid),
    .m_lock(rx_lock),
    .m_sync(rx_sync),
    .frame_sym(frame_sym),
    .frame_valid(frame_valid),
    .frame_start(frame_start),
    .observe_ddc(observe_ddc),
    .observe_rrc(observe_rrc),
    .observe_agc(observe_agc),
    .observe_timing(observe_timing),
    .observe_carrier(observe_carrier),
    .observe_frequency_word(observe_frequency_word),
    .observe_rx_status(observe_rx_status)
);

generate
    if (ENABLE_BER != 0) begin : gen_ber
        wire       ber_locked;
        wire [1:0] ber_sym;
        wire       ber_sym_valid;
        wire       ber_frame_start;
        wire       frame_dropped;
        wire       ber_spi_data;
        wire       ber_spi_sck;
        wire       ber_spi_nss;

        // 2 Msym/s ideal reference frame generator (32-sym sync + 256-sym PRBS7)
        // dynamically selectable via cfg_ber_selftest.
        localparam [63:0] BER_SYNC_WORD  = 64'h3897_DDCA_927A_314C;
        localparam [6:0]  BER_PRBS7_SEED = 7'h5D;

        reg [5:0] st_clk_cnt;
        reg [8:0] st_sym_pos;
        reg [6:0] st_lfsr;
        reg [1:0] st_sym;
        reg       st_valid;
        reg       st_frame_start;

        always @(posedge clk_adc or negedge rst_n_adc) begin
            if (!rst_n_adc) begin
                st_clk_cnt     <= 6'd0;
                st_sym_pos     <= 9'd0;
                st_lfsr        <= BER_PRBS7_SEED;
                st_sym         <= 2'b00;
                st_valid       <= 1'b0;
                st_frame_start <= 1'b0;
            end else if (!(cfg_ber_en && cfg_ber_selftest)) begin
                st_clk_cnt     <= 6'd0;
                st_sym_pos     <= 9'd0;
                st_lfsr        <= BER_PRBS7_SEED;
                st_sym         <= 2'b00;
                st_valid       <= 1'b0;
                st_frame_start <= 1'b0;
            end else begin
                st_valid       <= 1'b0;
                st_frame_start <= 1'b0;
                if (st_clk_cnt == 6'd49) begin
                    st_clk_cnt     <= 6'd0;
                    st_valid       <= 1'b1;
                    st_frame_start <= (st_sym_pos == 9'd0);
                    if (st_sym_pos < 9'd32) begin
                        st_sym <= BER_SYNC_WORD[63 - (st_sym_pos << 1) -: 2];
                        if (st_sym_pos == 9'd31)
                            st_lfsr <= BER_PRBS7_SEED;
                    end else begin
                        st_sym  <= st_lfsr[1:0];
                        st_lfsr <= {st_lfsr[5:0], st_lfsr[6] ^ st_lfsr[5]};
                    end
                    if (st_sym_pos == 9'd287)
                        st_sym_pos <= 9'd0;
                    else
                        st_sym_pos <= st_sym_pos + 9'd1;
                end else begin
                    st_clk_cnt <= st_clk_cnt + 6'd1;
                end
            end
        end

        assign ber_locked      = cfg_ber_en ? (cfg_ber_selftest ? 1'b1          : rx_lock)     : 1'b0;
        assign ber_sym         = cfg_ber_selftest ? st_sym         : frame_sym;
        assign ber_sym_valid   = cfg_ber_en ? (cfg_ber_selftest ? st_valid       : frame_valid) : 1'b0;
        assign ber_frame_start = cfg_ber_en ? (cfg_ber_selftest ? st_frame_start : frame_start) : 1'b0;

        rx_ber_spi u_rx_ber_spi (
            .clk(clk_adc),
            .rst_n(rst_n_adc),
            .locked(ber_locked),
            .symbol(ber_sym),
            .symbol_valid(ber_sym_valid),
            .frame_start(ber_frame_start),
            .ber_data(ber_spi_data),
            .ber_sck(ber_spi_sck),
            .ber_nss(ber_spi_nss),
            .frame_dropped(frame_dropped)
        );
        assign ber_data    = cfg_ber_en ? ber_spi_data : 1'b0;
        assign ber_sck     = cfg_ber_en ? ber_spi_sck  : 1'b0;
        assign ber_nss     = cfg_ber_en ? ber_spi_nss  : 1'b1;
        assign observe_ber = {frame_dropped, ber_frame_start, ber_nss, ber_sck, ber_data};
    end else begin : gen_no_ber
        assign ber_data = 1'b0;
        assign ber_sck = 1'b0;
        assign ber_nss = 1'b1;
        assign observe_ber = 5'b00100;
    end
endgenerate

// Serialize each recovered payload symbol with the same MSB-first, 25-clock bit
// convention as TX. Gaps without rx_valid hold the last emitted payload bit.
always @(posedge clk_adc or negedge rst_n_adc) begin
    if (!rst_n_adc) begin
        scope_rx_bit_reg       <= 1'b0;
        scope_rx_sym_reg       <= 2'b00;
        scope_rx_bit_count     <= 5'd0;
        scope_rx_serial_active <= 1'b0;
    end else if (!rx_en) begin
        scope_rx_bit_reg       <= 1'b0;
        scope_rx_sym_reg       <= 2'b00;
        scope_rx_bit_count     <= 5'd0;
        scope_rx_serial_active <= 1'b0;
    end else if (rx_valid) begin
        scope_rx_bit_reg       <= rx_sym[1];
        scope_rx_sym_reg       <= rx_sym;
        scope_rx_bit_count     <= 5'd0;
        scope_rx_serial_active <= 1'b1;
    end else if (scope_rx_serial_active) begin
        if (scope_rx_bit_count == 5'd24) begin
            scope_rx_bit_reg       <= scope_rx_sym_reg[0];
            scope_rx_serial_active <= 1'b0;
        end else begin
            scope_rx_bit_count <= scope_rx_bit_count + 5'd1;
        end
    end
end

assign scope_rx_bit = scope_rx_bit_reg;

assign mon_adc_sample  = cap_data[ADC_DW-1:0];
assign mon_adc_valid   = cap_valid;
assign mon_frame_sym   = frame_sym;
assign mon_frame_valid = frame_valid;
assign mon_frame_start = frame_start;

// RX: ADC -> AXI 跨时钟域
stream_async_fifo #(
    .DW(RX_DW),
    .DEPTH(FIFO_DEPTH)
) u_stream_async_fifo (
    .s_clk(clk_adc),
    .s_rst_n(rst_n_adc),
    .s_data(cap_data),
    .s_valid(cap_valid_gated),
    .s_ready(cap_ready),
    .m_clk(clk_axi),
    .m_rst_n(rst_n_axi),
    .m_data(fifo_data),
    .m_valid(fifo_valid),
    .m_ready(fifo_ready)
);

// RX: 固定长度分包，产生 last
stream_pkt_gen #(
    .DW(RX_DW),
    .PKT_LEN(PKT_LEN)
) u_stream_pkt_gen (
    .clk(clk_axi),
    .rst_n(rst_n_axi),
    .s_data(fifo_data),
    .s_valid(fifo_valid),
    .s_ready(fifo_ready),
    .m_data(pkt_data),
    .m_valid(pkt_valid),
    .m_ready(pkt_ready),
    .m_last(pkt_last)
);

// RX: 内部流 -> AXI-Stream(DMA)
axis_to_dma_pkt #(
    .DW(RX_DW)
) u_axis_to_dma_pkt (
    .s_data(pkt_data),
    .s_valid(pkt_valid),
    .s_ready(pkt_ready),
    .s_last(pkt_last),
    .m_axis_tdata(m_axis_rx_tdata),
    .m_axis_tkeep(m_axis_rx_tkeep),
    .m_axis_tvalid(m_axis_rx_tvalid),
    .m_axis_tready(m_axis_rx_tready),
    .m_axis_tlast(m_axis_rx_tlast)
);

endmodule
