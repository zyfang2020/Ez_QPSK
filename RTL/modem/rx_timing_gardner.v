// -----------------------------------------------------------------------------
// Gardner timing recovery for a nominal 5-SPS complex input stream.
// A Q16.16 sample-time NCO schedules a shared Farrow interpolator at 2 SPS.
// -----------------------------------------------------------------------------
module rx_timing_gardner (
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
    output wire                    timing_lock
);

// 2.5 samples/half-symbol is 163840 in Q16.16.  The permitted interval is
// deliberately much wider than 2.5 +/- 100 ppm (163840 +/- 16) so acquisition
// can remove an arbitrary initial timing phase while still detecting rail hits.
localparam signed [23:0] INTERVAL_NOM = 24'sd163840;
localparam signed [23:0] INTERVAL_MIN = 24'sd147456;
localparam signed [23:0] INTERVAL_MAX = 24'sd180224;
localparam integer ACQ_KP_SHIFT   = 16;
localparam integer ACQ_KI_SHIFT   = 26;
localparam integer TRACK_KP_SHIFT = 18;
localparam integer TRACK_KI_SHIFT = 29;
localparam integer INTEGRATOR_FRAC = 12;
localparam integer LOCK_COUNT     = 64;
// Gardner has data-dependent self-noise even at the correct sampling phase.
// Compare both its mean and mean magnitude with mid-sample power, in the same
// squared-amplitude units.  A longer mean rejects random symbol transitions.
localparam integer LOCK_AVG_SHIFT = 8;
localparam integer LOCK_WARMUP = 1024;

reg signed [17:0] hist_i_m1;
reg signed [17:0] hist_i_0;
reg signed [17:0] hist_i_p1;
reg signed [17:0] hist_q_m1;
reg signed [17:0] hist_q_0;
reg signed [17:0] hist_q_p1;
reg [2:0] history_count;
reg [31:0] sample_position;
reg [31:0] next_event_time;
reg [15:0] event_mu;
reg event_pending;

reg signed [17:0] previous2_i;
reg signed [17:0] previous2_q;
reg signed [17:0] previous1_i;
reg signed [17:0] previous1_q;
reg [1:0] half_history_count;
reg half_phase;

reg signed [35:0] interval_integrator;
reg signed [23:0] interval_reg;
reg signed [23:0] phase_adjust;
reg [37:0] ted_abs_average;
reg signed [37:0] ted_mean;
reg [37:0] mid_power_average;
reg [10:0] lock_warmup;
reg [6:0] stable_symbols;
reg timing_lock_reg;
reg signed [17:0] m_i_reg;
reg signed [17:0] m_q_reg;
reg m_valid_reg;

// The TED and PI-loop arithmetic is pipelined independently from the symbol
// output.  A timing event is separated from the next nominal half-symbol event
// by many sample-clock cycles, so the delayed feedback is committed well before
// it is consumed by the scheduler while every combinational stage stays short.
reg [5:0] ted_valid_pipe;
reg signed [36:0] ted_i_product_p0;
reg signed [36:0] ted_q_product_p0;
reg signed [35:0] mid_i_square_p0;
reg signed [35:0] mid_q_square_p0;
reg track_mode_p0;
reg timing_metric_ok_p0;
reg interval_at_limit_p0;
reg signed [37:0] ted_error_p1;
reg [37:0] mid_power_p1;
reg track_mode_p1;
reg timing_metric_ok_p1;
reg interval_at_limit_p1;
reg signed [37:0] loop_i_step_p2;
reg signed [37:0] loop_p_step_p2;
reg signed [35:0] integrator_acc_p3;
reg signed [37:0] integrator_rounded_p4;
reg signed [24:0] interval_sum_p5;

wire interp_issue = en && !clear && event_pending && s_valid;
wire signed [17:0] farrow_i;
wire signed [17:0] farrow_q;
wire farrow_valid;

rx_farrow_interp u_rx_farrow_interp (
    .clk      (clk),
    .rst_n    (rst_n),
    .en       (en && !clear),
    .s_i_m1   (hist_i_m1),
    .s_i_0    (hist_i_0),
    .s_i_p1   (hist_i_p1),
    .s_i_p2   (s_i),
    .s_q_m1   (hist_q_m1),
    .s_q_0    (hist_q_0),
    .s_q_p1   (hist_q_p1),
    .s_q_p2   (s_q),
    .s_mu     (event_mu),
    .s_valid  (interp_issue),
    .m_i      (farrow_i),
    .m_q      (farrow_q),
    .m_valid  (farrow_valid)
);

