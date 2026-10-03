// -----------------------------------------------------------------------------
// Slow complex AGC using a power IIR and bounded power-of-two gain.  Gain is
// updated only after signal hysteresis has declared a real input present, so a
// quiet input cannot walk the gain upward into permanent saturation.
// -----------------------------------------------------------------------------
module rx_agc #(
    // Pre-gain RRC sample units: complex RMS 64 on / 32 off.
    parameter [40:0] SIGNAL_ON_POWER   = 41'd4096,
    parameter [40:0] SIGNAL_OFF_POWER  = 41'd1024
) (
    input  wire                    clk,
    input  wire                    rst_n,
    input  wire                    en,
    input  wire signed [19:0]      s_i,
    input  wire signed [19:0]      s_q,
    input  wire                    s_valid,
    output wire signed [17:0]      m_i,
    output wire signed [17:0]      m_q,
    output wire                    m_valid,
    output wire                    signal_present
);

localparam integer POWER_IIR_SHIFT  = 10;
localparam integer TARGET_MAG_MSB   = 14;
localparam integer MIN_GAIN_SHIFT   = -6;
localparam integer MAX_GAIN_SHIFT   = 6;
localparam integer SIGNAL_ON_COUNT  = 64;
localparam integer SIGNAL_OFF_COUNT = 256;

reg [40:0] power_state;
reg [6:0]  signal_on_samples;
reg [8:0]  signal_off_samples;
reg signed [7:0] gain_shift;
reg signed [17:0] i_reg;
reg signed [17:0] q_reg;
reg valid_reg;
reg signal_present_reg;
reg [5:0] gain_update_count;
reg [4:0] power_valid_pipe;
reg signed [19:0] sample_i_p0;
reg signed [19:0] sample_q_p0;
reg signed [7:0] gain_shift_p0;
reg signed [39:0] i_square_p1;
reg signed [39:0] q_square_p1;
reg signed [26:0] scaled_i_p1;
reg signed [26:0] scaled_q_p1;
reg [40:0] power_sample_p2;
reg signed [41:0] power_error_p3;
reg [40:0] power_next_p4;
reg [40:0] gain_update_power;
reg gain_update_pending;

function integer power_msb;
    input [40:0] value;
    integer index;
    begin
        power_msb = 0;
        for (index = 0; index < 41; index = index + 1) begin
            if (value[index]) begin
                power_msb = index;
            end
        end
    end
endfunction

