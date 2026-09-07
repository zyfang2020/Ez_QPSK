module rx_qpsk_slicer (
    input  wire                    clk,
    input  wire                    rst_n,
    input  wire                    en,
    input  wire signed [17:0]      s_i,
    input  wire signed [17:0]      s_q,
    input  wire                    s_valid,
    output wire [1:0]              m_sym,
    output wire                    m_valid
);

    reg [1:0] m_sym_r;
    reg       m_valid_r;

    assign m_sym   = m_sym_r;
    assign m_valid = m_valid_r;

    // One registered sample-event latency.  A zero component is deliberately
    // classified as non-negative, as required by the QPSK mapping contract.
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            m_sym_r   <= 2'b00;
            m_valid_r <= 1'b0;
        end else if (!en) begin
            m_sym_r   <= 2'b00;
            m_valid_r <= 1'b0;
        end else begin
            m_valid_r <= s_valid;
            if (s_valid)
                m_sym_r <= {s_q < 0, s_i < 0};
        end
    end

endmodule
