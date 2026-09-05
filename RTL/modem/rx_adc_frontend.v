// -----------------------------------------------------------------------------
// ADC offset-binary conversion and slow DC removal for the RX chain.
// -----------------------------------------------------------------------------
module rx_adc_frontend (
    input  wire                    clk,
    input  wire                    rst_n,
    input  wire                    en,
    input  wire [9:0]              s_adc,
    input  wire                    s_valid,
    output wire signed [11:0]      m_sample,
    output wire                    m_valid
);

localparam integer DC_FRAC  = 12;
localparam integer DC_SHIFT = 10;
localparam integer DC_W     = 24;
localparam signed [DC_W:0] ROUND_ONE = {{DC_W{1'b0}}, 1'b1};

reg signed [DC_W-1:0] dc_state;
reg signed [11:0]     sample_reg;
reg                   valid_reg;

wire signed [11:0] centered_sample;
wire signed [DC_W-1:0] dc_estimate;
wire signed [DC_W-1:0] centered_ext;
wire signed [DC_W-1:0] centered_fixed;
wire signed [DC_W-1:0] dc_error;
wire signed [DC_W-1:0] dc_step;
wire signed [DC_W-1:0] corrected_sample;

function signed [DC_W-1:0] round_shift;
    input signed [DC_W-1:0] value;
    input integer shift;
    reg signed [DC_W:0] magnitude;
    reg signed [DC_W:0] rounded_magnitude;
    begin
        if (value[DC_W-1]) begin
            magnitude = -$signed({value[DC_W-1], value});
            rounded_magnitude = (magnitude + (ROUND_ONE <<< (shift-1))) >>> shift;
            round_shift = -rounded_magnitude;
        end else begin
            magnitude = $signed({value[DC_W-1], value});
            rounded_magnitude = (magnitude + (ROUND_ONE <<< (shift-1))) >>> shift;
            round_shift = rounded_magnitude;
        end
    end
endfunction

assign centered_sample = $signed({1'b0, s_adc}) - 12'sd512;
assign dc_estimate = round_shift(dc_state, DC_FRAC);
assign centered_ext = {{(DC_W-12){centered_sample[11]}}, centered_sample};
assign centered_fixed = centered_ext <<< DC_FRAC;
assign dc_error = centered_fixed - dc_state;
assign dc_step = round_shift(dc_error, DC_SHIFT);
assign corrected_sample = centered_ext - dc_estimate;

assign m_sample = sample_reg;
assign m_valid = valid_reg;

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        dc_state  <= {DC_W{1'b0}};
        sample_reg <= 12'sd0;
        valid_reg <= 1'b0;
    end else if (!en) begin
        dc_state  <= {DC_W{1'b0}};
        sample_reg <= 12'sd0;
        valid_reg <= 1'b0;
    end else begin
        valid_reg <= s_valid;
        if (s_valid) begin
            dc_state <= dc_state + dc_step;

            if (corrected_sample > 24'sd2047) begin
                sample_reg <= 12'sd2047;
            end else if (corrected_sample < -24'sd2048) begin
                sample_reg <= -12'sd2048;
            end else begin
                sample_reg <= corrected_sample[11:0];
            end
        end
    end
end

endmodule
