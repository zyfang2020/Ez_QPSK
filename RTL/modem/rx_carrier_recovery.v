// -----------------------------------------------------------------------------
// QPSK carrier recovery.  Acquisition uses an x^4 differential frequency
// discriminator; tracking uses a decision-directed Costas PI loop.
// -----------------------------------------------------------------------------
module rx_carrier_recovery (
    input  wire                    clk,
    input  wire                    rst_n,
    input  wire                    en,
    input  wire                    clear,
    input  wire                    track_mode,
    input  wire signed [17:0]      s_i,
    input  wire signed [17:0]      s_q,
    input  wire                    s_valid,
    output wire signed [17:0]      m_i,
    output wire signed [17:0]      m_q,
    output wire                    m_valid,
    output wire                    carrier_lock
);

localparam integer DDS_IP_LATENCY = 6;
// +/- 2^28 phase-word/sample is +/-125 kHz at a 2 Msym/s input rate, which
// includes the required +/-50 kHz acquisition range with margin.
localparam signed [31:0] FREQ_LIMIT = 32'sh1000_0000;
// z^4 is block-normalized to put its largest component MSB at bit 29 before
// the differential cross product.  The acquisition loop uses a 38-bit shift
// for faster pull-in; the independent residual observer retains a 39-bit shift.
localparam integer Z4_NORM_MSB      = 29;
localparam integer ACQ_DISC_SHIFT   = 38;
localparam integer RESIDUAL_DISC_SHIFT = 39;
localparam integer ACQ_KP_SHIFT     = 10;
localparam integer TRACK_KI_SHIFT   = 8;
localparam integer TRACK_KP_SHIFT   = 9;
// Lock thresholds are deliberately separate from loop-control increments.
// The fourth-power discriminator remains a residual-frequency observer in
// both modes; the Costas threshold is normalized by constellation magnitude.
localparam [32:0] FREQ_LOCK_ON_MAX  = 33'd65536;
localparam [32:0] FREQ_LOCK_OFF_MAX = 33'd131072;
localparam [18:0] MAG_LOCK_MIN      = 19'd4096;
localparam integer LOCK_ON_COUNT    = 128;
localparam integer LOCK_OFF_COUNT   = 16;
localparam integer HANDOFF_COUNT    = 16;
localparam integer PRELOCK_TRANSFER_COUNT = 16;

reg [31:0] phase_acc;
reg signed [31:0] frequency_word;
reg signed [31:0] prev_z4_re;
reg signed [31:0] prev_z4_im;
reg have_prev_z4;
reg [32:0] freq_error_average;
reg [18:0] phase_error_average;
reg [18:0] magnitude_average;
reg [7:0] stable_symbols;
reg [4:0] unstable_symbols;
reg carrier_lock_reg;
reg effective_track_mode;
reg [4:0] handoff_symbols;
reg [4:0] prelock_transfer_symbols;
reg signed [17:0] m_i_reg;
reg signed [17:0] m_q_reg;
reg m_valid_reg;

wire signed [15:0] dds_cos;
wire signed [15:0] dds_sin;
wire [36:0] dds_tag;
wire dds_valid;

rx_dds_wrapper #(
    .PHASE_W    (32),
    .TAG_W      (37),
    .IP_LATENCY (DDS_IP_LATENCY)
) u_rx_dds_wrapper (
    .clk      (clk),
    .rst_n    (rst_n),
    .en       (en && !clear),
    .s_phase  (phase_acc),
    .s_tag    ({effective_track_mode, s_i, s_q}),
    .s_valid  (s_valid),
    .m_cos    (dds_cos),
    .m_sin    (dds_sin),
    .m_tag    (dds_tag),
    .m_valid  (dds_valid)
);

wire aligned_track_mode = dds_tag[36];
wire signed [17:0] aligned_i = $signed(dds_tag[35:18]);
wire signed [17:0] aligned_q = $signed(dds_tag[17:0]);

