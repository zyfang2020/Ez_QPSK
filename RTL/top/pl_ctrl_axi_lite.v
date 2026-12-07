// -----------------------------------------------------------------------------
// Module: pl_ctrl_axi_lite
// Function: AXI4-Lite PS<->PL control & telemetry register bank for Ez_QPSK.
//           100% backward-compatible with v1 registers 0x00..0x0C, extended
//           with v2.1 telemetry, 1e-9+ PRBS7 BER engine, rolling ADC stats,
//           and 8192x32-bit BRAM snapshot readout.
//
// Register map (byte offset, 32-bit words, C_S_AXI_ADDR_WIDTH = 7):
//   0x00 REG_CTRL0      (R/W): [0]tx_en [1]rx_en [3:2]tx_mode [4]ber_en
//                              [5]ber_selftest [7:6]qpsk_mode_sel
//   0x04 REG_AMP        (R/W): [15:0]tx_gain_q8, [27:16]sine_amp
//   0x08 REG_FREQ       (R/W): [23:0]sine_phase_inc
//   0x0C REG_DC         (R/W): [11:0]dc_code, [31:16]MAGIC_ID (RO 0x5150)
//   0x10 REG_VERSION    (R)  : 32'h0002_0001 (v2.1: BER 1e-9 + 16K snap)
//   0x14 REG_RX_STAT    (R)  : [7:0]observe_rx_status [8]rx_lock [9]rx_sync
//                              [10]ber_running [11]ber_done [12]cap_busy [13]cap_done
//   0x18 REG_FREQ_WORD  (R)  : observe_frequency_word[31:0]
//   0x1C REG_ADC_STAT   (R)  : [9:0]adc_min [19:10]adc_max [31:20]adc_clip_sat
//   0x20 REG_BER_CTRL   (R/W): W:[0]start [1]stop [2]use_selftest
//                              R:[0]running [1]done [2]use_selftest
//   0x24 REG_BER_TGT_LO (R/W): Target total bits [31:0] (default 1,000,000,000)
//   0x28 REG_BER_TGT_HI (R/W): Target total bits [47:32] (0 = continuous)
//   0x2C REG_BER_BITS_LO(R)  : Measured bits [31:0] (latches [47:32] atomically)
//   0x30 REG_BER_BITS_HI(R)  : Measured bits [47:32] (atomic latch)
//   0x34 REG_BER_ERRS   (R)  : Bit errors [31:0] (saturating)
//   0x38 REG_BER_FRAMES (R)  : Completed frames [31:0]
//   0x3C REG_BER_LOSS   (R)  : [15:0]lock_loss_cnt
//   0x40 REG_CAP_CTRL   (R/W): W:[0]start [2:1]src(0=ADC16K,1=CarrierIQ,2=TimingIQ)
//                                [16:3]len_words(1..8192, 0=8192)
//                              R:[0]busy [1]done [3:2]active_src [29:16]captured_words
//   0x44 REG_CAP_ADDR   (R/W): [12:0]BRAM read pointer
//   0x48 REG_CAP_DATA   (R)  : BRAM 32-bit word (auto-increments read pointer)
//   0x4C REG_BER_MS     (R)  : BER run elapsed time in milliseconds
// -----------------------------------------------------------------------------
module pl_ctrl_axi_lite #(
    parameter integer C_S_AXI_ADDR_WIDTH     = 7,
    parameter integer C_S_AXI_DATA_WIDTH     = 32,
    parameter integer DEF_TX_EN              = 1,
    parameter integer DEF_RX_EN              = 1,
    parameter [1:0]   DEF_TX_MODE            = 2'd0,
    parameter integer DEF_BER_EN             = 1,
    parameter integer DEF_BER_SELFTEST       = 0,
    parameter [1:0]   DEF_QPSK_MODE_SEL      = 2'd2,
    parameter [15:0]  DEF_TX_GAIN_Q8         = 16'd1536,
    parameter [11:0]  DEF_SINE_AMP           = 12'd1247,
    parameter [23:0]  DEF_SINE_PHASE_INC     = 24'h11EB85,
    parameter [11:0]  DEF_DC_CODE            = 12'd2048
) (
    input  wire                            s_axi_aclk,
    input  wire                            s_axi_aresetn,
    // AXI4-Lite Write Address
    input  wire [C_S_AXI_ADDR_WIDTH-1:0]   s_axi_awaddr,
    input  wire [2:0]                      s_axi_awprot,
    input  wire                            s_axi_awvalid,
    output reg                             s_axi_awready,
    // AXI4-Lite Write Data
    input  wire [C_S_AXI_DATA_WIDTH-1:0]   s_axi_wdata,
    input  wire [C_S_AXI_DATA_WIDTH/8-1:0] s_axi_wstrb,
    input  wire                            s_axi_wvalid,
    output reg                             s_axi_wready,
    // AXI4-Lite Write Response
    output reg  [1:0]                      s_axi_bresp,
    output reg                             s_axi_bvalid,
    input  wire                            s_axi_bready,
    // AXI4-Lite Read Address
    input  wire [C_S_AXI_ADDR_WIDTH-1:0]   s_axi_araddr,
    input  wire [2:0]                      s_axi_arprot,
    input  wire                            s_axi_arvalid,
    output reg                             s_axi_arready,
    // AXI4-Lite Read Data
    output reg  [C_S_AXI_DATA_WIDTH-1:0]   s_axi_rdata,
    output reg  [1:0]                      s_axi_rresp,
    output reg                             s_axi_rvalid,
    input  wire                            s_axi_rready,
    // Decoded control outputs (s_axi_aclk domain)
    output wire                            ctrl_tx_en,
    output wire                            ctrl_rx_en,
    output wire [1:0]                      ctrl_tx_mode,
    output wire                            ctrl_ber_en,
    output wire                            ctrl_ber_selftest,
    output wire [1:0]                      ctrl_qpsk_mode_sel,
    output wire [15:0]                     ctrl_tx_gain_q8,
    output wire [11:0]                     ctrl_sine_amp,
    output wire [23:0]                     ctrl_sine_phase_inc,
    output wire [11:0]                     ctrl_dc_code,
    // Telemetry & monitor control interface (s_axi_aclk domain)
    input  wire [7:0]                      mon_rx_status,
    input  wire                            mon_rx_lock,
    input  wire                            mon_rx_sync,
    input  wire [31:0]                     mon_freq_word,
    input  wire [9:0]                      mon_adc_min,
    input  wire [9:0]                      mon_adc_max,
    input  wire [11:0]                     mon_adc_clip,
    // BER engine control & readback
    output reg                             mon_ber_start,
    output reg                             mon_ber_stop,
    output reg                             mon_ber_use_selftest,
    output wire [47:0]                     mon_ber_target_bits,
    input  wire                            mon_ber_running,
    input  wire                            mon_ber_done,
    input  wire [47:0]                     mon_ber_total_bits,
    input  wire [31:0]                     mon_ber_err_bits,
    input  wire [31:0]                     mon_ber_frame_cnt,
    input  wire [15:0]                     mon_ber_loss_cnt,
    input  wire [31:0]                     mon_ber_elapsed_ms,
    // Snapshot capture control & BRAM readback
    output reg                             mon_cap_start,
    output reg  [1:0]                      mon_cap_src_sel,
    output reg  [13:0]                     mon_cap_len_words,
    input  wire                            mon_cap_busy,
    input  wire                            mon_cap_done,
    input  wire [1:0]                      mon_cap_active_src,
    input  wire [13:0]                     mon_cap_captured_words,
    output reg  [12:0]                     mon_bram_rd_addr,
    input  wire [31:0]                     mon_bram_rd_data
);

