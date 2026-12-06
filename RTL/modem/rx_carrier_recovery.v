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
    output wire                    carrier_lock,
    output wire signed [31:0]      observe_frequency_word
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

// Carrier math is deliberately pipelined.  At the nominal 100 MHz sample
// clock the Gardner output presents one symbol every 50 clocks, so this fixed
// pipeline completes well before the next symbol while keeping every
// multiplier/add/normalize boundary to a single, short timing stage.
reg [13:0] pipeline_valid;
reg [13:0] pipeline_track_mode;

reg signed [33:0] p0_rot_ic;
reg signed [33:0] p0_rot_qs;
reg signed [33:0] p0_rot_qc;
reg signed [33:0] p0_rot_is;
reg signed [34:0] p1_rot_i_sum;
reg signed [34:0] p1_rot_q_sum;
reg signed [17:0] p2_rot_i;
reg signed [17:0] p2_rot_q;

reg signed [23:0] p3_acq_i2;
reg signed [23:0] p3_acq_q2;
reg signed [23:0] p3_acq_iq;
reg signed [24:0] p4_x2_re;
reg signed [24:0] p4_x2_im;
reg signed [49:0] p5_x2_re2;
reg signed [49:0] p5_x2_im2;
reg signed [49:0] p5_x2_reim;
reg signed [50:0] p6_z4_re_raw;
reg signed [50:0] p6_z4_im_raw;
reg signed [50:0] p7_z4_re_raw;
reg signed [50:0] p7_z4_im_raw;
reg        [51:0] p7_z4_block_abs;
reg signed [50:0] p8_z4_re_raw;
reg signed [50:0] p8_z4_im_raw;
reg         [5:0] p8_z4_block_msb;
reg signed [31:0] p9_z4_re;
reg signed [31:0] p9_z4_im;

reg signed [63:0] p10_z_cross_a;
reg signed [63:0] p10_z_cross_b;
reg               p10_have_prev_z4;
reg signed [64:0] p11_frequency_discriminator;
reg               p11_have_prev_z4;
reg signed [32:0] p12_residual_frequency_error;
reg signed [32:0] p12_acq_frequency_step;
reg signed [18:0] p12_costas_error;
reg        [18:0] p12_constellation_magnitude;
reg               p12_have_prev_z4;
reg signed [31:0] p13_frequency_next;
reg signed [32:0] p13_acquisition_phase_correction;
reg signed [32:0] p13_phase_loop_correction;
reg        [32:0] p13_residual_freq_abs;
reg        [18:0] p13_costas_abs;
reg        [18:0] p13_constellation_magnitude;
reg signed [17:0] p13_rot_i;
reg signed [17:0] p13_rot_q;
reg               p13_have_prev_z4;

reg signed [17:0] rot_i_delay [0:9];
reg signed [17:0] rot_q_delay [0:9];
integer pipeline_index;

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

// The discriminator observes the residual after the current NCO rotation.
// Each named register below is an intentional timing boundary.  Invalid slots
// may contain arbitrary data; pipeline_valid is the sole transaction marker.
wire signed [11:0] p2_acq_i = p2_rot_i >>> 6;
wire signed [11:0] p2_acq_q = p2_rot_q >>> 6;
wire signed [24:0] p3_x2_re = $signed({p3_acq_i2[23], p3_acq_i2})
                             - $signed({p3_acq_q2[23], p3_acq_q2});
wire signed [24:0] p3_x2_im = $signed({p3_acq_iq[23], p3_acq_iq}) <<< 1;
wire signed [50:0] p5_z4_re_raw = $signed({p5_x2_re2[49], p5_x2_re2})
                                 - $signed({p5_x2_im2[49], p5_x2_im2});
