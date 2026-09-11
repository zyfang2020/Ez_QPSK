module qpsk_rx_demod #(
    parameter integer ADC_DW  = 10,
    parameter integer PHASE_W = 32
) (
    input  wire                    clk,
    input  wire                    rst_n,
    input  wire                    en,

    input  wire [ADC_DW-1:0]       s_adc,
    input  wire                    s_valid,

    input  wire [PHASE_W-1:0]      cfg_phase_inc,

    output wire [1:0]              m_sym,
    output wire                    m_valid,
    output wire                    m_lock,
    output wire                    m_sync
);

    wire signed [11:0] adc_sample;
    wire               adc_valid;
    wire signed [17:0] ddc_i;
    wire signed [17:0] ddc_q;
    wire               ddc_valid;
    wire signed [19:0] decim_i;
    wire signed [19:0] decim_q;
    wire               decim_valid;
    wire signed [19:0] rrc_i;
    wire signed [19:0] rrc_q;
    wire               rrc_valid;
    wire signed [17:0] agc_i;
    wire signed [17:0] agc_q;
    wire               agc_valid;
    wire               signal_present;
    wire signed [17:0] timing_i;
    wire signed [17:0] timing_q;
    wire               timing_valid;
    wire               timing_lock;
    wire signed [17:0] carrier_i;
    wire signed [17:0] carrier_q;
    wire               carrier_valid;
    wire               carrier_lock;
    wire [1:0]         sliced_sym;
    wire               sliced_valid;
    wire [1:0]         resolved_sym;
    wire               resolved_valid;
    wire               sync_lock;
    wire               timing_clear;
    wire               timing_track_mode;
    wire               carrier_clear;
    wire               carrier_track_mode;
    wire               sync_clear;
    wire               manager_rx_lock;

    rx_adc_frontend u_rx_adc_frontend (
        .clk      (clk),
        .rst_n    (rst_n),
        .en       (en),
        .s_adc    (s_adc),
        .s_valid  (s_valid),
        .m_sample (adc_sample),
        .m_valid  (adc_valid)
    );

    rx_ddc u_rx_ddc (
        .clk           (clk),
        .rst_n         (rst_n),
        .en            (en),
        .s_sample      (adc_sample),
        .s_valid       (adc_valid),
        .cfg_phase_inc (cfg_phase_inc),
        .m_i           (ddc_i),
        .m_q           (ddc_q),
        .m_valid       (ddc_valid)
    );

    rx_decim_fir u_rx_decim_fir (
        .clk     (clk),
        .rst_n   (rst_n),
        .en      (en),
        .s_i     (ddc_i),
        .s_q     (ddc_q),
        .s_valid (ddc_valid),
        .m_i     (decim_i),
        .m_q     (decim_q),
        .m_valid (decim_valid)
    );

    rx_rrc_filter u_rx_rrc_filter (
        .clk     (clk),
        .rst_n   (rst_n),
        .en      (en),
        .s_i     (decim_i),
        .s_q     (decim_q),
        .s_valid (decim_valid),
        .m_i     (rrc_i),
        .m_q     (rrc_q),
        .m_valid (rrc_valid)
    );

    rx_agc #(
        .SIGNAL_ON_POWER  (41'd4096),
        .SIGNAL_OFF_POWER (41'd1024)
    ) u_rx_agc (
        .clk            (clk),
        .rst_n          (rst_n),
        .en             (en),
        .s_i            (rrc_i),
        .s_q            (rrc_q),
        .s_valid        (rrc_valid),
        .m_i            (agc_i),
        .m_q            (agc_q),
        .m_valid        (agc_valid),
        .signal_present (signal_present)
    );

    rx_timing_gardner u_rx_timing_gardner (
        .clk        (clk),
        .rst_n      (rst_n),
        .en         (en),
        .clear      (timing_clear),
        .track_mode (timing_track_mode),
        .s_i        (agc_i),
        .s_q        (agc_q),
        .s_valid    (agc_valid),
        .m_i        (timing_i),
        .m_q        (timing_q),
        .m_valid    (timing_valid),
        .timing_lock(timing_lock)
    );

    rx_carrier_recovery u_rx_carrier_recovery (
        .clk         (clk),
        .rst_n       (rst_n),
        .en          (en),
        .clear       (carrier_clear),
        .track_mode  (carrier_track_mode),
        .s_i         (timing_i),
        .s_q         (timing_q),
        .s_valid     (timing_valid),
        .m_i         (carrier_i),
        .m_q         (carrier_q),
        .m_valid     (carrier_valid),
        .carrier_lock(carrier_lock)
    );

    rx_qpsk_slicer u_rx_qpsk_slicer (
        .clk     (clk),
        .rst_n   (rst_n),
        .en      (en),
        .s_i     (carrier_i),
        .s_q     (carrier_q),
        .s_valid (carrier_valid),
        .m_sym   (sliced_sym),
        .m_valid (sliced_valid)
    );

    rx_sync_resolver u_rx_sync_resolver (
        .clk       (clk),
        .rst_n     (rst_n),
        .en        (en),
        .clear     (sync_clear),
        .s_sym     (sliced_sym),
        .s_valid   (sliced_valid),
        .m_sym     (resolved_sym),
        .m_valid   (resolved_valid),
        .m_sync    (m_sync),
        .sync_lock (sync_lock)
    );

    rx_acquisition_manager u_rx_acquisition_manager (
        .clk                (clk),
        .rst_n              (rst_n),
        .en                 (en),
        .signal_present     (signal_present),
        .timing_lock        (timing_lock),
        .carrier_lock       (carrier_lock),
        .sync_lock          (sync_lock),
        .timing_clear       (timing_clear),
        .timing_track_mode  (timing_track_mode),
        .carrier_clear      (carrier_clear),
        .carrier_track_mode (carrier_track_mode),
        .sync_clear         (sync_clear),
        .rx_lock            (manager_rx_lock)
    );

    assign m_sym   = resolved_sym;
    assign m_valid = resolved_valid && manager_rx_lock;
    // Qualify the component locks with the manager's TRACK state so m_lock
    // cannot precede the first payload-valid window by one control cycle.
    assign m_lock  = manager_rx_lock && signal_present && timing_lock
                   && carrier_lock && sync_lock;

endmodule
