// -----------------------------------------------------------------------------
// Module: rx_web_monitor
// Function: Hardware online telemetry, 1e-9+ PRBS7 BER counter, ADC statistics,
//           and 8192 x 32-bit BRAM snapshot capture for Web UI inspection.
//
// Features (all synchronous to clk = 100 MHz):
//   1. Hardware PRBS7 BER Engine (48-bit total_bits, 32-bit err_bits, 32-bit frames,
//      16-bit lock-loss counter, 32-bit elapsed ms):
//      - Matches qpsk_test_gen MODE_FRAME exactly:
//          32-symbol sync + 256-symbol PRBS7 payload (seed 7'h5D, x^7+x^6+1).
//      - Optional target bit gate (e.g. 1,000,000,000 bits for 1e-9 test; 0=continuous).
//      - Optional selftest source (ideal 2 Msym/s internal frame -> guaranteed 0 BER).
//   2. Rolling ADC Window Statistics (every 2^20 = 1,048,576 samples = 10.49 ms):
//      - Latches min[9:0], max[9:0], and 12-bit saturated clip count (<=2 or >=1021).
//   3. 8192 x 32-bit Dual-Port BRAM Snapshot Buffer (8 x RAMB36):
//      - src=0: Packed 16,384 raw 10-bit ADC samples (2 samples/word, 163.84 us @ 100 MSPS)
//      - src=1: Up to 8,192 post-carrier-recovery QPSK I/Q constellation points
//               {carrier_q[17:2], carrier_i[17:2]}
//      - src=2: Up to 8,192 post-timing-recovery (pre-carrier) I/Q points
//               {timing_q[17:2], timing_i[17:2]}
// -----------------------------------------------------------------------------
module rx_web_monitor (
    input  wire        clk,
    input  wire        rst_n,
    // Live RX signals from pl_comm_top
    input  wire [9:0]  adc_sample,
    input  wire        adc_valid,
    input  wire        rx_lock,
    input  wire [1:0]  frame_sym,
    input  wire        frame_valid,
    input  wire        frame_start,
    input  wire [36:0] observe_carrier, // {carrier_valid, carrier_i[17:0], carrier_q[17:0]}
    input  wire [36:0] observe_timing,  // {timing_valid,  timing_i[17:0],  timing_q[17:0]}
    // BER control from AXI-Lite
    input  wire        ber_start_pulse,
    input  wire        ber_stop_pulse,
    input  wire        ber_use_selftest,
    input  wire [47:0] ber_target_bits,
    // BER status to AXI-Lite
    output reg         ber_running,
    output reg         ber_done,
    output reg  [47:0] ber_total_bits,
    output reg  [31:0] ber_err_bits,
    output reg  [31:0] ber_frame_cnt,
    output reg  [15:0] ber_loss_cnt,
    output reg  [31:0] ber_elapsed_ms,
    // ADC rolling stats to AXI-Lite
    output reg  [9:0]  adc_stat_min,
    output reg  [9:0]  adc_stat_max,
    output reg  [11:0] adc_stat_clip,
    // Snapshot capture control & BRAM read port from AXI-Lite
    input  wire        cap_start_pulse,
    input  wire [1:0]  cap_src_sel,
    input  wire [13:0] cap_len_words,   // 1..8192 (0 defaults to 8192)
    output reg         cap_busy,
    output reg         cap_done,
    output reg  [1:0]  cap_active_src,
    output reg  [13:0] cap_captured_words,
    input  wire [12:0] bram_rd_addr,
    output reg  [31:0] bram_rd_data
);

localparam [6:0]  PRBS7_SEED   = 7'h5D;
localparam [63:0] SYNC_WORD    = 64'h3897_DDCA_927A_314C;
localparam [16:0] CLKS_PER_MS  = 17'd99999; // 100,000 clocks @ 100 MHz = 1 ms