function signed [7:0] requested_gain_shift;
    input [40:0] power;
    integer raw_shift;
    begin
        if (power == 41'd0) begin
            requested_gain_shift = 8'sd0;
        end else begin
            raw_shift = (2 * TARGET_MAG_MSB) - power_msb(power);
            raw_shift = raw_shift >>> 1;
            if (raw_shift > MAX_GAIN_SHIFT) begin
                requested_gain_shift = MAX_GAIN_SHIFT;
            end else if (raw_shift < MIN_GAIN_SHIFT) begin
                requested_gain_shift = MIN_GAIN_SHIFT;
            end else begin
                requested_gain_shift = raw_shift;
            end
        end
    end
endfunction

function signed [26:0] block_scale;
    input signed [19:0] value;
    input signed [7:0] shift_amount;
    reg signed [26:0] extended_value;
    reg signed [26:0] magnitude;
    reg signed [26:0] rounded_magnitude;
    integer right_shift;
    begin
        extended_value = {{7{value[19]}}, value};
        if (shift_amount >= 0) begin
            block_scale = extended_value <<< shift_amount;
        end else begin
            right_shift = -shift_amount;
            if (extended_value[26]) begin
                magnitude = -extended_value;
                rounded_magnitude = (magnitude + (27'sd1 <<< (right_shift - 1)))
                                  >>> right_shift;
                block_scale = -rounded_magnitude;
            end else begin
                rounded_magnitude = (extended_value
                                   + (27'sd1 <<< (right_shift - 1))) >>> right_shift;
                block_scale = rounded_magnitude;
            end
        end
    end
endfunction

function signed [17:0] saturate18;
    input signed [26:0] value;
    begin
        if (value > 27'sd131071) begin
            saturate18 = 18'sd131071;
        end else if (value < -27'sd131072) begin
            saturate18 = -18'sd131072;
        end else begin
            saturate18 = value[17:0];
        end
    end
endfunction

// Keep the RRC output, squaring, IIR update and gain decision in separate
// pipeline stages.  RRC valid samples are ten sample-clock cycles apart in the
// configured chain, so the recursive power update commits before the next one.
wire signed [41:0] power_next_p3 = $signed({1'b0, power_state})
                                 + (power_error_p3 >>> POWER_IIR_SHIFT);

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        power_state        <= 41'd0;
        signal_on_samples  <= 7'd0;
        signal_off_samples <= 9'd0;
        gain_shift         <= 8'sd0;
        gain_update_count  <= 6'd0;
        signal_present_reg <= 1'b0;
        i_reg              <= 18'sd0;
        q_reg              <= 18'sd0;
        valid_reg          <= 1'b0;
        power_valid_pipe   <= 5'd0;
        gain_update_pending <= 1'b0;
    end else if (!en) begin
        power_state        <= 41'd0;
        signal_on_samples  <= 7'd0;
        signal_off_samples <= 9'd0;
        gain_shift         <= 8'sd0;
        gain_update_count  <= 6'd0;
        signal_present_reg <= 1'b0;
        i_reg              <= 18'sd0;
        q_reg              <= 18'sd0;
        valid_reg          <= 1'b0;
        power_valid_pipe   <= 5'd0;
        gain_update_pending <= 1'b0;
    end else begin
        power_valid_pipe[0]   <= s_valid;
        power_valid_pipe[4:1] <= power_valid_pipe[3:0];
        valid_reg              <= power_valid_pipe[1];
        gain_update_pending    <= 1'b0;

        if (s_valid) begin
            sample_i_p0  <= s_i;
            sample_q_p0  <= s_q;
            gain_shift_p0 <= gain_shift;
        end

        if (power_valid_pipe[0]) begin
            i_square_p1 <= sample_i_p0 * sample_i_p0;
            q_square_p1 <= sample_q_p0 * sample_q_p0;
            scaled_i_p1 <= block_scale(sample_i_p0, gain_shift_p0);
            scaled_q_p1 <= block_scale(sample_q_p0, gain_shift_p0);
        end

        if (power_valid_pipe[1]) begin
            power_sample_p2 <= {1'b0, i_square_p1} + {1'b0, q_square_p1};
            i_reg <= saturate18(scaled_i_p1);
            q_reg <= saturate18(scaled_q_p1);
        end

        if (power_valid_pipe[2]) begin
            power_error_p3 <= $signed({1'b0, power_sample_p2})
                            - $signed({1'b0, power_state});
        end

        if (power_valid_pipe[3]) begin
            power_next_p4 <= power_next_p3[40:0];
        end

        if (gain_update_pending) begin
            gain_shift <= requested_gain_shift(gain_update_power);
        end

        if (power_valid_pipe[4]) begin
            power_state <= power_next_p4;

            if (power_next_p4 >= SIGNAL_ON_POWER) begin
                signal_off_samples <= 9'd0;
                if (!signal_present_reg) begin
                    if (signal_on_samples == SIGNAL_ON_COUNT - 1) begin
                        signal_present_reg <= 1'b1;
                        signal_on_samples <= signal_on_samples;
                    end else begin
                        signal_on_samples <= signal_on_samples + 1'b1;
                    end
                end else begin
                    signal_on_samples <= signal_on_samples;
                end
            end else if (power_next_p4 <= SIGNAL_OFF_POWER) begin
                signal_on_samples <= 7'd0;
                if (signal_present_reg) begin
                    if (signal_off_samples == SIGNAL_OFF_COUNT - 1) begin
                        signal_present_reg <= 1'b0;
                        signal_off_samples <= signal_off_samples;
                    end else begin
                        signal_off_samples <= signal_off_samples + 1'b1;
                    end
                end else begin
                    signal_off_samples <= 9'd0;
                end
            end else begin
                signal_on_samples <= 7'd0;
                signal_off_samples <= 9'd0;
            end

            if (!signal_present_reg) begin
                gain_shift <= 8'sd0;
                gain_update_count <= 6'd0;
            end else if (gain_update_count == 6'd63) begin
                gain_update_power <= power_next_p4;
                gain_update_pending <= 1'b1;
                gain_update_count <= 6'd0;
            end else begin
                gain_update_count <= gain_update_count + 1'b1;
            end
        end
    end
end

assign m_i = i_reg;
assign m_q = q_reg;
assign m_valid = valid_reg;
assign signal_present = signal_present_reg;

endmodule
