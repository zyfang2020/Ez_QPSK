// -----------------------------------------------------------------------------
// 100 MHz complex decimating FIR wrapper.  The generated FIR IP uses a
// byte-aligned AXI payload; only bits [17:0] of the 24-bit input and bits
// [35:0] of the 40-bit output carry filter data.
// -----------------------------------------------------------------------------
module rx_decim_fir (
    input  wire                    clk,
    input  wire                    rst_n,
    input  wire                    en,
    input  wire signed [17:0]      s_i,
    input  wire signed [17:0]      s_q,
    input  wire                    s_valid,
    output wire signed [19:0]      m_i,
    output wire signed [19:0]      m_q,
    output wire                    m_valid
);

// Measured AXIS input-to-output latency, including the generated interface.
// XCI C_LATENCY=12 describes the core; the wrapper observes 14 pipeline stages.
localparam integer IP_LATENCY = 14;
// FIR Compiler pads the 87 nonzero taps by six positions on each side; the
// oldest nonzero coefficient is therefore at delay 92.
localparam integer HISTORY_SAMPLES = 93;
localparam integer OUTPUT_SHIFT = 17;

wire [23:0] i_s_axis_data_tdata;
wire [23:0] q_s_axis_data_tdata;
wire        i_s_axis_data_tready;
wire        q_s_axis_data_tready;
wire        i_m_axis_data_tvalid;
wire        q_m_axis_data_tvalid;
wire [39:0] i_m_axis_data_tdata;
wire [39:0] q_m_axis_data_tdata;

wire signed [35:0] i_full_precision;
wire signed [35:0] q_full_precision;
wire signed [36:0] i_rounded;
wire signed [36:0] q_rounded;

reg [IP_LATENCY-1:0] valid_pipe;
reg [IP_LATENCY-1:0] clean_pipe;
reg [6:0] history_fill;

wire input_accepted = en && s_valid
                    && i_s_axis_data_tready && q_s_axis_data_tready;
// The sample that replaces the oldest nonzero history position is clean.
wire input_history_clean = input_accepted
                         && (history_fill >= HISTORY_SAMPLES - 1);

function signed [36:0] round_q17;
    input signed [35:0] value;
    reg signed [36:0] magnitude;
    begin
        if (value[35]) begin
            magnitude = -$signed({value[35], value});
            round_q17 = -((magnitude + 37'sd65536) >>> OUTPUT_SHIFT);
        end else begin
            magnitude = $signed({value[35], value});
            round_q17 = (magnitude + 37'sd65536) >>> OUTPUT_SHIFT;
        end
    end
endfunction

function signed [19:0] saturate20;
    input signed [36:0] value;
    begin
        if (value > 37'sd524287) begin
            saturate20 = 20'sd524287;
        end else if (value < -37'sd524288) begin
            saturate20 = -20'sd524288;
        end else begin
            saturate20 = value[19:0];
        end
    end
endfunction

assign i_s_axis_data_tdata = {{6{s_i[17]}}, s_i};
assign q_s_axis_data_tdata = {{6{s_q[17]}}, s_q};
assign i_full_precision = $signed(i_m_axis_data_tdata[35:0]);
assign q_full_precision = $signed(q_m_axis_data_tdata[35:0]);
assign i_rounded = round_q17(i_full_precision);
assign q_rounded = round_q17(q_full_precision);

qpsk_rx_decim_fir u_qpsk_rx_decim_fir_i (
    .aclk                 (clk),
    .s_axis_data_tvalid   (en && s_valid),
    .s_axis_data_tready   (i_s_axis_data_tready),
    .s_axis_data_tdata    (i_s_axis_data_tdata),
    .m_axis_data_tvalid   (i_m_axis_data_tvalid),
    .m_axis_data_tdata    (i_m_axis_data_tdata)
);

qpsk_rx_decim_fir u_qpsk_rx_decim_fir_q (
    .aclk                 (clk),
    .s_axis_data_tvalid   (en && s_valid),
    .s_axis_data_tready   (q_s_axis_data_tready),
    .s_axis_data_tdata    (q_s_axis_data_tdata),
    .m_axis_data_tvalid   (q_m_axis_data_tvalid),
    .m_axis_data_tdata    (q_m_axis_data_tdata)
);

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        valid_pipe <= {IP_LATENCY{1'b0}};
        clean_pipe <= {IP_LATENCY{1'b0}};
        history_fill <= 7'd0;
    end else if (!en) begin
        valid_pipe <= {IP_LATENCY{1'b0}};
        clean_pipe <= {IP_LATENCY{1'b0}};
        history_fill <= 7'd0;
    end else begin
        valid_pipe <= {valid_pipe[IP_LATENCY-2:0], input_accepted};
        clean_pipe <= {clean_pipe[IP_LATENCY-2:0], input_history_clean};
        if (input_accepted && history_fill < HISTORY_SAMPLES)
            history_fill <= history_fill + 1'b1;
    end
end

assign m_i = saturate20(i_rounded);
assign m_q = saturate20(q_rounded);
// The generated AXIS valid is authoritative.  The delayed accepted-sample tag
// protects runtime reset/enable restarts because the IP itself has no reset.
assign m_valid = en && clean_pipe[IP_LATENCY-1]
               && i_m_axis_data_tvalid && q_m_axis_data_tvalid;

// synopsys translate_off
always @(posedge clk) begin
    if (rst_n && en) begin
        if (s_valid && (!i_s_axis_data_tready || !q_s_axis_data_tready)) begin
            $error("rx_decim_fir input backpressure is not permitted");
        end
        if (i_s_axis_data_tready != q_s_axis_data_tready) begin
            $error("rx_decim_fir I/Q input ready mismatch");
        end
        if (i_m_axis_data_tvalid != q_m_axis_data_tvalid) begin
            $error("rx_decim_fir I/Q output valid mismatch");
        end
        if ((i_m_axis_data_tvalid || q_m_axis_data_tvalid)
            && !valid_pipe[IP_LATENCY-1]) begin
            $error("rx_decim_fir AXIS latency does not match IP_LATENCY");
        end
    end
end
// synopsys translate_on

endmodule