// exp(-j*phi): I = I*cos + Q*sin, Q = Q*cos - I*sin.
wire signed [33:0] rot_ic = aligned_i * dds_cos;
wire signed [33:0] rot_qs = aligned_q * dds_sin;
wire signed [33:0] rot_qc = aligned_q * dds_cos;
wire signed [33:0] rot_is = aligned_i * dds_sin;
wire signed [34:0] rot_i_sum = $signed({rot_ic[33], rot_ic})
                              + $signed({rot_qs[33], rot_qs});
wire signed [34:0] rot_q_sum = $signed({rot_qc[33], rot_qc})
                              - $signed({rot_is[33], rot_is});

function signed [35:0] round_q15;
    input signed [34:0] value;
    reg signed [35:0] magnitude;
    begin
        if (value[34]) begin
            magnitude = -$signed({value[34], value});
            round_q15 = -((magnitude + 36'sd16384) >>> 15);
        end else begin
            magnitude = $signed({value[34], value});
            round_q15 = (magnitude + 36'sd16384) >>> 15;
        end
    end
endfunction

function signed [17:0] saturate18;
    input signed [35:0] value;
    begin
        if (value > 36'sd131071) begin
            saturate18 = 18'sd131071;
        end else if (value < -36'sd131072) begin
            saturate18 = 18'sh2_0000;
        end else begin
            saturate18 = value[17:0];
        end
    end
endfunction

function [32:0] abs33;
    input signed [32:0] value;
    begin
        abs33 = value[32] ? -value : value;
    end
endfunction

function [18:0] abs19;
    input signed [18:0] value;
    begin
        abs19 = value[18] ? -value : value;
    end
endfunction

function [17:0] abs18;
    input signed [17:0] value;
    begin
        abs18 = value[17] ? -value : value;
    end
endfunction

function signed [32:0] saturate_acq_step;
    input signed [64:0] value;
    begin
        if (value > 65'sd4194304) begin
            saturate_acq_step = 33'sd4194304;
        end else if (value < -65'sd4194304) begin
            saturate_acq_step = -33'sd4194304;
        end else begin
            saturate_acq_step = value[32:0];
        end
    end
endfunction

function signed [31:0] saturate_frequency;
    input signed [33:0] value;
    begin
        if (value > FREQ_LIMIT) begin
            saturate_frequency = FREQ_LIMIT;
        end else if (value < -FREQ_LIMIT) begin
            saturate_frequency = -FREQ_LIMIT;
        end else begin
            saturate_frequency = value[31:0];
        end
    end
endfunction

function [5:0] leading_one52;
    input [51:0] value;
    integer index;
    begin
        leading_one52 = 6'd0;
        for (index = 0; index < 52; index = index + 1) begin
            if (value[index]) begin
                leading_one52 = index[5:0];
            end
        end
    end
endfunction

// Apply one shared block-floating shift to both z^4 components.  The common
// shift preserves phase while bounding the following cross-product gain.  A
// 64-bit temporary is sufficient because left shifts only move the actual
// leading one up to Z4_NORM_MSB, regardless of the source container width.
function signed [31:0] normalize_z4;
    input signed [50:0] value;
    input [5:0] block_msb;
    reg signed [63:0] extended_value;
    integer shift_amount;
    begin
        if (value == 51'sd0) begin
            normalize_z4 = 32'sd0;
        end else begin
            extended_value = {{13{value[50]}}, value};
            if (block_msb > Z4_NORM_MSB) begin
                shift_amount = block_msb - Z4_NORM_MSB;
                normalize_z4 = extended_value >>> shift_amount;
            end else begin
                shift_amount = Z4_NORM_MSB - block_msb;
                normalize_z4 = extended_value <<< shift_amount;
            end
        end
    end
endfunction

wire signed [35:0] rot_i_rounded = round_q15(rot_i_sum);
wire signed [35:0] rot_q_rounded = round_q15(rot_q_sum);
wire signed [17:0] rot_i = saturate18(rot_i_rounded);
wire signed [17:0] rot_q = saturate18(rot_q_rounded);

// The discriminator must observe the residual after the current NCO rotation.
// Using the uncorrected input here would leave a constant error after frequency
// correction and integrate the frequency word into its rail.
// Scale before the fourth power to constrain the multiplier widths.
wire signed [11:0] acq_i = rot_i >>> 6;
wire signed [11:0] acq_q = rot_q >>> 6;
wire signed [23:0] acq_i2 = acq_i * acq_i;
wire signed [23:0] acq_q2 = acq_q * acq_q;
wire signed [23:0] acq_iq = acq_i * acq_q;
wire signed [24:0] x2_re = $signed({acq_i2[23], acq_i2})
                          - $signed({acq_q2[23], acq_q2});
wire signed [24:0] x2_im = $signed({acq_iq[23], acq_iq}) <<< 1;
wire signed [49:0] x2_re2 = x2_re * x2_re;
wire signed [49:0] x2_im2 = x2_im * x2_im;
wire signed [49:0] x2_reim = x2_re * x2_im;
wire signed [50:0] z4_re_raw = $signed({x2_re2[49], x2_re2})
                              - $signed({x2_im2[49], x2_im2});
wire signed [50:0] z4_im_raw = $signed({x2_reim[49], x2_reim}) <<< 1;
wire [51:0] z4_re_abs = z4_re_raw[50]
                      ? -$signed({z4_re_raw[50], z4_re_raw})
                      :  $signed({1'b0, z4_re_raw});
wire [51:0] z4_im_abs = z4_im_raw[50]
                      ? -$signed({z4_im_raw[50], z4_im_raw})
                      :  $signed({1'b0, z4_im_raw});
wire [51:0] z4_block_abs = (z4_re_abs >= z4_im_abs) ? z4_re_abs : z4_im_abs;
wire [5:0] z4_block_msb = leading_one52(z4_block_abs);
wire signed [31:0] z4_re = normalize_z4(z4_re_raw, z4_block_msb);
wire signed [31:0] z4_im = normalize_z4(z4_im_raw, z4_block_msb);

// imag(z[k] * conj(z[k-1])) is positive for a positive residual frequency.
// Normalizing each z^4 vector changes only its positive scalar gain, so the
// discriminator sign and phase characteristic are preserved without division.
wire signed [63:0] z_cross_a = z4_im * prev_z4_re;
wire signed [63:0] z_cross_b = z4_re * prev_z4_im;
wire signed [64:0] frequency_discriminator = $signed({z_cross_a[63], z_cross_a})
                                           - $signed({z_cross_b[63], z_cross_b});
wire signed [32:0] residual_frequency_error = saturate_acq_step(
                                      frequency_discriminator >>> RESIDUAL_DISC_SHIFT);
wire signed [32:0] acq_frequency_step = saturate_acq_step(
                                      frequency_discriminator >>> ACQ_DISC_SHIFT);

wire signed [18:0] costas_error = (rot_i[17] ? -$signed({rot_q[17], rot_q})
                                               :  $signed({rot_q[17], rot_q}))
                                - (rot_q[17] ? -$signed({rot_i[17], rot_i})
                                               :  $signed({rot_i[17], rot_i}));
wire signed [32:0] costas_error_ext = $signed({{14{costas_error[18]}}, costas_error});
wire signed [32:0] tracking_frequency_step = $signed(costas_error) >>> TRACK_KI_SHIFT;
wire signed [32:0] selected_frequency_step = aligned_track_mode
                                               ? tracking_frequency_step
                                               : acq_frequency_step;
wire signed [33:0] frequency_candidate = $signed({frequency_word[31], frequency_word})
                                       + $signed({selected_frequency_step[32], selected_frequency_step});
wire signed [31:0] frequency_next = saturate_frequency(frequency_candidate);
// Acquisition still needs a wide phase loop so arbitrary initial phase can
// satisfy the phase-lock metric before the manager switches to tracking.
// Extend before shifting: a Verilog shift retains the left operand width, so
// shifting the original 19-bit error would discard high bits and can flip sign.
wire signed [32:0] acquisition_phase_correction =
                                          costas_error_ext <<< ACQ_KP_SHIFT;
wire signed [32:0] tracking_phase_correction =
                                          costas_error_ext <<< TRACK_KP_SHIFT;
wire signed [32:0] phase_loop_correction = aligned_track_mode
                                          ? tracking_phase_correction
                                          : acquisition_phase_correction;
// Acquisition can carry a steady residual frequency in its proportional
// correction.  Transfer that complete advance into the integrator before
// entering tracking so the narrow loop starts near the physical CFO.
wire signed [33:0] frequency_handoff_candidate =
                         $signed({frequency_next[31], frequency_next})
                       + $signed({acquisition_phase_correction[32],
                                  acquisition_phase_correction});
wire signed [31:0] frequency_handoff_next =
                                          saturate_frequency(frequency_handoff_candidate);
wire signed [32:0] input_phase_advance = s_valid
                                        ? $signed({frequency_word[31], frequency_word})
                                        : 33'sd0;
wire signed [32:0] total_phase_advance = input_phase_advance
                                        + (dds_valid ? phase_loop_correction : 33'sd0);
wire signed [32:0] phase_acc_extended = $signed({1'b0, phase_acc});
wire signed [32:0] phase_acc_next = phase_acc_extended + total_phase_advance;
wire [32:0] residual_freq_abs = abs33(residual_frequency_error);
wire [18:0] costas_abs = abs19(costas_error);
wire [17:0] rot_i_abs = abs18(rot_i);
wire [17:0] rot_q_abs = abs18(rot_q);
wire [18:0] constellation_magnitude = {1'b0, rot_i_abs}
                                         + {1'b0, rot_q_abs};
wire frequency_at_limit = (frequency_word >= FREQ_LIMIT)
                       || (frequency_word <= -FREQ_LIMIT);
wire [20:0] phase_lock_off_scaled = {2'b0, phase_error_average} << 2;
wire [20:0] magnitude_lock_off_scaled = {2'b0, magnitude_average}
                                            + ({2'b0, magnitude_average} << 1);
wire lock_on_good = (freq_error_average <= FREQ_LOCK_ON_MAX)
                 && (phase_lock_off_scaled <= magnitude_lock_off_scaled)
                 && (magnitude_average >= MAG_LOCK_MIN)
                 && !frequency_at_limit;
wire lock_hold_good = (freq_error_average <= FREQ_LOCK_OFF_MAX)
                   && (phase_lock_off_scaled <= magnitude_lock_off_scaled)
                   && (magnitude_average >= MAG_LOCK_MIN)
                   && !frequency_at_limit;
// The acquisition proportional path can exactly cancel a residual CFO while
// holding the constellation near a decision axis.  In that state the residual
// observer is quiet but the phase condition correctly prevents carrier_lock.
// Fold the proportional phase advance into the frequency integrator before
// lock so acquisition can leave that phase-dependent equilibrium.
wire prelock_transfer_good = !track_mode
                          && !aligned_track_mode
                          && (freq_error_average <= FREQ_LOCK_ON_MAX)
                          && (phase_lock_off_scaled > magnitude_lock_off_scaled)
                          && (magnitude_average >= MAG_LOCK_MIN)
                          && !frequency_at_limit;

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        phase_acc          <= 32'd0;
        frequency_word     <= 32'sd0;
        prev_z4_re         <= 32'sd0;
        prev_z4_im         <= 32'sd0;
        have_prev_z4       <= 1'b0;
        freq_error_average <= 33'd0;
        phase_error_average <= 19'd0;
        magnitude_average  <= 19'd0;
        stable_symbols     <= 8'd0;
        unstable_symbols   <= 5'd0;
        carrier_lock_reg   <= 1'b0;
        effective_track_mode <= 1'b0;
        handoff_symbols    <= 5'd0;
        prelock_transfer_symbols <= 5'd0;
        m_i_reg            <= 18'sd0;
        m_q_reg            <= 18'sd0;
        m_valid_reg        <= 1'b0;
    end else if (!en || clear) begin
        phase_acc          <= 32'd0;
        frequency_word     <= 32'sd0;
        prev_z4_re         <= 32'sd0;
        prev_z4_im         <= 32'sd0;
        have_prev_z4       <= 1'b0;
        freq_error_average <= 33'd0;
        phase_error_average <= 19'd0;
        magnitude_average  <= 19'd0;
        stable_symbols     <= 8'd0;
        unstable_symbols   <= 5'd0;
        carrier_lock_reg   <= 1'b0;
        effective_track_mode <= 1'b0;
        handoff_symbols    <= 5'd0;
        prelock_transfer_symbols <= 5'd0;
        m_i_reg            <= 18'sd0;
        m_q_reg            <= 18'sd0;
        m_valid_reg        <= 1'b0;
    end else begin
        m_valid_reg <= 1'b0;

        // Returning to acquisition never clears the accumulated frequency.
        // Mode is carried in the DDS tag, so already launched samples finish
        // with the coefficients that were active when they entered the DDS.
        if (!track_mode) begin
            effective_track_mode <= 1'b0;
            handoff_symbols <= 5'd0;
        end

        // The frequency word advances when a new symbol is launched into the
        // DDS.  The phase-loop correction is generated DDS_IP_LATENCY clocks
        // later and must be applied in both acquisition and tracking modes.
        if (s_valid || dds_valid) begin
            // Keep the accumulator explicitly modulo 2^32 while avoiding an
            // implicit unsigned/signed addition.
            phase_acc <= phase_acc_next[31:0];
        end

        if (dds_valid) begin
            m_i_reg     <= rot_i;
            m_q_reg     <= rot_q;
            m_valid_reg <= 1'b1;
            prev_z4_re  <= z4_re;
            prev_z4_im  <= z4_im;

            if (have_prev_z4) begin
                frequency_word <= frequency_next;
                freq_error_average <= freq_error_average
                                    - (freq_error_average >>> 5)
                                    + (residual_freq_abs >>> 5);
                phase_error_average <= phase_error_average
                                     - (phase_error_average >>> 5)
                                     + (costas_abs >>> 5);
                magnitude_average <= magnitude_average
                                   - (magnitude_average >>> 5)
                                   + (constellation_magnitude >>> 5);

                if (!carrier_lock_reg) begin
                    unstable_symbols <= 5'd0;
                    if (lock_on_good) begin
                        if (stable_symbols < LOCK_ON_COUNT) begin
                            stable_symbols <= stable_symbols + 1'b1;
                        end
                        if (stable_symbols == LOCK_ON_COUNT - 1) begin
                            carrier_lock_reg <= 1'b1;
                        end
                    end else begin
                        stable_symbols <= 8'd0;
                    end
                end else if (lock_hold_good) begin
                    unstable_symbols <= 5'd0;
                end else begin
                    if (unstable_symbols < LOCK_OFF_COUNT)
                        unstable_symbols <= unstable_symbols + 1'b1;
                    if (unstable_symbols == LOCK_OFF_COUNT - 1) begin
                        carrier_lock_reg <= 1'b0;
                        stable_symbols <= 8'd0;
                    end
                end

                if (prelock_transfer_good) begin
                    if (prelock_transfer_symbols < PRELOCK_TRANSFER_COUNT)
                        prelock_transfer_symbols <= prelock_transfer_symbols + 1'b1;
                    if (prelock_transfer_symbols == PRELOCK_TRANSFER_COUNT - 1) begin
                        prelock_transfer_symbols <= 5'd0;
                        frequency_word <= frequency_handoff_next;
                    end
                end else begin
                    prelock_transfer_symbols <= 5'd0;
                end

                // Keep the wide acquisition loop active for a short, stable
                // handoff interval.  This eliminates the abrupt controller
                // change immediately after carrier_lock rises.
                if (track_mode && !effective_track_mode) begin
                    if (carrier_lock_reg && lock_on_good) begin
                        if (handoff_symbols < HANDOFF_COUNT)
                            handoff_symbols <= handoff_symbols + 1'b1;
                        if (handoff_symbols == HANDOFF_COUNT - 1) begin
                            effective_track_mode <= 1'b1;
                            frequency_word <= frequency_handoff_next;
                        end
                    end else begin
                        handoff_symbols <= 5'd0;
                    end
                end
            end else begin
                have_prev_z4 <= 1'b1;
            end
        end
    end
end

assign m_i = m_i_reg;
assign m_q = m_q_reg;
assign m_valid = m_valid_reg;
assign carrier_lock = carrier_lock_reg;

endmodule