wire signed [50:0] p5_z4_im_raw = $signed({p5_x2_reim[49], p5_x2_reim}) <<< 1;
wire [51:0] p6_z4_re_abs = p6_z4_re_raw[50]
                         ? -$signed({p6_z4_re_raw[50], p6_z4_re_raw})
                         :  $signed({1'b0, p6_z4_re_raw});
wire [51:0] p6_z4_im_abs = p6_z4_im_raw[50]
                         ? -$signed({p6_z4_im_raw[50], p6_z4_im_raw})
                         :  $signed({1'b0, p6_z4_im_raw});
wire [51:0] p6_z4_block_abs = (p6_z4_re_abs >= p6_z4_im_abs)
                            ? p6_z4_re_abs : p6_z4_im_abs;
wire signed [64:0] p10_frequency_discriminator =
                                      $signed({p10_z_cross_a[63], p10_z_cross_a})
                                    - $signed({p10_z_cross_b[63], p10_z_cross_b});
wire signed [18:0] p11_costas_error =
              (rot_i_delay[8][17] ? -$signed({rot_q_delay[8][17], rot_q_delay[8]})
                                   :  $signed({rot_q_delay[8][17], rot_q_delay[8]}))
            - (rot_q_delay[8][17] ? -$signed({rot_i_delay[8][17], rot_i_delay[8]})
                                   :  $signed({rot_i_delay[8][17], rot_i_delay[8]}));
wire [17:0] p11_rot_i_abs = abs18(rot_i_delay[8]);
wire [17:0] p11_rot_q_abs = abs18(rot_q_delay[8]);
wire [18:0] p11_constellation_magnitude = {1'b0, p11_rot_i_abs}
                                           + {1'b0, p11_rot_q_abs};

wire signed [32:0] p12_costas_error_ext =
                                  $signed({{14{p12_costas_error[18]}}, p12_costas_error});
wire signed [32:0] p12_tracking_frequency_step =
                                  $signed(p12_costas_error) >>> TRACK_KI_SHIFT;
wire signed [32:0] p12_selected_frequency_step = pipeline_track_mode[12]
                                  ? p12_tracking_frequency_step
                                  : p12_acq_frequency_step;
wire signed [33:0] p12_frequency_candidate =
                                  $signed({frequency_word[31], frequency_word})
                                + $signed({p12_selected_frequency_step[32],
                                           p12_selected_frequency_step});
wire signed [32:0] p12_acquisition_phase_correction =
                                  p12_costas_error_ext <<< ACQ_KP_SHIFT;
wire signed [32:0] p12_tracking_phase_correction =
                                  p12_costas_error_ext <<< TRACK_KP_SHIFT;

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        pipeline_valid      <= 14'd0;
        pipeline_track_mode <= 14'd0;
    end else if (!en || clear) begin
        pipeline_valid      <= 14'd0;
        pipeline_track_mode <= 14'd0;
    end else begin
        pipeline_valid      <= {pipeline_valid[12:0], dds_valid};
        pipeline_track_mode <= {pipeline_track_mode[12:0], aligned_track_mode};
    end
end

always @(posedge clk) begin
    // p0: four independent rotation products.
    p0_rot_ic <= aligned_i * dds_cos;
    p0_rot_qs <= aligned_q * dds_sin;
    p0_rot_qc <= aligned_q * dds_cos;
    p0_rot_is <= aligned_i * dds_sin;

    // p1/p2: rotation add/subtract, then rounding and saturation.
    p1_rot_i_sum <= $signed({p0_rot_ic[33], p0_rot_ic})
                  + $signed({p0_rot_qs[33], p0_rot_qs});
    p1_rot_q_sum <= $signed({p0_rot_qc[33], p0_rot_qc})
                  - $signed({p0_rot_is[33], p0_rot_is});
    p2_rot_i <= saturate18(round_q15(p1_rot_i_sum));
    p2_rot_q <= saturate18(round_q15(p1_rot_q_sum));

    // p3--p6: x^2 followed by x^4, with every multiplier layer registered.
    p3_acq_i2 <= p2_acq_i * p2_acq_i;
    p3_acq_q2 <= p2_acq_q * p2_acq_q;
    p3_acq_iq <= p2_acq_i * p2_acq_q;
    p4_x2_re <= p3_x2_re;
    p4_x2_im <= p3_x2_im;
    p5_x2_re2 <= p4_x2_re * p4_x2_re;
    p5_x2_im2 <= p4_x2_im * p4_x2_im;
    p5_x2_reim <= p4_x2_re * p4_x2_im;
    p6_z4_re_raw <= p5_z4_re_raw;
    p6_z4_im_raw <= p5_z4_im_raw;

    // p7--p9: block magnitude, leading-one search, and shared normalization.
    p7_z4_re_raw <= p6_z4_re_raw;
    p7_z4_im_raw <= p6_z4_im_raw;
    p7_z4_block_abs <= p6_z4_block_abs;
    p8_z4_re_raw <= p7_z4_re_raw;
    p8_z4_im_raw <= p7_z4_im_raw;
    p8_z4_block_msb <= leading_one52(p7_z4_block_abs);
    p9_z4_re <= normalize_z4(p8_z4_re_raw, p8_z4_block_msb);
    p9_z4_im <= normalize_z4(p8_z4_im_raw, p8_z4_block_msb);

    // p10/p11: differential fourth-power discriminator.
    p10_z_cross_a <= p9_z4_im * prev_z4_re;
    p10_z_cross_b <= p9_z4_re * prev_z4_im;
    p10_have_prev_z4 <= have_prev_z4;
    p11_frequency_discriminator <= p10_frequency_discriminator;
    p11_have_prev_z4 <= p10_have_prev_z4;

    // p12: constant scaling/saturation plus Costas and magnitude metrics.
    p12_residual_frequency_error <= saturate_acq_step(
                         p11_frequency_discriminator >>> RESIDUAL_DISC_SHIFT);
    p12_acq_frequency_step <= saturate_acq_step(
                         p11_frequency_discriminator >>> ACQ_DISC_SHIFT);
    p12_costas_error <= p11_costas_error;
    p12_constellation_magnitude <= p11_constellation_magnitude;
    p12_have_prev_z4 <= p11_have_prev_z4;

    // p13: NCO candidate and proportional correction.  State is committed in
    // the sequential control block on the following clock.
    p13_frequency_next <= saturate_frequency(p12_frequency_candidate);
    p13_acquisition_phase_correction <= p12_acquisition_phase_correction;
    p13_phase_loop_correction <= pipeline_track_mode[12]
                               ? p12_tracking_phase_correction
                               : p12_acquisition_phase_correction;
    p13_residual_freq_abs <= abs33(p12_residual_frequency_error);
    p13_costas_abs <= abs19(p12_costas_error);
    p13_constellation_magnitude <= p12_constellation_magnitude;
    p13_rot_i <= rot_i_delay[9];
    p13_rot_q <= rot_q_delay[9];
    p13_have_prev_z4 <= p12_have_prev_z4;

    rot_i_delay[0] <= p2_rot_i;
    rot_q_delay[0] <= p2_rot_q;
    for (pipeline_index = 1; pipeline_index < 10; pipeline_index = pipeline_index + 1) begin
        rot_i_delay[pipeline_index] <= rot_i_delay[pipeline_index-1];
        rot_q_delay[pipeline_index] <= rot_q_delay[pipeline_index-1];
    end
end

// Acquisition can carry a steady residual frequency in its proportional
// correction.  Transfer that advance into the integrator before tracking.
wire signed [33:0] frequency_handoff_candidate =
                         $signed({p13_frequency_next[31], p13_frequency_next})
                       + $signed({p13_acquisition_phase_correction[32],
                                  p13_acquisition_phase_correction});
wire signed [31:0] frequency_handoff_next =
                                          saturate_frequency(frequency_handoff_candidate);
wire signed [32:0] input_phase_advance = s_valid
                                        ? $signed({frequency_word[31], frequency_word})
                                        : 33'sd0;
wire signed [32:0] total_phase_advance = input_phase_advance
                                      + (pipeline_valid[13]
                                         ? p13_phase_loop_correction : 33'sd0);
wire signed [32:0] phase_acc_extended = $signed({1'b0, phase_acc});
wire signed [32:0] phase_acc_next = phase_acc_extended + total_phase_advance;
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
                          && !pipeline_track_mode[13]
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
        // DDS.  The corresponding phase-loop correction is applied when that
        // symbol reaches the end of the fixed carrier-math pipeline.
        if (s_valid || pipeline_valid[13]) begin
            // Keep the accumulator explicitly modulo 2^32 while avoiding an
            // implicit unsigned/signed addition.
            phase_acc <= phase_acc_next[31:0];
        end

        // Update the differential history as soon as normalized z^4 is ready.
        // The cross-product stage on this same edge still sees the prior value,
        // preserving z[k] * conj(z[k-1]) even for back-to-back valid symbols.
        if (pipeline_valid[9]) begin
            prev_z4_re   <= p9_z4_re;
            prev_z4_im   <= p9_z4_im;
            have_prev_z4 <= 1'b1;
        end

        if (pipeline_valid[13]) begin
            m_i_reg     <= p13_rot_i;
            m_q_reg     <= p13_rot_q;
            m_valid_reg <= 1'b1;

            if (p13_have_prev_z4) begin
                frequency_word <= p13_frequency_next;
                freq_error_average <= freq_error_average
                                    - (freq_error_average >>> 5)
                                    + (p13_residual_freq_abs >>> 5);
                phase_error_average <= phase_error_average
                                     - (phase_error_average >>> 5)
                                     + (p13_costas_abs >>> 5);
                magnitude_average <= magnitude_average
                                   - (magnitude_average >>> 5)
                                   + (p13_constellation_magnitude >>> 5);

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
            end
        end
    end
end

assign m_i = m_i_reg;
assign m_q = m_q_reg;
assign m_valid = m_valid_reg;
assign carrier_lock = carrier_lock_reg;
assign observe_frequency_word = frequency_word;

endmodule
