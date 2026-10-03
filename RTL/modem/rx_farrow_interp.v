// -----------------------------------------------------------------------------
// Four-point cubic Lagrange interpolator in Farrow (Horner) form.
// s_mu is Q0.16 and locates the result between s_*_0 and s_*_p1.
// -----------------------------------------------------------------------------
module rx_farrow_interp (
    input  wire                    clk,
    input  wire                    rst_n,
    input  wire                    en,
    input  wire signed [17:0]      s_i_m1,
    input  wire signed [17:0]      s_i_0,
    input  wire signed [17:0]      s_i_p1,
    input  wire signed [17:0]      s_i_p2,
    input  wire signed [17:0]      s_q_m1,
    input  wire signed [17:0]      s_q_0,
    input  wire signed [17:0]      s_q_p1,
    input  wire signed [17:0]      s_q_p2,
    input  wire [15:0]             s_mu,
    input  wire                    s_valid,
    output wire signed [17:0]      m_i,
    output wire signed [17:0]      m_q,
    output wire                    m_valid
);

// Multiplying the polynomial by six removes the /2 and /6 terms from the
// Farrow coefficients.  The final symmetric divide-by-six restores amplitude.
// This is the specified four-point Lagrange polynomial in Horner form:
// y = (b0 + u*(b1 + u*(b2 + u*b3))) / 6.
localparam integer FARROW_W = 27;
localparam integer GUARD_FRAC = 8;
localparam integer STAGE_W = FARROW_W + GUARD_FRAC;
localparam integer PRODUCT_W = STAGE_W + 17;

