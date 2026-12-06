`timescale 1ns/1ps

module tb_rx_ber_spi;
    localparam [63:0] SYNC_WORD = 64'h3897_DDCA_927A_314C;
    localparam [575:0] CORRUPTED_SYNC = {64'h5550_0000_0000_0000, 512'd0};

    reg clk = 0;
    always #5 clk = ~clk;

    reg rst_n = 0;
    reg clear = 0;
    reg [1:0] symbol = 0;
    reg symbol_valid = 0;
    wire sync_lock;
    wire sync_match;
    wire [1:0] frame_sym;
    wire frame_valid;
    wire frame_start;
    wire ber_data, ber_sck, ber_nss, frame_dropped;
    reg [575:0] reference_frame;
    reg [575:0] captured;
    integer bit_count = 0;
    integer frame_count = 0;
    integer sync_count = 0;
    integer drop_count = 0;
    time previous_rise;

    rx_sync_resolver resolver (
        .clk(clk), .rst_n(rst_n), .en(1'b1), .clear(clear),
        .s_sym(symbol), .s_valid(symbol_valid), .m_sync(sync_match),
        .sync_lock(sync_lock), .frame_sym(frame_sym), .frame_valid(frame_valid),
        .frame_start(frame_start)
    );

    rx_ber_spi dut (
        .clk(clk), .rst_n(rst_n), .locked(sync_lock && !clear),
        .symbol(frame_sym), .symbol_valid(frame_valid), .frame_start(frame_start),
        .ber_data(ber_data), .ber_sck(ber_sck), .ber_nss(ber_nss),
        .frame_dropped(frame_dropped)
    );

    // Simulate a 90-degree ambiguity and alternating 48/52 clock symbol intervals.
    task send_symbols;
        input [575:0] bits;
        input integer count;
        integer i;
        reg [1:0] next_symbol;
        begin
            for (i = 0; i < count; i = i+1) begin
                @(negedge clk);
                next_symbol = bits[575 - i*2 -: 2];
                symbol = {next_symbol[0], ~next_symbol[1]};
                symbol_valid = 1;
                @(negedge clk);
                symbol_valid = 0;
                repeat (i % 2 == 0 ? 46 : 50) @(negedge clk);
            end
        end
    endtask

    always @(posedge clk) begin
        if (sync_match) sync_count = sync_count + 1;
        if (frame_dropped) drop_count = drop_count + 1;
    end

    always @(negedge ber_nss) begin
        captured = 0;
        bit_count = 0;
        if (ber_sck !== 0) $fatal(1, "SPI clock was not idle before a frame");
    end

    always @(posedge ber_sck) begin
        if (ber_nss !== 0) $fatal(1, "SPI clock outside a frame");
        if (bit_count > 0 && $time - previous_rise != 200)
            $fatal(1, "SPI period is not 200 ns");
        previous_rise = $time;
        captured = {captured[574:0], ber_data};
        bit_count = bit_count + 1;
    end

    always @(posedge ber_nss) if (rst_n) begin
        if (bit_count != 576 || ber_sck !== 0)
            $fatal(1, "Invalid SPI frame length or idle polarity: %0d bits", bit_count);
        case (frame_count)
            0: if (captured !== (reference_frame ^ CORRUPTED_SYNC))
                   $fatal(1, "Corrupted sync decisions were not preserved");
            1: if (captured !== (reference_frame ^ 576'h20))
                   $fatal(1, "Payload corruption or frame order is incorrect");
            2: if (captured !== reference_frame)
                   $fatal(1, "First complete frame after reacquisition is incorrect");
            default: $fatal(1, "An acquisition or interrupted frame was exported");
        endcase
        frame_count = frame_count + 1;
    end

    initial begin : stimulus
        integer i;
        reg [6:0] lfsr;
        reference_frame[575:512] = SYNC_WORD;
        lfsr = 7'h5D;
        for (i = 0; i < 256; i = i+1) begin
            reference_frame[511 - 2*i -: 2] = lfsr[1:0];
            lfsr = {lfsr[5:0], lfsr[6] ^ lfsr[5]};
        end

        repeat (5) @(negedge clk);
        rst_n = 1;
        send_symbols(reference_frame, 288);
        if (sync_count != 1) $fatal(1, "Initial sync did not lock");
        send_symbols(reference_frame ^ CORRUPTED_SYNC, 288);
        if (sync_count != 1) $fatal(1, "Corrupted sync did not exercise the failed-threshold case");
        send_symbols(reference_frame ^ 576'h20, 288);
        send_symbols(reference_frame, 120);
        @(negedge clk);
        clear = 1;
        repeat (3) @(negedge clk);
        clear = 0;
        send_symbols(reference_frame, 288);
        send_symbols(reference_frame, 288);
        repeat (12000) @(negedge clk);

        if (frame_count != 3 || drop_count != 1)
            $fatal(1, "Expected three exported frames and one interrupted frame, got %0d and %0d",
                   frame_count, drop_count);
        $display("PASS: 576-bit SPI frames, corrupted sync, payload BER, and reacquisition");
        $finish;
    end

    initial begin
        #1500000;
        $fatal(1, "Timeout waiting for SPI frames");
    end
endmodule
