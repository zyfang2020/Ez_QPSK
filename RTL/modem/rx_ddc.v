// -----------------------------------------------------------------------------
// Real-input DDC.  The generated DDS tag aligns each ADC sample to its NCO.
// -----------------------------------------------------------------------------
module rx_ddc (
    input  wire                    clk,
    input  wire                    rst_n,
    input  wire                    en,
    input  wire signed [11:0]      s_sample,
    input  wire                    s_valid,
    input  wire [31:0]             cfg_phase_inc,
    output wire signed [17:0]      m_i,
    output wire signed [17:0]      m_q,
    output wire                    m_valid
);

localparam integer DDS_IP_LATENCY = 6;

reg [31:0] phase_acc;
wire signed [15:0] dds_cos;
wire signed [15:0] dds_sin;
wire signed [11:0] aligned_sample;
wire [11:0] dds_tag;
wire dds_valid;

wire signed [27:0] i_product;
wire signed [27:0] q_product;
wire signed [28:0] i_rounded;
wire signed [28:0] q_rounded;

function signed [28:0] round_q15;
    input signed [27:0] value;
    reg signed [28:0] magnitude;
    begin
        if (value[27]) begin
            magnitude = -$signed({value[27], value});
            round_q15 = -((magnitude + 29'sd16384) >>> 15);
        end else begin
            magnitude = $signed({value[27], value});
            round_q15 = (magnitude + 29'sd16384) >>> 15;
        end
    end
endfunction

function signed [17:0] saturate18;
    input signed [28:0] value;
    begin
        if (value > 29'sd131071) begin
            saturate18 = 18'sd131071;
        end else if (value < -29'sd131072) begin
            saturate18 = -18'sd131072;
        end else begin
            saturate18 = value[17:0];
        end
    end
endfunction

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        phase_acc <= 32'd0;
    end else if (!en) begin
        phase_acc <= 32'd0;
    end else if (s_valid) begin
        phase_acc <= phase_acc + cfg_phase_inc;
    end
end

rx_dds_wrapper #(
    .PHASE_W    (32),
    .TAG_W      (12),
    .IP_LATENCY (DDS_IP_LATENCY)
) u_rx_dds_wrapper (
    .clk      (clk),
    .rst_n    (rst_n),
    .en       (en),
    .s_phase  (phase_acc),
    .s_tag    (s_sample),
    .s_valid  (s_valid),
    .m_cos    (dds_cos),
    .m_sin    (dds_sin),
    .m_tag    (dds_tag),
    .m_valid  (dds_valid)
);

assign aligned_sample = $signed(dds_tag);
assign i_product = aligned_sample * dds_cos;
// Q = x * (-sin).  Negate the widened product to retain -32768 exactly.
assign q_product = -(aligned_sample * dds_sin);
assign i_rounded = round_q15(i_product);
assign q_rounded = round_q15(q_product);

assign m_i = saturate18(i_rounded);
assign m_q = saturate18(q_rounded);
assign m_valid = dds_valid;

endmodule
