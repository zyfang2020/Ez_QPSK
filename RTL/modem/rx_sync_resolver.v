module rx_sync_resolver (
    input  wire                    clk,
    input  wire                    rst_n,
    input  wire                    en,
    input  wire                    clear,
    input  wire [1:0]              s_sym,
    input  wire                    s_valid,
    output wire [1:0]              m_sym,
    output wire                    m_valid,
    output wire                    m_sync,
    output wire                    sync_lock,
    output wire [1:0]              frame_sym,
    output wire                    frame_valid,
    output wire                    frame_start
);

    localparam [63:0] SYNC_WORD       = 64'h3897_DDCA_927A_314C;
    localparam [1:0]  ROT_0           = 2'd0;
    localparam [1:0]  ROT_90          = 2'd1;
    localparam [1:0]  ROT_180         = 2'd2;
    localparam [1:0]  ROT_270         = 2'd3;
    localparam [1:0]  ST_SEARCH       = 2'd0;
    localparam [1:0]  ST_PAYLOAD      = 2'd1;
    localparam [1:0]  ST_EXPECT_SYNC  = 2'd2;

    reg [63:0] search_history;
    reg [5:0]  search_fill_count;
    reg [1:0]  state;
    reg [1:0]  selected_rotation;
    reg [7:0]  payload_index;
    reg [5:0]  expected_index;
    reg [5:0]  expected_matches;
    reg [1:0]  missed_syncs;
    reg        sync_lock_r;
    reg [1:0]  m_sym_r;
    reg        m_valid_r;
    reg        m_sync_r;

    reg [63:0] search_window;
    reg [5:0]  match_0;
    reg [5:0]  match_90;
    reg [5:0]  match_180;
    reg [5:0]  match_270;
    reg [5:0]  best_match;
    reg [1:0]  best_rotation;
    reg        best_unique;
    integer    k;

    wire [1:0] corrected_symbol;
    wire       expected_match;

    function [1:0] rotate_symbol;
        input [1:0] raw_symbol;
        input [1:0] rotation;
        begin
            case (rotation)
                ROT_0:   rotate_symbol = { raw_symbol[1],  raw_symbol[0]};
                ROT_90:  rotate_symbol = {~raw_symbol[0],  raw_symbol[1]};
                ROT_180: rotate_symbol = {~raw_symbol[1], ~raw_symbol[0]};
                ROT_270: rotate_symbol = { raw_symbol[0], ~raw_symbol[1]};
                default: rotate_symbol = 2'b00;
            endcase
        end
    endfunction

    assign corrected_symbol = rotate_symbol(s_sym, selected_rotation);
    assign expected_match =
        (corrected_symbol == SYNC_WORD[63 - (expected_index * 2) -: 2]);

    // The incoming symbol is appended before evaluating the 32-symbol window,
    // so a match is detected on receipt of the final sync symbol.
    always @* begin
        search_window = {search_history[61:0], s_sym};
        match_0   = 6'd0;
        match_90  = 6'd0;
        match_180 = 6'd0;
        match_270 = 6'd0;
        for (k = 0; k < 32; k = k + 1) begin
            if (rotate_symbol(search_window[63 - (k * 2) -: 2], ROT_0) ==
                SYNC_WORD[63 - (k * 2) -: 2])
                match_0 = match_0 + 1'b1;
            if (rotate_symbol(search_window[63 - (k * 2) -: 2], ROT_90) ==
                SYNC_WORD[63 - (k * 2) -: 2])
                match_90 = match_90 + 1'b1;
            if (rotate_symbol(search_window[63 - (k * 2) -: 2], ROT_180) ==
                SYNC_WORD[63 - (k * 2) -: 2])
                match_180 = match_180 + 1'b1;
            if (rotate_symbol(search_window[63 - (k * 2) -: 2], ROT_270) ==
                SYNC_WORD[63 - (k * 2) -: 2])
                match_270 = match_270 + 1'b1;
        end

        best_match    = match_0;
        best_rotation = ROT_0;
        best_unique   = 1'b1;
        if (match_90 > best_match) begin
            best_match    = match_90;
            best_rotation = ROT_90;
            best_unique   = 1'b1;
        end else if (match_90 == best_match) begin
            best_unique = 1'b0;
        end
        if (match_180 > best_match) begin
            best_match    = match_180;
            best_rotation = ROT_180;
            best_unique   = 1'b1;
        end else if (match_180 == best_match) begin
            best_unique = 1'b0;
        end
        if (match_270 > best_match) begin
            best_match    = match_270;
            best_rotation = ROT_270;
            best_unique   = 1'b1;
        end else if (match_270 == best_match) begin
            best_unique = 1'b0;
        end
    end

    assign m_sym     = m_sym_r;
    assign m_valid   = m_valid_r;
    assign m_sync    = m_sync_r;
    assign sync_lock = sync_lock_r;
    // After acquisition, use the predicted frame boundary and pass the actual
    // decisions, including sync symbols that fail the correlation threshold.
    assign frame_sym   = corrected_symbol;
    assign frame_valid = s_valid && sync_lock_r && en && !clear;
    assign frame_start = frame_valid && state == ST_EXPECT_SYNC && expected_index == 0;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            search_history    <= 64'd0;
            search_fill_count <= 6'd0;
            state             <= ST_SEARCH;
            selected_rotation <= ROT_0;
            payload_index     <= 8'd0;
            expected_index    <= 6'd0;
            expected_matches  <= 6'd0;
            missed_syncs      <= 2'd0;
            sync_lock_r       <= 1'b0;
            m_sym_r           <= 2'b00;
            m_valid_r         <= 1'b0;
            m_sync_r          <= 1'b0;
        end else if (!en || clear) begin
            search_history    <= 64'd0;
            search_fill_count <= 6'd0;
            state             <= ST_SEARCH;
            selected_rotation <= ROT_0;
            payload_index     <= 8'd0;
            expected_index    <= 6'd0;
            expected_matches  <= 6'd0;
            missed_syncs      <= 2'd0;
            sync_lock_r       <= 1'b0;
            m_sym_r           <= 2'b00;
            m_valid_r         <= 1'b0;
            m_sync_r          <= 1'b0;
        end else begin
            m_valid_r <= 1'b0;
            m_sync_r  <= 1'b0;

            if (s_valid) begin
                search_history <= search_window;
                if (search_fill_count < 6'd32)
                    search_fill_count <= search_fill_count + 1'b1;
                case (state)
                    ST_SEARCH: begin
                        // search_window already includes the current symbol, so
                        // an old count of 31 means this is the 32nd real sample.
                        if ((search_fill_count >= 6'd31) && best_unique &&
                            (best_match >= 6'd30)) begin
                            selected_rotation <= best_rotation;
                            sync_lock_r       <= 1'b1;
                            state             <= ST_PAYLOAD;
                            payload_index     <= 8'd0;
                            missed_syncs      <= 2'd0;
                            m_sync_r          <= 1'b1;
                        end
                    end

                    ST_PAYLOAD: begin
                        m_sym_r   <= corrected_symbol;
                        m_valid_r <= 1'b1;
                        if (payload_index == 8'd255) begin
                            payload_index    <= 8'd0;
                            expected_index   <= 6'd0;
                            expected_matches <= 6'd0;
                            state            <= ST_EXPECT_SYNC;
                        end else begin
                            payload_index <= payload_index + 1'b1;
                        end
                    end

                    ST_EXPECT_SYNC: begin
                        if (expected_index == 6'd31) begin
                            expected_index   <= 6'd0;
                            expected_matches <= 6'd0;
                            if ((expected_matches + (expected_match ? 1'b1 : 1'b0))
                                >= 6'd28) begin
                                state        <= ST_PAYLOAD;
                                missed_syncs <= 2'd0;
                                m_sync_r     <= 1'b1;
                            end else if (missed_syncs == 2'd1) begin
                                state       <= ST_SEARCH;
                                missed_syncs <= 2'd0;
                                sync_lock_r <= 1'b0;
                            end else begin
                                state        <= ST_PAYLOAD;
                                missed_syncs <= missed_syncs + 1'b1;
                            end
                        end else begin
                            expected_index <= expected_index + 1'b1;
                            if (expected_match)
                                expected_matches <= expected_matches + 1'b1;
                        end
                    end

                    default: begin
                        state       <= ST_SEARCH;
                        sync_lock_r <= 1'b0;
                    end
                endcase
            end
        end
    end

endmodule