// Horner stages retain GUARD_FRAC fractional bits.  Multiplication by Q0.16
// mu returns to that guarded format with symmetric round-to-nearest.  Each
// multiply, guarded add, final divide and saturation occupies its own pipeline
// stage so the interpolator can close timing at the 100 MHz sample clock.
function signed [STAGE_W-1:0] round_mu_guard;
    input signed [PRODUCT_W-1:0] value;
    reg signed [PRODUCT_W:0] magnitude;
    begin
        if (value[PRODUCT_W-1]) begin
            magnitude = -$signed({value[PRODUCT_W-1], value});
            round_mu_guard = -((magnitude + 53'sd32768) >>> 16);
        end else begin
            magnitude = $signed({value[PRODUCT_W-1], value});
            round_mu_guard = (magnitude + 53'sd32768) >>> 16;
        end
    end
endfunction

function signed [17:0] saturate18;
    input signed [FARROW_W-1:0] value;
    begin
        if (value > 27'sd131071) begin
            saturate18 = 18'sd131071;
        end else if (value < -27'sd131072) begin
            saturate18 = 18'sh2_0000;
        end else begin
            saturate18 = value[17:0];
        end
    end
endfunction

wire signed [FARROW_W-1:0] i_m1 = {{(FARROW_W-18){s_i_m1[17]}}, s_i_m1};
wire signed [FARROW_W-1:0] i_0  = {{(FARROW_W-18){s_i_0[17]}},  s_i_0};
wire signed [FARROW_W-1:0] i_p1 = {{(FARROW_W-18){s_i_p1[17]}}, s_i_p1};
wire signed [FARROW_W-1:0] i_p2 = {{(FARROW_W-18){s_i_p2[17]}}, s_i_p2};
wire signed [FARROW_W-1:0] q_m1 = {{(FARROW_W-18){s_q_m1[17]}}, s_q_m1};
wire signed [FARROW_W-1:0] q_0  = {{(FARROW_W-18){s_q_0[17]}},  s_q_0};
wire signed [FARROW_W-1:0] q_p1 = {{(FARROW_W-18){s_q_p1[17]}}, s_q_p1};
wire signed [FARROW_W-1:0] q_p2 = {{(FARROW_W-18){s_q_p2[17]}}, s_q_p2};
wire signed [16:0] mu_signed = $signed({1'b0, s_mu});

wire signed [FARROW_W-1:0] i_b0 = (i_0 <<< 2) + (i_0 <<< 1);
wire signed [FARROW_W-1:0] i_b1 = -(i_m1 <<< 1) - (i_0 + (i_0 <<< 1))
                                + (i_p1 <<< 2) + (i_p1 <<< 1) - i_p2;
wire signed [FARROW_W-1:0] i_b2 = (i_m1 + (i_m1 <<< 1)) - (i_0 <<< 2) - (i_0 <<< 1)
                                + (i_p1 + (i_p1 <<< 1));
wire signed [FARROW_W-1:0] i_b3 = -i_m1 + (i_0 + (i_0 <<< 1))
                                - (i_p1 + (i_p1 <<< 1)) + i_p2;
wire signed [FARROW_W-1:0] q_b0 = (q_0 <<< 2) + (q_0 <<< 1);
wire signed [FARROW_W-1:0] q_b1 = -(q_m1 <<< 1) - (q_0 + (q_0 <<< 1))
                                + (q_p1 <<< 2) + (q_p1 <<< 1) - q_p2;
wire signed [FARROW_W-1:0] q_b2 = (q_m1 + (q_m1 <<< 1)) - (q_0 <<< 2) - (q_0 <<< 1)
                                + (q_p1 + (q_p1 <<< 1));
wire signed [FARROW_W-1:0] q_b3 = -q_m1 + (q_0 + (q_0 <<< 1))
                                - (q_p1 + (q_p1 <<< 1)) + q_p2;

wire signed [STAGE_W-1:0] i_b0_guard = $signed({{GUARD_FRAC{i_b0[FARROW_W-1]}}, i_b0}) <<< GUARD_FRAC;
wire signed [STAGE_W-1:0] i_b1_guard = $signed({{GUARD_FRAC{i_b1[FARROW_W-1]}}, i_b1}) <<< GUARD_FRAC;
wire signed [STAGE_W-1:0] i_b2_guard = $signed({{GUARD_FRAC{i_b2[FARROW_W-1]}}, i_b2}) <<< GUARD_FRAC;
wire signed [STAGE_W-1:0] i_b3_guard = $signed({{GUARD_FRAC{i_b3[FARROW_W-1]}}, i_b3}) <<< GUARD_FRAC;
wire signed [STAGE_W-1:0] q_b0_guard = $signed({{GUARD_FRAC{q_b0[FARROW_W-1]}}, q_b0}) <<< GUARD_FRAC;
wire signed [STAGE_W-1:0] q_b1_guard = $signed({{GUARD_FRAC{q_b1[FARROW_W-1]}}, q_b1}) <<< GUARD_FRAC;
wire signed [STAGE_W-1:0] q_b2_guard = $signed({{GUARD_FRAC{q_b2[FARROW_W-1]}}, q_b2}) <<< GUARD_FRAC;
wire signed [STAGE_W-1:0] q_b3_guard = $signed({{GUARD_FRAC{q_b3[FARROW_W-1]}}, q_b3}) <<< GUARD_FRAC;

reg signed [STAGE_W-1:0] s0_i_b0;
reg signed [STAGE_W-1:0] s0_i_b1;
reg signed [STAGE_W-1:0] s0_i_b2;
reg signed [STAGE_W-1:0] s0_i_b3;
reg signed [STAGE_W-1:0] s0_q_b0;
reg signed [STAGE_W-1:0] s0_q_b1;
reg signed [STAGE_W-1:0] s0_q_b2;
reg signed [STAGE_W-1:0] s0_q_b3;
reg signed [16:0] s0_mu;

reg signed [PRODUCT_W-1:0] s1_i_mu3_product;
reg signed [PRODUCT_W-1:0] s1_q_mu3_product;
reg signed [STAGE_W-1:0] s1_i_b0;
reg signed [STAGE_W-1:0] s1_i_b1;
reg signed [STAGE_W-1:0] s1_i_b2;
reg signed [STAGE_W-1:0] s1_q_b0;
reg signed [STAGE_W-1:0] s1_q_b1;
reg signed [STAGE_W-1:0] s1_q_b2;
reg signed [16:0] s1_mu;

reg signed [STAGE_W-1:0] s2_i_h2;
reg signed [STAGE_W-1:0] s2_q_h2;
reg signed [STAGE_W-1:0] s2_i_b0;
reg signed [STAGE_W-1:0] s2_i_b1;
reg signed [STAGE_W-1:0] s2_q_b0;
reg signed [STAGE_W-1:0] s2_q_b1;
reg signed [16:0] s2_mu;

reg signed [PRODUCT_W-1:0] s3_i_mu2_product;
reg signed [PRODUCT_W-1:0] s3_q_mu2_product;
reg signed [STAGE_W-1:0] s3_i_b0;
reg signed [STAGE_W-1:0] s3_i_b1;
reg signed [STAGE_W-1:0] s3_q_b0;
reg signed [STAGE_W-1:0] s3_q_b1;
reg signed [16:0] s3_mu;

reg signed [STAGE_W-1:0] s4_i_h1;
reg signed [STAGE_W-1:0] s4_q_h1;
reg signed [STAGE_W-1:0] s4_i_b0;
reg signed [STAGE_W-1:0] s4_q_b0;
reg signed [16:0] s4_mu;

reg signed [PRODUCT_W-1:0] s5_i_mu1_product;
reg signed [PRODUCT_W-1:0] s5_q_mu1_product;
reg signed [STAGE_W-1:0] s5_i_b0;
reg signed [STAGE_W-1:0] s5_q_b0;

reg signed [STAGE_W-1:0] s6_i_sum;
reg signed [STAGE_W-1:0] s6_q_sum;
reg [STAGE_W:0] s7_i_magnitude;
reg [STAGE_W:0] s7_q_magnitude;
reg s7_i_negative;
reg s7_q_negative;
reg [25:0] s8_i_scaled;
reg [25:0] s8_q_scaled;
reg s8_i_negative;
reg s8_q_negative;
(* use_dsp = "yes" *) reg [57:0] s9_i_magic_product;
(* use_dsp = "yes" *) reg [57:0] s9_q_magic_product;
reg s9_i_negative;
reg s9_q_negative;
reg signed [FARROW_W-1:0] s10_i_value;
reg signed [FARROW_W-1:0] s10_q_value;
reg [10:0] valid_pipe;

wire signed [STAGE_W:0] s6_i_extended = {s6_i_sum[STAGE_W-1], s6_i_sum};
wire signed [STAGE_W:0] s6_q_extended = {s6_q_sum[STAGE_W-1], s6_q_sum};
wire [STAGE_W:0] s6_i_abs = s6_i_sum[STAGE_W-1] ? -s6_i_extended
                                                 :  s6_i_extended;
wire [STAGE_W:0] s6_q_abs = s6_q_sum[STAGE_W-1] ? -s6_q_extended
                                                 :  s6_q_extended;

reg signed [17:0] i_reg;
reg signed [17:0] q_reg;
reg valid_reg;

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        i_reg     <= 18'sd0;
        q_reg     <= 18'sd0;
        valid_reg <= 1'b0;
        valid_pipe <= 11'd0;
    end else if (!en) begin
        i_reg     <= 18'sd0;
        q_reg     <= 18'sd0;
        valid_reg <= 1'b0;
        valid_pipe <= 11'd0;
    end else begin
        valid_pipe[0]   <= s_valid;
        valid_pipe[10:1] <= valid_pipe[9:0];
        valid_reg        <= valid_pipe[10];

        if (s_valid) begin
            s0_i_b0 <= i_b0_guard;
            s0_i_b1 <= i_b1_guard;
            s0_i_b2 <= i_b2_guard;
            s0_i_b3 <= i_b3_guard;
            s0_q_b0 <= q_b0_guard;
            s0_q_b1 <= q_b1_guard;
            s0_q_b2 <= q_b2_guard;
            s0_q_b3 <= q_b3_guard;
            s0_mu   <= mu_signed;
        end
        if (valid_pipe[0]) begin
            s1_i_mu3_product <= s0_i_b3 * s0_mu;
            s1_q_mu3_product <= s0_q_b3 * s0_mu;
            s1_i_b0 <= s0_i_b0;
            s1_i_b1 <= s0_i_b1;
            s1_i_b2 <= s0_i_b2;
            s1_q_b0 <= s0_q_b0;
            s1_q_b1 <= s0_q_b1;
            s1_q_b2 <= s0_q_b2;
            s1_mu   <= s0_mu;
        end
        if (valid_pipe[1]) begin
            s2_i_h2 <= s1_i_b2 + round_mu_guard(s1_i_mu3_product);
            s2_q_h2 <= s1_q_b2 + round_mu_guard(s1_q_mu3_product);
            s2_i_b0 <= s1_i_b0;
            s2_i_b1 <= s1_i_b1;
            s2_q_b0 <= s1_q_b0;
            s2_q_b1 <= s1_q_b1;
            s2_mu   <= s1_mu;
        end
        if (valid_pipe[2]) begin
            s3_i_mu2_product <= s2_i_h2 * s2_mu;
            s3_q_mu2_product <= s2_q_h2 * s2_mu;
            s3_i_b0 <= s2_i_b0;
            s3_i_b1 <= s2_i_b1;
            s3_q_b0 <= s2_q_b0;
            s3_q_b1 <= s2_q_b1;
            s3_mu   <= s2_mu;
        end
        if (valid_pipe[3]) begin
            s4_i_h1 <= s3_i_b1 + round_mu_guard(s3_i_mu2_product);
            s4_q_h1 <= s3_q_b1 + round_mu_guard(s3_q_mu2_product);
            s4_i_b0 <= s3_i_b0;
            s4_q_b0 <= s3_q_b0;
            s4_mu   <= s3_mu;
        end
        if (valid_pipe[4]) begin
            s5_i_mu1_product <= s4_i_h1 * s4_mu;
            s5_q_mu1_product <= s4_q_h1 * s4_mu;
            s5_i_b0 <= s4_i_b0;
            s5_q_b0 <= s4_q_b0;
        end
        if (valid_pipe[5]) begin
            s6_i_sum <= s5_i_b0 + round_mu_guard(s5_i_mu1_product);
            s6_q_sum <= s5_q_b0 + round_mu_guard(s5_q_mu1_product);
        end
        if (valid_pipe[6]) begin
            s7_i_magnitude <= s6_i_abs;
            s7_q_magnitude <= s6_q_abs;
            s7_i_negative  <= s6_i_sum[STAGE_W-1];
            s7_q_negative  <= s6_q_sum[STAGE_W-1];
        end
        if (valid_pipe[7]) begin
            // floor((abs(value) + 768) / 1536) is exactly
            // floor(((abs(value) + 768) >> 9) / 3).
            s8_i_scaled   <= (s7_i_magnitude + 36'd768) >> 9;
            s8_q_scaled   <= (s7_q_magnitude + 36'd768) >> 9;
            s8_i_negative <= s7_i_negative;
            s8_q_negative <= s7_q_negative;
        end
        if (valid_pipe[8]) begin
            // For every 32-bit unsigned n, floor(n/3) equals
            // (n * 0xAAAAAAAB) >> 33.  The operands here are only 26 bits.
            s9_i_magic_product <= s8_i_scaled * 32'hAAAA_AAAB;
            s9_q_magic_product <= s8_q_scaled * 32'hAAAA_AAAB;
            s9_i_negative <= s8_i_negative;
            s9_q_negative <= s8_q_negative;
        end
        if (valid_pipe[9]) begin
            s10_i_value <= s9_i_negative
                ? -$signed({2'b00, s9_i_magic_product[57:33]})
                :  $signed({2'b00, s9_i_magic_product[57:33]});
            s10_q_value <= s9_q_negative
                ? -$signed({2'b00, s9_q_magic_product[57:33]})
                :  $signed({2'b00, s9_q_magic_product[57:33]});
        end
        if (valid_pipe[10]) begin
            i_reg <= saturate18(s10_i_value);
            q_reg <= saturate18(s10_q_value);
        end
    end
end

assign m_i = i_reg;
assign m_q = q_reg;
assign m_valid = valid_reg;

endmodule