// =============================================================================
// 1. Optional ideal 2 Msym/s self-test frame generator (for BER verification)
// =============================================================================
reg [5:0] st_clk_cnt;
reg [8:0] st_sym_pos;
reg [6:0] st_lfsr;
reg [1:0] st_sym;
reg       st_valid;
reg       st_start;

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        st_clk_cnt <= 6'd0;
        st_sym_pos <= 9'd0;
        st_lfsr    <= PRBS7_SEED;
        st_sym     <= 2'b00;
        st_valid   <= 1'b0;
        st_start   <= 1'b0;
    end else if (!(ber_running && ber_use_selftest)) begin
        st_clk_cnt <= 6'd0;
        st_sym_pos <= 9'd0;
        st_lfsr    <= PRBS7_SEED;
        st_sym     <= 2'b00;
        st_valid   <= 1'b0;
        st_start   <= 1'b0;
    end else begin
        st_valid <= 1'b0;
        st_start <= 1'b0;
        if (st_clk_cnt == 6'd49) begin
            st_clk_cnt <= 6'd0;
            st_valid   <= 1'b1;
            st_start   <= (st_sym_pos == 9'd0);
            if (st_sym_pos < 9'd32) begin
                st_sym <= SYNC_WORD[63 - (st_sym_pos << 1) -: 2];
                if (st_sym_pos == 9'd31)
                    st_lfsr <= PRBS7_SEED;
            end else begin
                st_sym  <= st_lfsr[1:0];
                st_lfsr <= {st_lfsr[5:0], st_lfsr[6] ^ st_lfsr[5]};
            end
            st_sym_pos <= (st_sym_pos == 9'd287) ? 9'd0 : (st_sym_pos + 9'd1);
        end else begin
            st_clk_cnt <= st_clk_cnt + 6'd1;
        end
    end
end

wire       mon_locked = ber_use_selftest ? 1'b1     : rx_lock;
wire [1:0] mon_sym    = ber_use_selftest ? st_sym   : frame_sym;
wire       mon_valid  = ber_use_selftest ? st_valid : frame_valid;
wire       mon_start  = ber_use_selftest ? st_start : frame_start;

// =============================================================================
// 2. 48-bit Hardware PRBS7 BER Counter (1e-9+ capable)
// =============================================================================
reg        in_frame;
reg [8:0]  ber_sym_pos;
reg [6:0]  ref_lfsr;
reg        prev_locked;
reg [16:0] ms_clk_cnt;

wire [1:0] sym_xor  = mon_sym ^ ref_lfsr[1:0];
wire [1:0] sym_errs = {1'b0, sym_xor[1]} + {1'b0, sym_xor[0]};
wire [47:0] next_bits = ber_total_bits + 48'd2;
wire target_hit = (ber_target_bits != 48'd0) && (next_bits >= ber_target_bits);

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        ber_running    <= 1'b0;
        ber_done       <= 1'b0;
        ber_total_bits <= 48'd0;
        ber_err_bits   <= 32'd0;
        ber_frame_cnt  <= 32'd0;
        ber_loss_cnt   <= 16'd0;
        ber_elapsed_ms <= 32'd0;
        in_frame       <= 1'b0;
        ber_sym_pos    <= 9'd0;
        ref_lfsr       <= PRBS7_SEED;
        prev_locked    <= 1'b0;
        ms_clk_cnt     <= 17'd0;
    end else begin
        prev_locked <= mon_locked;

        if (ber_start_pulse) begin
            ber_running    <= 1'b1;
            ber_done       <= 1'b0;
            ber_total_bits <= 48'd0;
            ber_err_bits   <= 32'd0;
            ber_frame_cnt  <= 32'd0;
            ber_loss_cnt   <= 16'd0;
            ber_elapsed_ms <= 32'd0;
            in_frame       <= 1'b0;
            ber_sym_pos    <= 9'd0;
            ref_lfsr       <= PRBS7_SEED;
            ms_clk_cnt     <= 17'd0;
        end else if (ber_stop_pulse) begin
            ber_running <= 1'b0;
            in_frame    <= 1'b0;
        end else if (ber_running) begin
            // Millisecond timer
            if (ms_clk_cnt == CLKS_PER_MS) begin
                ms_clk_cnt <= 17'd0;
                if (ber_elapsed_ms != 32'hFFFF_FFFF)
                    ber_elapsed_ms <= ber_elapsed_ms + 32'd1;
            end else begin
                ms_clk_cnt <= ms_clk_cnt + 17'd1;
            end

            // Track lock losses during an active BER run
            if (prev_locked && !mon_locked) begin
                if (ber_loss_cnt != 16'hFFFF)
                    ber_loss_cnt <= ber_loss_cnt + 16'd1;
                in_frame <= 1'b0;
            end

            if (!mon_locked) begin
                in_frame <= 1'b0;
            end else if (mon_valid) begin
                if (mon_start) begin
                    // Symbol 0 of 288-symbol frame (sync word start)
                    in_frame    <= 1'b1;
                    ber_sym_pos <= 9'd1;
                    ref_lfsr    <= PRBS7_SEED;
                end else if (in_frame) begin
                    if (ber_sym_pos < 9'd32) begin
                        // Sync header symbols 1..31; seed LFSR for symbol 32
                        if (ber_sym_pos == 9'd31)
                            ref_lfsr <= PRBS7_SEED;
                        ber_sym_pos <= ber_sym_pos + 9'd1;
                    end else begin
                        // Payload symbols 32..287 (256 symbols = 512 bits)
                        ber_total_bits <= next_bits;
                        if (ber_err_bits <= (32'hFFFF_FFFF - {30'd0, sym_errs}))
                            ber_err_bits <= ber_err_bits + {30'd0, sym_errs};
                        else
                            ber_err_bits <= 32'hFFFF_FFFF;

                        ref_lfsr <= {ref_lfsr[5:0], ref_lfsr[6] ^ ref_lfsr[5]};

                        if (ber_sym_pos == 9'd287) begin
                            if (ber_frame_cnt != 32'hFFFF_FFFF)
                                ber_frame_cnt <= ber_frame_cnt + 32'd1;
                            in_frame    <= 1'b0;
                            ber_sym_pos <= 9'd0;
                        end else begin
                            ber_sym_pos <= ber_sym_pos + 9'd1;
                        end

                        if (target_hit) begin
                            ber_running <= 1'b0;
                            ber_done    <= 1'b1;
                            in_frame    <= 1'b0;
                        end
                    end
                end
            end
        end
    end
end

// =============================================================================
// 3. Rolling ADC Window Statistics (2^20 samples = 10.49 ms @ 100 MHz)
// =============================================================================
reg [19:0] stat_cnt;
reg [9:0]  cur_min;
reg [9:0]  cur_max;
reg [11:0] cur_clip;

wire adc_is_clip = (adc_sample <= 10'd2) || (adc_sample >= 10'd1021);

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        stat_cnt      <= 20'd0;
        cur_min       <= 10'd1023;
        cur_max       <= 10'd0;
        cur_clip      <= 12'd0;
        adc_stat_min  <= 10'd512;
        adc_stat_max  <= 10'd512;
        adc_stat_clip <= 12'd0;
    end else if (adc_valid) begin
        if (stat_cnt == 20'hFFFFF) begin
            adc_stat_min  <= (adc_sample < cur_min) ? adc_sample : cur_min;
            adc_stat_max  <= (adc_sample > cur_max) ? adc_sample : cur_max;
            adc_stat_clip <= (adc_is_clip && cur_clip != 12'hFFF) ? (cur_clip + 12'd1) : cur_clip;
            stat_cnt      <= 20'd0;
            cur_min       <= 10'd1023;
            cur_max       <= 10'd0;
            cur_clip      <= 12'd0;
        end else begin
            stat_cnt <= stat_cnt + 20'd1;
            if (adc_sample < cur_min) cur_min <= adc_sample;
            if (adc_sample > cur_max) cur_max <= adc_sample;
            if (adc_is_clip && cur_clip != 12'hFFF) cur_clip <= cur_clip + 12'd1;
        end
    end
end

// =============================================================================
// 4. 8192 x 32-bit Snapshot BRAM (16,384 ADC samples or 8,192 I/Q points)
// =============================================================================
(* ram_style = "block" *) reg [31:0] snap_bram [0:8191];

reg        adc_pack_half;
reg [9:0]  adc_even_reg;
reg [13:0] cap_target_words;
reg [12:0] cap_wr_addr;

wire        carrier_valid = observe_carrier[36];
wire [15:0] carrier_i16   = observe_carrier[35:20]; // top 16 bits of signed 18-bit I
wire [15:0] carrier_q16   = observe_carrier[17:2];  // top 16 bits of signed 18-bit Q

wire        timing_valid  = observe_timing[36];
wire [15:0] timing_i16    = observe_timing[35:20];
wire [15:0] timing_q16    = observe_timing[17:2];

reg         bram_we;
reg [12:0]  bram_waddr;
reg [31:0]  bram_wdata;

// Registered synchronous BRAM write & read
always @(posedge clk) begin
    if (bram_we) begin
        snap_bram[bram_waddr] <= bram_wdata;
    end
    bram_rd_data <= snap_bram[bram_rd_addr];
end

wire [13:0] req_words = (cap_len_words == 14'd0 || cap_len_words > 14'd8192)
                        ? 14'd8192 : cap_len_words;

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        cap_busy           <= 1'b0;
        cap_done           <= 1'b0;
        cap_active_src     <= 2'd0;
        cap_captured_words <= 14'd0;
        cap_target_words   <= 14'd8192;
        cap_wr_addr        <= 13'd0;
        adc_pack_half      <= 1'b0;
        adc_even_reg       <= 10'd0;
        bram_we            <= 1'b0;
        bram_waddr         <= 13'd0;
        bram_wdata         <= 32'd0;
    end else begin
        bram_we <= 1'b0;
        if (cap_start_pulse) begin
            cap_busy           <= 1'b1;
            cap_done           <= 1'b0;
            cap_active_src     <= cap_src_sel;
            cap_captured_words <= 14'd0;
            cap_target_words   <= req_words;
            cap_wr_addr        <= 13'd0;
            adc_pack_half      <= 1'b0;
        end else if (cap_busy) begin
            case (cap_active_src)
                2'd0: begin
                    // Pack 2 x 10-bit ADC samples per 32-bit word -> up to 16,384 samples
                    if (adc_valid) begin
                        if (!adc_pack_half) begin
                            adc_even_reg  <= adc_sample;
                            adc_pack_half <= 1'b1;
                        end else begin
                            adc_pack_half      <= 1'b0;
                            bram_we            <= 1'b1;
                            bram_waddr         <= cap_wr_addr;
                            bram_wdata         <= {6'd0, adc_sample, 6'd0, adc_even_reg};
                            cap_captured_words <= cap_captured_words + 14'd1;
                            if ({1'b0, cap_wr_addr} + 14'd1 >= cap_target_words) begin
                                cap_busy <= 1'b0;
                                cap_done <= 1'b1;
                            end else begin
                                cap_wr_addr <= cap_wr_addr + 13'd1;
                            end
                        end
                    end
                end

                2'd1: begin
                    // Post-carrier-recovery QPSK constellation I/Q
                    if (carrier_valid) begin
                        bram_we            <= 1'b1;
                        bram_waddr         <= cap_wr_addr;
                        bram_wdata         <= {carrier_q16, carrier_i16};
                        cap_captured_words <= cap_captured_words + 14'd1;
                        if ({1'b0, cap_wr_addr} + 14'd1 >= cap_target_words) begin
                            cap_busy <= 1'b0;
                            cap_done <= 1'b1;
                        end else begin
                            cap_wr_addr <= cap_wr_addr + 13'd1;
                        end
                    end
                end

                default: begin
                    // Post-timing-recovery (pre-carrier) I/Q
                    if (timing_valid) begin
                        bram_we            <= 1'b1;
                        bram_waddr         <= cap_wr_addr;
                        bram_wdata         <= {timing_q16, timing_i16};
                        cap_captured_words <= cap_captured_words + 14'd1;
                        if ({1'b0, cap_wr_addr} + 14'd1 >= cap_target_words) begin
                            cap_busy <= 1'b0;
                            cap_done <= 1'b1;
                        end else begin
                            cap_wr_addr <= cap_wr_addr + 13'd1;
                        end
                    end
                end
            endcase
        end
    end
end

endmodule
