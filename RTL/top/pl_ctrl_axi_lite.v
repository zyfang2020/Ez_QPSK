// -----------------------------------------------------------------------------
// Module: pl_ctrl_axi_lite
// Function: Lightweight AXI4-Lite PS->PL control register bank for Ez_QPSK.
//           No DMA and no PL->PS data path required; provides readback of
//           written control words plus a constant ID field in REG_DC[31:16].
//
// Register map (byte offset, 32-bit words):
//   0x00 REG_CTRL0:
//     [0]   tx_en          (1 = TX enabled, 0 = DAC idle at midscale 2048 / 0 V)
//     [1]   rx_en          (1 = RX demod & capture enabled)
//     [3:2] tx_mode        (0 = QPSK business, 1 = Pure Sine DDS, 2 = DC, 3 = Idle)
//     [4]   ber_en         (1 = J11 BER SPI output enabled)
//     [5]   ber_selftest   (1 = ideal PRBS7 frame generator -> BER SPI)
//     [7:6] qpsk_mode_sel  (0 = Gray, 1 = PRBS, 2 = 32-sync+256-PRBS7 frame, 3 = Const)
//   0x04 REG_AMP:
//     [15:0]  tx_gain_q8   (Q8 unsigned gain for QPSK business mode, default 1536)
//     [27:16] sine_amp     (12-bit unsigned peak amplitude 0..2047 for Sine DDS)
//   0x08 REG_FREQ:
//     [23:0]  sine_phase_inc (24-bit DDS frequency word, f = word * 100MHz / 2^24)
//   0x0C REG_DC:
//     [11:0]  dc_code      (12-bit unsigned DAC code 0..4095 for DC mode, 2048 = 0 V)
//     [31:16] MAGIC_ID     (read-only 16'h5150 = "QP")
// -----------------------------------------------------------------------------
module pl_ctrl_axi_lite #(
    parameter integer C_S_AXI_ADDR_WIDTH     = 4,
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
    output wire [11:0]                     ctrl_dc_code
);

localparam [15:0] MAGIC_ID = 16'h5150;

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

reg [31:0] reg_ctrl0;
reg [31:0] reg_amp;
reg [31:0] reg_freq;
reg [31:0] reg_dc;

// Write channel state (supports independent AW/W ordering)
reg        aw_captured;
reg        w_captured;
reg [1:0]  aw_index;
reg [31:0] w_data_buf;
reg [3:0]  w_strb_buf;

// Read channel state (strictly asserts RVALID after AR handshake)
reg        ar_pending;
reg [1:0]  ar_index;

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
        reg_ctrl0     <= INIT_REG0;
        reg_amp       <= INIT_REG1;
        reg_freq      <= INIT_REG2;
        reg_dc        <= INIT_REG3;
        s_axi_awready <= 1'b0;
        s_axi_wready  <= 1'b0;
        s_axi_bvalid  <= 1'b0;
        s_axi_bresp   <= 2'b00;
        aw_captured   <= 1'b0;
        w_captured    <= 1'b0;
        aw_index      <= 2'd0;
        w_data_buf    <= 32'd0;
        w_strb_buf    <= 4'd0;
        s_axi_arready <= 1'b0;
        ar_pending    <= 1'b0;
        ar_index      <= 2'd0;
        s_axi_rvalid  <= 1'b0;
        s_axi_rresp   <= 2'b00;
        s_axi_rdata   <= 32'd0;
    end else begin
        // Default one-cycle ready pulses
        s_axi_awready <= 1'b0;
        s_axi_wready  <= 1'b0;
        s_axi_arready <= 1'b0;

        // Capture write address
        if (!aw_captured && s_axi_awvalid && !s_axi_awready) begin
            s_axi_awready <= 1'b1;
            aw_captured   <= 1'b1;
            aw_index      <= s_axi_awaddr[3:2];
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
                2'd0: reg_ctrl0 <= apply_wstrb(reg_ctrl0, w_data_buf, w_strb_buf);
                2'd1: reg_amp   <= apply_wstrb(reg_amp,   w_data_buf, w_strb_buf);
                2'd2: reg_freq  <= apply_wstrb(reg_freq,  w_data_buf, w_strb_buf);
                2'd3: reg_dc    <= {MAGIC_ID, 4'd0,
                                    (w_strb_buf[1] ? w_data_buf[11:8] : reg_dc[11:8]),
                                    (w_strb_buf[0] ? w_data_buf[7:0]  : reg_dc[7:0])};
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
            ar_index      <= s_axi_araddr[3:2];
        end
        if (ar_pending && (!s_axi_rvalid || s_axi_rready)) begin
            ar_pending   <= 1'b0;
            s_axi_rvalid <= 1'b1;
            s_axi_rresp  <= 2'b00;
            case (ar_index)
                2'd0: s_axi_rdata <= reg_ctrl0;
                2'd1: s_axi_rdata <= reg_amp;
                2'd2: s_axi_rdata <= reg_freq;
                2'd3: s_axi_rdata <= {MAGIC_ID, 4'd0, reg_dc[11:0]};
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

endmodule
