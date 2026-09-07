`timescale 1ns/1ps
// Vector source and symbol scoreboard: Tool/python/check_rx_recovery.py.
module tb_rx_timing_gardner;
    reg clk = 0;
    always #5 clk = ~clk;
    reg rst_n = 0;
    reg signed [17:0] s_i = 0, s_q = 0;
    reg s_valid = 0;
    wire signed [17:0] m_i, m_q;
    wire m_valid, timing_lock;
    integer source_file, output_file, parsed, i_value, q_value, count = 0;
    reg [31:0] old_event_time;
    rx_timing_gardner dut (
        .clk(clk), .rst_n(rst_n), .en(1'b1), .clear(1'b0),
        .track_mode(timing_lock), .s_i(s_i), .s_q(s_q), .s_valid(s_valid),
        .m_i(m_i), .m_q(m_q), .m_valid(m_valid), .timing_lock(timing_lock)
    );
    always @(negedge clk) if (m_valid) begin
        $fdisplay(output_file, "%0d %0d %0d %0d %0d %0d", m_i, m_q, timing_lock,
                  dut.interval_reg, dut.ted_mean, dut.mid_power_average);
        count = count + 1;
    end
    // Detect a scheduling discontinuity, including at the Q16.16 wrap.
    always @(posedge clk) if (rst_n && s_valid && dut.history_count >= 4
                             && dut.event_time_delta > 0) begin
        old_event_time = dut.next_event_time;
        #1;
        if ((dut.next_event_time - old_event_time) > 32'd262144)
            $fatal(1, "[FAIL] timing timestamp jumped more than four samples");
    end
    initial begin
        source_file = $fopen("timing_input.txt", "r");
        output_file = $fopen("timing_output.txt", "w");
        if (!source_file || !output_file) $fatal(1, "[FAIL] vector file open");
        repeat (10) @(negedge clk);
        rst_n = 1;
        parsed = $fscanf(source_file, "%d %d\n", i_value, q_value);
        while (parsed == 2) begin
            @(negedge clk);
            s_i = i_value; s_q = q_value; s_valid = 1;
            @(negedge clk); s_valid = 0;
            repeat (8) @(negedge clk);
            parsed = $fscanf(source_file, "%d %d\n", i_value, q_value);
        end
        repeat (30) @(negedge clk);
        $fclose(output_file);
        $display("[DONE] timing outputs=%0d; external scoreboard checks symbols and lock", count);
        $finish;
    end
endmodule
