// Packetize complete aligned QPSK frames for an external SPI mode-0 receiver.
// Each 288-symbol frame is 72 bytes, sync first and symbol MSB first.
module rx_ber_spi (
    input  wire       clk,
    input  wire       rst_n,
    input  wire       locked,
    input  wire [1:0] symbol,
    input  wire       symbol_valid,
    input  wire       frame_start,
    output reg        ber_data,
    output reg        ber_sck,
    output reg        ber_nss,
    output reg        frame_dropped
);

    localparam [8:0] LAST_SYMBOL = 9'd287;
    // Ten 100 MHz clocks per SPI half-period give 5 MHz SCK.
    localparam [3:0] LAST_HALF_CYCLE = 4'd9;
    localparam [1:0] SPI_IDLE = 2'd0;
    localparam [1:0] SPI_SHIFT = 2'd1;
    localparam [1:0] SPI_HOLD = 2'd2;

    reg [1:0] frame_mem [0:1023];
    reg capture_active;
    reg write_bank;
    reg [8:0] write_pos;
    reg frame_ready;
    reg ready_bank;

    reg [1:0] spi_state;
    reg read_bank;
    reg [8:0] read_pos;
    reg [3:0] half_cycle;
    reg sending_lsb;
    reg symbol_lsb;

    wire write_bank_free = !frame_ready && (spi_state == SPI_IDLE || read_bank != write_bank);
    wire capture_first = locked && symbol_valid && frame_start && write_bank_free;
    wire capture_next  = locked && symbol_valid && !frame_start && capture_active;
    wire capture_last  = capture_next && write_pos == LAST_SYMBOL;
    wire start_spi = spi_state == SPI_IDLE && frame_ready;
    wire [1:0] next_symbol = frame_mem[{spi_state == SPI_IDLE ? ready_bank : read_bank, read_pos}];

    always @(posedge clk) begin
        if (capture_first || capture_next)
            frame_mem[{write_bank, frame_start ? 9'd0 : write_pos}] <= symbol;
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            capture_active <= 1'b0;
            write_bank     <= 1'b0;
            write_pos      <= 9'd0;
            frame_ready    <= 1'b0;
            ready_bank     <= 1'b0;
            frame_dropped  <= 1'b0;
        end else begin
            frame_dropped <= 1'b0;
            if (start_spi)
                frame_ready <= 1'b0;

            if (!locked) begin
                frame_dropped  <= capture_active;
                capture_active <= 1'b0;
            end else if (symbol_valid && frame_start) begin
                frame_dropped  <= capture_active || !write_bank_free;
                capture_active <= write_bank_free;
                write_pos      <= 9'd1;
            end else if (capture_last) begin
                capture_active <= 1'b0;
                frame_ready    <= 1'b1;
                ready_bank     <= write_bank;
                write_bank     <= ~write_bank;
            end else if (capture_next) begin
                write_pos <= write_pos + 1'b1;
            end
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            spi_state   <= SPI_IDLE;
            read_bank   <= 1'b0;
            read_pos    <= 9'd0;
            half_cycle  <= 4'd0;
            sending_lsb <= 1'b0;
            symbol_lsb  <= 1'b0;
            ber_data    <= 1'b0;
            ber_sck     <= 1'b0;
            ber_nss     <= 1'b1;
        end else begin
            case (spi_state)
                SPI_IDLE: if (start_spi) begin
                    spi_state  <= SPI_SHIFT;
                    read_bank  <= ready_bank;
                    read_pos   <= 9'd1;
                    ber_nss    <= 1'b0;
                    ber_data   <= next_symbol[1];
                    symbol_lsb <= next_symbol[0];
                end

                SPI_SHIFT: begin
                    if (half_cycle == LAST_HALF_CYCLE) begin
                        half_cycle <= 4'd0;
                        ber_sck <= ~ber_sck;
                        if (ber_sck) begin
                            if (!sending_lsb) begin
                                ber_data    <= symbol_lsb;
                                sending_lsb <= 1'b1;
                            end else if (read_pos == LAST_SYMBOL + 1'b1) begin
                                spi_state <= SPI_HOLD;
                            end else begin
                                ber_data    <= next_symbol[1];
                                symbol_lsb  <= next_symbol[0];
                                sending_lsb <= 1'b0;
                                read_pos    <= read_pos + 1'b1;
                            end
                        end
                    end else begin
                        half_cycle <= half_cycle + 1'b1;
                    end
                end

                SPI_HOLD: begin
                    ber_nss     <= 1'b1;
                    spi_state   <= SPI_IDLE;
                    read_pos    <= 9'd0;
                    sending_lsb <= 1'b0;
                end

                default: spi_state <= SPI_HOLD;
            endcase
        end
    end
endmodule
