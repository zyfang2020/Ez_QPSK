`timescale 1ns/1ps
module tb_rx_agc;
    reg clk = 0;
    always #5 clk = ~clk;
    reg rst_n = 0, s_valid = 0;
    reg signed [19:0] s_i = 0, s_q = 0;
    wire signed [17:0] m_i, m_q;
    wire m_valid, present;
    integer k;
    rx_agc dut (.clk(clk), .rst_n(rst_n), .en(1'b1),
        .s_i(s_i), .s_q(s_q), .s_valid(s_valid),
        .m_i(m_i), .m_q(m_q), .m_valid(m_valid), .signal_present(present));
    task samples;
        input integer amplitude, length;
        begin
            for (k=0; k<length; k=k+1) begin
                @(negedge clk);
                s_i = (k % 2) ? amplitude : -amplitude;
                s_q = (k % 3) ? amplitude : -amplitude;
                s_valid = 1;
                @(negedge clk); s_valid = 0;
                repeat(8) @(negedge clk);
            end
        end
    endtask
    initial begin
        repeat(10) @(negedge clk); rst_n = 1;
        samples(4, 5000);
        if(present || dut.gain_shift != 0) $fatal(1,"[FAIL] noise acquired");
        samples(80, 10000);
        if(!present || dut.gain_shift != 6) $fatal(1,"[FAIL] low signal not acquired");
        samples(200, 10000);
        if(!present || dut.gain_shift != 6 || m_i == 0) $fatal(1,"[FAIL] 200 signal not amplified");
        samples(4, 15000);
        if(present || dut.gain_shift != 0) $fatal(1,"[FAIL] noise keeps AGC alive");
        $display("[PASS] AGC noise rejection, signal acquisition, gain and release");
        $finish;
    end
endmodule
