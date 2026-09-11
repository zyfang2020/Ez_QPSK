`timescale 1ns/1ps
// Vector source: check_rx_recovery.py / check_rx_chain.py. Self-checking TB.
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
    reg [1:0] reference_sym[0:32999];
    integer errors[0:32];
    integer ref_file, ref_count, expected_count, idx, symbol_value, lag, best_errors;
    integer locked_checked=0;
    rx_timing_gardner dut (
        .clk(clk), .rst_n(rst_n), .en(1'b1), .clear(1'b0),
        .track_mode(timing_lock), .s_i(s_i), .s_q(s_q), .s_valid(s_valid),
        .m_i(m_i), .m_q(m_q), .m_valid(m_valid), .timing_lock(timing_lock)
    );
    always @(negedge clk) if (m_valid) begin
        $fdisplay(output_file, "%0d %0d %0d %0d %0d %0d", m_i, m_q, timing_lock,
                  dut.interval_reg, dut.ted_mean, dut.mid_power_average);
        if ((^{m_i,m_q,timing_lock}) === 1'bx) $fatal(1,"[FAIL] timing X");
        if(count>=10000) begin
            if(!timing_lock) $fatal(1,"[FAIL] timing lock dropped at %d",count);
            for(lag=-16;lag<=16;lag=lag+1) begin
                if(count+lag<0 || count+lag>=ref_count) $fatal(1,"[FAIL] timing reference bounds");
                if({m_q[17],m_i[17]} !== reference_sym[count+lag]) errors[lag+16]=errors[lag+16]+1;
            end
            locked_checked=locked_checked+1;
        end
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
        ref_file=$fopen("timing_reference.txt","r");
        if(!ref_file)$fatal(1,"[FAIL] timing reference missing; run vector generator");
        parsed=$fscanf(ref_file,"%d %d\n",ref_count,expected_count);
        if(parsed!=2 || ref_count>33000 || ref_count<30000)$fatal(1,"[FAIL] timing reference header");
        for(idx=0;idx<ref_count;idx=idx+1)begin
            parsed=$fscanf(ref_file,"%d\n",symbol_value);
            if(parsed!=1 || symbol_value<0 || symbol_value>3)$fatal(1,"[FAIL] timing reference row");
            reference_sym[idx]=symbol_value;
        end
        $fclose(ref_file);
        for(idx=0;idx<33;idx=idx+1)errors[idx]=0;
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
        if(parsed==1 || !$feof(source_file))$fatal(1,"[FAIL] malformed timing input");
        repeat (30) @(negedge clk);
        $fclose(source_file);
        $fclose(output_file);
        best_errors=locked_checked;
        for(idx=0;idx<33;idx=idx+1)if(errors[idx]<best_errors)best_errors=errors[idx];
        if(best_errors!=0 || locked_checked<20000 || count-expected_count>4 || expected_count-count>4)
            $fatal(1,"[FAIL] timing symbols/count errors=%d checked=%d count=%d expected=%d",best_errors,locked_checked,count,expected_count);
        $display("[PASS] timing fixed-lag symbol comparison, continuous lock, rate and wrap: outputs=%0d checked=%0d",count,locked_checked);
        $finish;
    end
    initial begin #20000000;$fatal(1,"[FAIL] timing timeout");end
endmodule
