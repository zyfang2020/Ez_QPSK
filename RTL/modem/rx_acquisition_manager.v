module rx_acquisition_manager (
    input  wire                    clk,
    input  wire                    rst_n,
    input  wire                    en,
    input  wire                    signal_present,
    input  wire                    timing_lock,
    input  wire                    carrier_lock,
    input  wire                    sync_lock,
    output wire                    timing_clear,
    output wire                    timing_track_mode,
    output wire                    carrier_clear,
    output wire                    carrier_track_mode,
    output wire                    sync_clear,
    output wire                    rx_lock
);

    localparam [2:0] WAIT_SIGNAL = 3'd0;
    localparam [2:0] TIMING_ACQ  = 3'd1;
    localparam [2:0] CARRIER_ACQ = 3'd2;
    localparam [2:0] SYNC_SEARCH = 3'd3;
    localparam [2:0] TRACK       = 3'd4;

    reg [2:0] state;
    reg [2:0] next_state;
    reg       timing_clear_r;
    reg       timing_track_mode_r;
    reg       carrier_clear_r;
    reg       carrier_track_mode_r;
    reg       sync_clear_r;
    reg       rx_lock_r;

    always @* begin
        next_state = state;
        case (state)
            WAIT_SIGNAL: begin
                if (signal_present)
                    next_state = TIMING_ACQ;
            end

            TIMING_ACQ: begin
                if (!signal_present)
                    next_state = WAIT_SIGNAL;
                else if (timing_lock)
                    next_state = CARRIER_ACQ;
            end

            CARRIER_ACQ: begin
                if (!signal_present)
                    next_state = WAIT_SIGNAL;
                else if (!timing_lock)
                    next_state = TIMING_ACQ;
                else if (carrier_lock)
                    next_state = SYNC_SEARCH;
            end

            SYNC_SEARCH: begin
                if (!signal_present)
                    next_state = WAIT_SIGNAL;
                else if (!timing_lock)
                    next_state = TIMING_ACQ;
                else if (!carrier_lock)
                    next_state = CARRIER_ACQ;
                else if (sync_lock)
                    next_state = TRACK;
            end

            TRACK: begin
                if (!signal_present)
                    next_state = WAIT_SIGNAL;
                else if (!timing_lock)
                    next_state = TIMING_ACQ;
                else if (!carrier_lock)
                    next_state = CARRIER_ACQ;
                else if (!sync_lock)
                    next_state = SYNC_SEARCH;
            end

            default: next_state = WAIT_SIGNAL;
        endcase
    end

    always @* begin
        timing_clear_r      = 1'b1;
        timing_track_mode_r = 1'b0;
        carrier_clear_r     = 1'b1;
        carrier_track_mode_r = 1'b0;
        sync_clear_r        = 1'b1;
        rx_lock_r           = 1'b0;

        case (state)
            TIMING_ACQ: begin
                timing_clear_r = 1'b0;
            end

            CARRIER_ACQ: begin
                timing_clear_r  = 1'b0;
                carrier_clear_r = 1'b0;
            end

            SYNC_SEARCH: begin
                timing_clear_r  = 1'b0;
                carrier_clear_r = 1'b0;
                sync_clear_r    = 1'b0;
            end

            TRACK: begin
                timing_clear_r       = 1'b0;
                timing_track_mode_r  = 1'b1;
                carrier_clear_r      = 1'b0;
                carrier_track_mode_r = 1'b1;
                sync_clear_r         = 1'b0;
                rx_lock_r            = 1'b1;
            end

            default: begin
            end
        endcase
    end

    assign timing_clear      = timing_clear_r;
    assign timing_track_mode = timing_track_mode_r;
    assign carrier_clear     = carrier_clear_r;
    assign carrier_track_mode = carrier_track_mode_r;
    assign sync_clear        = sync_clear_r;
    assign rx_lock           = rx_lock_r;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            state <= WAIT_SIGNAL;
        else if (!en)
            state <= WAIT_SIGNAL;
        else
            state <= next_state;
    end

endmodule