wire signed [18:0] ted_delta_i = $signed({previous2_i[17], previous2_i})
                               - $signed({farrow_i[17], farrow_i});
wire signed [18:0] ted_delta_q = $signed({previous2_q[17], previous2_q})
                               - $signed({farrow_q[17], farrow_q});
wire signed [36:0] ted_i_product = ted_delta_i * previous1_i;
wire signed [36:0] ted_q_product = ted_delta_q * previous1_q;
wire signed [35:0] mid_i_square = previous1_i * previous1_i;
wire signed [35:0] mid_q_square = previous1_q * previous1_q;

// Divide a signed loop error by a power of two with symmetric round-to-nearest.
// A direct arithmetic right shift rounds negative values toward minus infinity;
// near zero that would turn a small negative error into -1 while the matching
// positive error becomes 0, causing a persistent one-sided integrator drift.
function signed [37:0] round_shift38;
    input signed [37:0] value;
    input integer shift_count;
    reg signed [38:0] magnitude;
    begin
        if (value[37]) begin
            magnitude = -$signed({value[37], value});
            round_shift38 = -((magnitude
                             + (39'sd1 <<< (shift_count - 1))) >>> shift_count);
        end else begin
            magnitude = $signed({value[37], value});
            round_shift38 = (magnitude
                            + (39'sd1 <<< (shift_count - 1))) >>> shift_count;
        end
    end
endfunction

// With e=(early-late)*mid, a positive error means the sampling event is late.
// The loop must therefore reduce the event time/interval rather than increase it.
// Retain fractional interval corrections instead of rounding each small
// tracking error to zero before it can accumulate.
function [37:0] abs38;
    input signed [37:0] value;
    begin
        abs38 = value[37] ? -value : value;
    end
endfunction

function signed [23:0] saturate_integrator;
    input signed [37:0] value;
    begin
        if (value > 38'sd16384) begin
            saturate_integrator = 24'sd16384;
        end else if (value < -38'sd16384) begin
            saturate_integrator = -24'sd16384;
        end else begin
            saturate_integrator = value[23:0];
        end
    end
endfunction

function signed [23:0] clamp_interval;
    input signed [24:0] value;
    begin
        if (value > INTERVAL_MAX) begin
            clamp_interval = INTERVAL_MAX;
        end else if (value < INTERVAL_MIN) begin
            clamp_interval = INTERVAL_MIN;
        end else begin
            clamp_interval = value[23:0];
        end
    end
endfunction

wire timing_metric_ok = (lock_warmup == LOCK_WARMUP)
                     && (mid_power_average >= 38'd4096)
                     && (ted_abs_average <= (mid_power_average << 1))
                     && (abs38(ted_mean) <= (mid_power_average >> 3));
wire interval_at_limit = (interval_reg <= INTERVAL_MIN + 24'sd1)
                      || (interval_reg >= INTERVAL_MAX - 24'sd1);
wire ted_update_event = farrow_valid && (half_phase == 1'b0)
                     && (half_history_count == 2'd2);
wire signed [37:0] ted_error_p0_sum =
    $signed({ted_i_product_p0[36], ted_i_product_p0})
  + $signed({ted_q_product_p0[36], ted_q_product_p0});
wire [37:0] mid_power_p0_sum = {2'b0, mid_i_square_p0}
                             + {2'b0, mid_q_square_p0};
wire signed [37:0] loop_i_step_p1 = track_mode_p1
    ? -round_shift38(ted_error_p1, TRACK_KI_SHIFT - INTEGRATOR_FRAC)
    : -round_shift38(ted_error_p1, ACQ_KI_SHIFT - INTEGRATOR_FRAC);
wire signed [37:0] loop_p_step_p1 = track_mode_p1
    ? -round_shift38(ted_error_p1, TRACK_KP_SHIFT)
    : -round_shift38(ted_error_p1, ACQ_KP_SHIFT);
wire [37:0] ted_abs_p1 = abs38(ted_error_p1);
wire signed [38:0] ted_mean_delta_p1 = $signed({ted_error_p1[37], ted_error_p1})
                                     - $signed({ted_mean[37], ted_mean});
wire signed [37:0] integrator_sum_p2 =
    $signed({{2{interval_integrator[35]}}, interval_integrator})
  + loop_i_step_p2;
wire signed [35:0] integrator_acc_next_p2 =
    (integrator_sum_p2 > 38'sd67108864) ? 36'sd67108864
  : (integrator_sum_p2 < -38'sd67108864) ? -36'sd67108864
  : integrator_sum_p2[35:0];
wire signed [37:0] integrator_rounded_p3 = round_shift38(
    $signed({{2{integrator_acc_p3[35]}}, integrator_acc_p3}), INTEGRATOR_FRAC);
wire signed [24:0] interval_sum_p4 =
    $signed({integrator_rounded_p4[23], integrator_rounded_p4[23:0]})
  + $signed({INTERVAL_NOM[23], INTERVAL_NOM});
wire signed [23:0] interval_next_p5 = clamp_interval(interval_sum_p5);
// Modular timestamp comparison.  The signed subtraction remains valid across
// the inevitable 32-bit Q16.16 wrap as long as the scheduled event is less
// than half the counter range away; here it is only about 2.5 samples away.
wire signed [31:0] event_time_delta = $signed(sample_position - next_event_time);

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        hist_i_m1          <= 18'sd0;
        hist_i_0           <= 18'sd0;
        hist_i_p1          <= 18'sd0;
        hist_q_m1          <= 18'sd0;
        hist_q_0           <= 18'sd0;
        hist_q_p1          <= 18'sd0;
        history_count      <= 3'd0;
        sample_position    <= 32'd0;
        next_event_time    <= 32'd0;
        event_mu           <= 16'd0;
        event_pending      <= 1'b0;
        previous2_i        <= 18'sd0;
        previous2_q        <= 18'sd0;
        previous1_i        <= 18'sd0;
        previous1_q        <= 18'sd0;
        half_history_count <= 2'd0;
        half_phase         <= 1'b0;
        interval_integrator <= 36'sd0;
        interval_reg       <= INTERVAL_NOM;
        phase_adjust       <= 24'sd0;
        ted_abs_average    <= 38'd0;
        ted_mean           <= 38'sd0;
        mid_power_average  <= 38'd0;
        lock_warmup        <= 11'd0;
        stable_symbols     <= 7'd0;
        timing_lock_reg    <= 1'b0;
        m_i_reg            <= 18'sd0;
        m_q_reg            <= 18'sd0;
        m_valid_reg        <= 1'b0;
        ted_valid_pipe     <= 6'd0;
    end else if (!en || clear) begin
        hist_i_m1          <= 18'sd0;
        hist_i_0           <= 18'sd0;
        hist_i_p1          <= 18'sd0;
        hist_q_m1          <= 18'sd0;
        hist_q_0           <= 18'sd0;
        hist_q_p1          <= 18'sd0;
        history_count      <= 3'd0;
        sample_position    <= 32'd0;
        next_event_time    <= 32'd0;
        event_mu           <= 16'd0;
        event_pending      <= 1'b0;
        previous2_i        <= 18'sd0;
        previous2_q        <= 18'sd0;
        previous1_i        <= 18'sd0;
        previous1_q        <= 18'sd0;
        half_history_count <= 2'd0;
        half_phase         <= 1'b0;
        interval_integrator <= 36'sd0;
        interval_reg       <= INTERVAL_NOM;
        phase_adjust       <= 24'sd0;
        ted_abs_average    <= 38'd0;
        ted_mean           <= 38'sd0;
        mid_power_average  <= 38'd0;
        lock_warmup        <= 11'd0;
        stable_symbols     <= 7'd0;
        timing_lock_reg    <= 1'b0;
        m_i_reg            <= 18'sd0;
        m_q_reg            <= 18'sd0;
        m_valid_reg        <= 1'b0;
        ted_valid_pipe     <= 6'd0;
    end else begin
        m_valid_reg <= 1'b0;
        ted_valid_pipe[0]   <= ted_update_event;
        ted_valid_pipe[5:1] <= ted_valid_pipe[4:0];

        if (s_valid) begin
            hist_i_m1       <= hist_i_0;
            hist_i_0        <= hist_i_p1;
            hist_i_p1       <= s_i;
            hist_q_m1       <= hist_q_0;
            hist_q_0        <= hist_q_p1;
            hist_q_p1       <= s_q;
            sample_position <= sample_position + 32'h0001_0000;

            if (history_count < 3'd4) begin
                history_count <= history_count + 1'b1;
                if (history_count == 3'd3) begin
                    next_event_time <= sample_position + INTERVAL_NOM;
                end
            end else begin
                // A pending interpolation is consumed by this new p2 sample.
                event_pending <= 1'b0;
                // Interpolation is issued on the following valid input.  Waiting
                // until sample_position is strictly beyond the event keeps an
                // integer event (mu=0) aligned with s_0 instead of the preceding
                // sample.  Fractional events are unaffected.
                if (event_time_delta > 32'sd0) begin
                    event_mu        <= next_event_time[15:0];
                    event_pending   <= 1'b1;
                    // Extend signed corrections before the unsigned modulo
                    // timestamp addition; zero extension adds 256 samples for
                    // every negative 24-bit phase correction.
                    next_event_time <= next_event_time
                                     + {{8{interval_reg[23]}}, interval_reg}
                                     + {{8{phase_adjust[23]}}, phase_adjust};
                    phase_adjust    <= 24'sd0;
                end
            end
        end

        if (farrow_valid) begin
            previous2_i <= previous1_i;
            previous2_q <= previous1_q;
            previous1_i <= farrow_i;
            previous1_q <= farrow_q;
            half_phase  <= ~half_phase;
            if (half_history_count < 2'd2) begin
                half_history_count <= half_history_count + 1'b1;
            end

            // Even half-symbol events are the late sample for a completed
            // early/mid/late triplet.  The next triplet reuses this late point.
            if ((half_phase == 1'b0) && (half_history_count == 2'd2)) begin
                m_i_reg     <= previous1_i;
                m_q_reg     <= previous1_q;
                m_valid_reg <= 1'b1;

                ted_i_product_p0 <= ted_i_product;
                ted_q_product_p0 <= ted_q_product;
                mid_i_square_p0  <= mid_i_square;
                mid_q_square_p0  <= mid_q_square;
                track_mode_p0     <= track_mode;
                timing_metric_ok_p0 <= timing_metric_ok;
                interval_at_limit_p0 <= interval_at_limit;
            end
        end

        if (ted_valid_pipe[0]) begin
            ted_error_p1 <= ted_error_p0_sum;
            mid_power_p1 <= mid_power_p0_sum;
            track_mode_p1 <= track_mode_p0;
            timing_metric_ok_p1 <= timing_metric_ok_p0;
            interval_at_limit_p1 <= interval_at_limit_p0;
        end

        if (ted_valid_pipe[1]) begin
            loop_i_step_p2 <= loop_i_step_p1;
            loop_p_step_p2 <= loop_p_step_p1;
            ted_abs_average <= ted_abs_average
                             - (ted_abs_average >> LOCK_AVG_SHIFT)
                             + (ted_abs_p1 >> LOCK_AVG_SHIFT);
            ted_mean <= ted_mean + (ted_mean_delta_p1 >>> LOCK_AVG_SHIFT);
            mid_power_average <= mid_power_average
                               - (mid_power_average >> LOCK_AVG_SHIFT)
                               + (mid_power_p1 >> LOCK_AVG_SHIFT);
            if (lock_warmup < LOCK_WARMUP)
                lock_warmup <= lock_warmup + 1'b1;

            if (timing_metric_ok_p1 && !interval_at_limit_p1) begin
                if (stable_symbols < LOCK_COUNT) begin
                    stable_symbols <= stable_symbols + 1'b1;
                end
                if (stable_symbols == LOCK_COUNT - 1) begin
                    timing_lock_reg <= 1'b1;
                end
            end else begin
                stable_symbols  <= 7'd0;
                timing_lock_reg <= 1'b0;
            end
        end

        if (ted_valid_pipe[2]) begin
            interval_integrator <= integrator_acc_next_p2;
            integrator_acc_p3   <= integrator_acc_next_p2;
            phase_adjust        <= saturate_integrator(loop_p_step_p2);
        end
        if (ted_valid_pipe[3]) begin
            integrator_rounded_p4 <= integrator_rounded_p3;
        end
        if (ted_valid_pipe[4]) begin
            interval_sum_p5 <= interval_sum_p4;
        end
        if (ted_valid_pipe[5]) begin
            interval_reg <= interval_next_p5;
        end
    end
end

assign m_i = m_i_reg;
assign m_q = m_q_reg;
assign m_valid = m_valid_reg;
assign timing_lock = timing_lock_reg;

endmodule
