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
// mu returns to that guarded format with symmetric round-to-nearest.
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

// The final operation divides the six-scaled polynomial by six and removes
// the retained fractional guard bits in one symmetric rounding step.
function signed [FARROW_W-1:0] round_div6_guard;
    input signed [STAGE_W-1:0] value;
    reg signed [STAGE_W:0] magnitude;
    begin
        if (value[STAGE_W-1]) begin
            magnitude = -$signed({value[STAGE_W-1], value});
            round_div6_guard = -((magnitude + 36'sd768) / 36'sd1536);
        end else begin
            magnitude = $signed({value[STAGE_W-1], value});
            round_div6_guard = (magnitude + 36'sd768) / 36'sd1536;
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

wire signed [PRODUCT_W-1:0] i_mu3_product = i_b3_guard * mu_signed;
wire signed [STAGE_W-1:0] i_h2 = i_b2_guard + round_mu_guard(i_mu3_product);
wire signed [PRODUCT_W-1:0] i_mu2_product = i_h2 * mu_signed;
wire signed [STAGE_W-1:0] i_h1 = i_b1_guard + round_mu_guard(i_mu2_product);
wire signed [PRODUCT_W-1:0] i_mu1_product = i_h1 * mu_signed;
wire signed [FARROW_W-1:0] i_value = round_div6_guard(i_b0_guard + round_mu_guard(i_mu1_product));
wire signed [PRODUCT_W-1:0] q_mu3_product = q_b3_guard * mu_signed;
wire signed [STAGE_W-1:0] q_h2 = q_b2_guard + round_mu_guard(q_mu3_product);
wire signed [PRODUCT_W-1:0] q_mu2_product = q_h2 * mu_signed;
wire signed [STAGE_W-1:0] q_h1 = q_b1_guard + round_mu_guard(q_mu2_product);
wire signed [PRODUCT_W-1:0] q_mu1_product = q_h1 * mu_signed;
wire signed [FARROW_W-1:0] q_value = round_div6_guard(q_b0_guard + round_mu_guard(q_mu1_product));

reg signed [17:0] i_reg;
reg signed [17:0] q_reg;
reg valid_reg;

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        i_reg     <= 18'sd0;
        q_reg     <= 18'sd0;
        valid_reg <= 1'b0;
    end else if (!en) begin
        i_reg     <= 18'sd0;
        q_reg     <= 18'sd0;
        valid_reg <= 1'b0;
    end else begin
        valid_reg <= s_valid;
        if (s_valid) begin
            i_reg <= saturate18(i_value);
            q_reg <= saturate18(q_value);
        end
    end
end

assign m_i = i_reg;
assign m_q = q_reg;
assign m_valid = valid_reg;

endmodule