localparam [15:0] MAGIC_ID   = 16'h5150;
localparam [31:0] VERSION_ID = 32'h0002_0001;

localparam [31:0] INIT_REG0 = {
    24'd0,
    DEF_QPSK_MODE_SEL[1:0],
    (DEF_BER_SELFTEST != 0) ? 1'b1 : 1'b0,
    (DEF_BER_EN       != 0) ? 1'b1 : 1'b0,
    DEF_TX_MODE[1:0],
    (DEF_RX_EN        != 0) ? 1'b1 : 1'b0,
    (DEF_TX_EN        != 0) ? 1'b1 : 1'b0
};
localparam [31:0] INIT_REG1 = {4'd0, DEF_SINE_AMP[11:0], DEF_TX_GAIN_Q8[15:0]};
localparam [31:0] INIT_REG2 = {8'd0, DEF_SINE_PHASE_INC[23:0]};
localparam [31:0] INIT_REG3 = {MAGIC_ID, 4'd0, DEF_DC_CODE[11:0]};

// Default BER target: 1,000,000,000 bits (1e9)
localparam [31:0] INIT_BER_TGT_LO = 32'd1000000000;
localparam [15:0] INIT_BER_TGT_HI = 16'd0;

reg [31:0] reg_ctrl0;
reg [31:0] reg_amp;
reg [31:0] reg_freq;
reg [31:0] reg_dc;
reg [31:0] reg_ber_tgt_lo;
reg [15:0] reg_ber_tgt_hi;
reg [15:0] ber_bits_hi_latch;

// Write channel state (supports independent AW/W ordering)
reg        aw_captured;
reg        w_captured;
reg [4:0]  aw_index;
reg [31:0] w_data_buf;
reg [3:0]  w_strb_buf;

// Read channel state (strictly asserts RVALID after AR handshake)
reg        ar_pending;
reg [4:0]  ar_index;

wire       wr_commit = aw_captured && w_captured && (!s_axi_bvalid || s_axi_bready);
wire [5:0] unused_prot = {s_axi_awprot, s_axi_arprot};

function [31:0] apply_wstrb;
    input [31:0] cur_val;
    input [31:0] new_val;
    input [3:0]  strb;
    begin
        apply_wstrb[7:0]   = strb[0] ? new_val[7:0]   : cur_val[7:0];
        apply_wstrb[15:8]  = strb[1] ? new_val[15:8]  : cur_val[15:8];
        apply_wstrb[23:16] = strb[2] ? new_val[23:16] : cur_val[23:16];
        apply_wstrb[31:24] = strb[3] ? new_val[31:24] : cur_val[31:24];
    end
endfunction

always @(posedge s_axi_aclk or negedge s_axi_aresetn) begin
    if (!s_axi_aresetn) begin
        reg_ctrl0            <= INIT_REG0;
        reg_amp              <= INIT_REG1;
        reg_freq             <= INIT_REG2;
        reg_dc               <= INIT_REG3;
        reg_ber_tgt_lo       <= INIT_BER_TGT_LO;
        reg_ber_tgt_hi       <= INIT_BER_TGT_HI;
        ber_bits_hi_latch    <= 16'd0;
        mon_ber_start        <= 1'b0;
        mon_ber_stop         <= 1'b0;
        mon_ber_use_selftest <= 1'b0;
        mon_cap_start        <= 1'b0;
        mon_cap_src_sel      <= 2'd0;
        mon_cap_len_words    <= 14'd8192;
        mon_bram_rd_addr     <= 13'd0;
        s_axi_awready        <= 1'b0;
        s_axi_wready         <= 1'b0;
        s_axi_bvalid         <= 1'b0;
        s_axi_bresp          <= 2'b00;
        aw_captured          <= 1'b0;
        w_captured           <= 1'b0;
        aw_index             <= 5'd0;
        w_data_buf           <= 32'd0;
        w_strb_buf           <= 4'd0;
        s_axi_arready        <= 1'b0;
        ar_pending           <= 1'b0;
        ar_index             <= 5'd0;
        s_axi_rvalid         <= 1'b0;
        s_axi_rresp          <= 2'b00;
        s_axi_rdata          <= 32'd0;
    end else begin
        // Default one-cycle pulses
        s_axi_awready <= 1'b0;
        s_axi_wready  <= 1'b0;
        s_axi_arready <= 1'b0;
        mon_ber_start <= 1'b0;
        mon_ber_stop  <= 1'b0;
        mon_cap_start <= 1'b0;

        // Capture write address
        if (!aw_captured && s_axi_awvalid && !s_axi_awready) begin
            s_axi_awready <= 1'b1;
            aw_captured   <= 1'b1;
            aw_index      <= s_axi_awaddr[6:2];
        end

        // Capture write data
        if (!w_captured && s_axi_wvalid && !s_axi_wready) begin
            s_axi_wready <= 1'b1;
            w_captured   <= 1'b1;
            w_data_buf   <= s_axi_wdata;
            w_strb_buf   <= s_axi_wstrb;
        end

        // Clear BVALID on handshake
        if (s_axi_bvalid && s_axi_bready) begin
            s_axi_bvalid <= 1'b0;
        end

        // Commit write once both AW and W are latched
        if (wr_commit) begin
            case (aw_index)
                5'h00: reg_ctrl0 <= apply_wstrb(reg_ctrl0, w_data_buf, w_strb_buf);
                5'h01: reg_amp   <= apply_wstrb(reg_amp,   w_data_buf, w_strb_buf);
                5'h02: reg_freq  <= apply_wstrb(reg_freq,  w_data_buf, w_strb_buf);
                5'h03: reg_dc    <= {MAGIC_ID, 4'd0,
                                     (w_strb_buf[1] ? w_data_buf[11:8] : reg_dc[11:8]),
                                     (w_strb_buf[0] ? w_data_buf[7:0]  : reg_dc[7:0])};
                5'h08: begin // 0x20 REG_BER_CTRL
                    mon_ber_start        <= w_data_buf[0];
                    mon_ber_stop         <= w_data_buf[1];
                    mon_ber_use_selftest <= w_data_buf[2];
                end
                5'h09: reg_ber_tgt_lo <= apply_wstrb(reg_ber_tgt_lo, w_data_buf, w_strb_buf); // 0x24
                5'h0A: reg_ber_tgt_hi <= w_data_buf[15:0];                                    // 0x28
                5'h10: begin // 0x40 REG_CAP_CTRL
                    mon_cap_start     <= w_data_buf[0];
                    mon_cap_src_sel   <= w_data_buf[2:1];
                    mon_cap_len_words <= w_data_buf[16:3];
                end
                5'h11: mon_bram_rd_addr <= w_data_buf[12:0]; // 0x44 REG_CAP_ADDR
                default: ;
            endcase
            aw_captured  <= 1'b0;
            w_captured   <= 1'b0;
            s_axi_bvalid <= 1'b1;
            s_axi_bresp  <= 2'b00;
        end

        // Read channel: accept AR on cycle T+1, present RVALID on cycle T+2
        if (s_axi_rvalid && s_axi_rready) begin
            s_axi_rvalid <= 1'b0;
        end
        if (!ar_pending && !s_axi_rvalid && s_axi_arvalid && !s_axi_arready) begin
            s_axi_arready <= 1'b1;
            ar_pending    <= 1'b1;
            ar_index      <= s_axi_araddr[6:2];
        end
        if (ar_pending && (!s_axi_rvalid || s_axi_rready)) begin
            ar_pending   <= 1'b0;
            s_axi_rvalid <= 1'b1;
            s_axi_rresp  <= 2'b00;
            case (ar_index)
                5'h00: s_axi_rdata <= reg_ctrl0;
                5'h01: s_axi_rdata <= reg_amp;
                5'h02: s_axi_rdata <= reg_freq;
                5'h03: s_axi_rdata <= {MAGIC_ID, 4'd0, reg_dc[11:0]};
                5'h04: s_axi_rdata <= VERSION_ID; // 0x10
                5'h05: s_axi_rdata <= {18'd0, mon_cap_done, mon_cap_busy,
                                       mon_ber_done, mon_ber_running,
                                       mon_rx_sync, mon_rx_lock, mon_rx_status}; // 0x14
                5'h06: s_axi_rdata <= mon_freq_word; // 0x18
                5'h07: s_axi_rdata <= {mon_adc_clip, mon_adc_max, mon_adc_min}; // 0x1C
                5'h08: s_axi_rdata <= {29'd0, mon_ber_use_selftest, mon_ber_done, mon_ber_running}; // 0x20
                5'h09: s_axi_rdata <= reg_ber_tgt_lo; // 0x24
                5'h0A: s_axi_rdata <= {16'd0, reg_ber_tgt_hi}; // 0x28
                5'h0B: begin // 0x2C REG_BER_BITS_LO (atomic latch of high 16 bits)
                    s_axi_rdata       <= mon_ber_total_bits[31:0];
                    ber_bits_hi_latch <= mon_ber_total_bits[47:32];
                end
                5'h0C: s_axi_rdata <= {16'd0, ber_bits_hi_latch}; // 0x30 REG_BER_BITS_HI
                5'h0D: s_axi_rdata <= mon_ber_err_bits;           // 0x34
                5'h0E: s_axi_rdata <= mon_ber_frame_cnt;          // 0x38
                5'h0F: s_axi_rdata <= {16'd0, mon_ber_loss_cnt};  // 0x3C
                5'h10: s_axi_rdata <= {2'd0, mon_cap_captured_words, 12'd0,
                                       mon_cap_active_src, mon_cap_done, mon_cap_busy}; // 0x40
                5'h11: s_axi_rdata <= {19'd0, mon_bram_rd_addr};  // 0x44
                5'h12: begin // 0x48 REG_CAP_DATA (returns prefetched word, auto-inc addr)
                    s_axi_rdata      <= mon_bram_rd_data;
                    mon_bram_rd_addr <= mon_bram_rd_addr + 13'd1;
                end
                5'h13: s_axi_rdata <= mon_ber_elapsed_ms;         // 0x4C
                default: s_axi_rdata <= 32'd0;
            endcase
        end
    end
end

assign ctrl_tx_en          = reg_ctrl0[0];
assign ctrl_rx_en          = reg_ctrl0[1];
assign ctrl_tx_mode        = reg_ctrl0[3:2];
assign ctrl_ber_en         = reg_ctrl0[4];
assign ctrl_ber_selftest   = reg_ctrl0[5];
assign ctrl_qpsk_mode_sel  = reg_ctrl0[7:6];
assign ctrl_tx_gain_q8     = reg_amp[15:0];
assign ctrl_sine_amp       = reg_amp[27:16];
assign ctrl_sine_phase_inc = reg_freq[23:0];
assign ctrl_dc_code        = reg_dc[11:0];
assign mon_ber_target_bits = {reg_ber_tgt_hi, reg_ber_tgt_lo};

endmodule
