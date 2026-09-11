// -----------------------------------------------------------------------------
// Complex receive root-raised-cosine FIR wrapper.  Coefficients and filtering
// are wholly contained in the generated qpsk_rx_rrc_fir IP.
// -----------------------------------------------------------------------------
module rx_rrc_filter (
    input  wire                    clk,
    input  wire                    rst_n,
    input  wire                    en,
    input  wire signed [19:0]      s_i,
    input  wire signed [19:0]      s_q,
    input  wire                    s_valid,
    output wire signed [19:0]      m_i,
    output wire signed [19:0]      m_q,
    output wire                    m_valid
);

// Measured AXIS input-to-output latency, including the IP interface stages.
// XCI C_LATENCY=17 describes the core; the generated interface takes 19 clocks.
localparam integer IP_LATENCY = 19;
localparam integer HISTORY_SAMPLES = 41;
localparam integer OUTPUT_SHIFT = 17;

wire [23:0] i_s_axis_data_tdata;
wire [23:0] q_s_axis_data_tdata;
wire        i_s_axis_data_tready;
wire        q_s_axis_data_tready;
wire        i_m_axis_data_tvalid;
wire        q_m_axis_data_tvalid;
wire [39:0] i_m_axis_data_tdata;
wire [39:0] q_m_axis_data_tdata;

wire signed [38:0] i_full_precision;
wire signed [38:0] q_full_precision;
wire signed [39:0] i_rounded;
wire signed [39:0] q_rounded;

reg [IP_LATENCY-1:0] valid_pipe;
reg [IP_LATENCY-1:0] clean_pipe;
reg [5:0] history_fill;

wire input_accepted = en && s_valid
                    && i_s_axis_data_tready && q_s_axis_data_tready;
wire input_history_clean = input_accepted
                         && (history_fill >= HISTORY_SAMPLES - 1);

function signed [39:0] round_q17;
    input signed [38:0] value;
    reg signed [39:0] magnitude;
    begin
        if (value[38]) begin
            magnitude = -$signed({value[38], value});
            round_q17 = -((magnitude + 40'sd65536) >>> OUTPUT_SHIFT);
        end else begin
            magnitude = $signed({value[38], value});
            round_q17 = (magnitude + 40'sd65536) >>> OUTPUT_SHIFT;
        end
    end
endfunction

function signed [19:0] saturate20;
    input signed [39:0] value;
    begin
        if (value > 40'sd524287) begin
            saturate20 = 20'sd524287;
        end else if (value < -40'sd524288) begin
            saturate20 = -20'sd524288;
        end else begin
            saturate20 = value[19:0];
        end
    end
endfunction

assign i_s_axis_data_tdata = {{4{s_i[19]}}, s_i};
assign q_s_axis_data_tdata = {{4{s_q[19]}}, s_q};
assign i_full_precision = $signed(i_m_axis_data_tdata[38:0]);
assign q_full_precision = $signed(q_m_axis_data_tdata[38:0]);
assign i_rounded = round_q17(i_full_precision);
assign q_rounded = round_q17(q_full_precision);

qpsk_rx_rrc_fir u_qpsk_rx_rrc_fir_i (
    .aclk                 (clk),
    .s_axis_data_tvalid   (en && s_valid),
    .s_axis_data_tready   (i_s_axis_data_tready),
    .s_axis_data_tdata    (i_s_axis_data_tdata),
    .m_axis_data_tvalid   (i_m_axis_data_tvalid),
    .m_axis_data_tdata    (i_m_axis_data_tdata)
);

qpsk_rx_rrc_fir u_qpsk_rx_rrc_fir_q (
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
        history_fill <= 6'd0;
    end else if (!en) begin
        valid_pipe <= {IP_LATENCY{1'b0}};
        clean_pipe <= {IP_LATENCY{1'b0}};
        history_fill <= 6'd0;
    end else begin
        valid_pipe <= {valid_pipe[IP_LATENCY-2:0], input_accepted};
        clean_pipe <= {clean_pipe[IP_LATENCY-2:0], input_history_clean};
        if (input_accepted && history_fill < HISTORY_SAMPLES)
            history_fill <= history_fill + 1'b1;
    end
end

assign m_i = saturate20(i_rounded);
assign m_q = saturate20(q_rounded);
assign m_valid = en && clean_pipe[IP_LATENCY-1]
               && i_m_axis_data_tvalid && q_m_axis_data_tvalid;

// synopsys translate_off
always @(posedge clk) begin
    if (rst_n && en) begin
        if (s_valid && (!i_s_axis_data_tready || !q_s_axis_data_tready)) begin
            $error("rx_rrc_filter input backpressure is not permitted");
        end
        if (i_s_axis_data_tready != q_s_axis_data_tready) begin
            $error("rx_rrc_filter I/Q input ready mismatch");
        end
        if (i_m_axis_data_tvalid != q_m_axis_data_tvalid) begin
            $error("rx_rrc_filter I/Q output valid mismatch");
        end
        if ((i_m_axis_data_tvalid || q_m_axis_data_tvalid)
            != valid_pipe[IP_LATENCY-1]) begin
            $error("rx_rrc_filter AXIS latency does not match IP_LATENCY");
        end
    end
end
// synopsys translate_on

endmodule
