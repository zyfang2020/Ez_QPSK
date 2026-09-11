`timescale 1ns/1ps
module tb_rx_carrier_recovery;
    reg clk=0;always #5 clk=~clk;
    reg rst_n=0,en=1,clear=0,s_valid=0,track_mode=0;
    reg signed [17:0] s_i=0,s_q=0;
    wire signed [17:0] m_i,m_q;wire m_valid,locked;
    rx_carrier_recovery dut(.clk(clk),.rst_n(rst_n),.en(en),.clear(clear),.track_mode(track_mode),
        .s_i(s_i),.s_q(s_q),.s_valid(s_valid),.m_i(m_i),.m_q(m_q),.m_valid(m_valid),.carrier_lock(locked));
    integer cfo=0,phase_deg=0,drift=0,handoff_delay=0,fd,parsed,n,got=0,sent=0,rotation=-1,r,checked=0,phase_bad=0;
    integer lock_age=0;
    reg handoff_seen=0;
    reg [1:0] expected[0:31999];reg [6:0] prbs=7'h5d;reg [1:0] raw;
    real phase,xi,xq,freq;
    reg previous_lock=0;
    function [1:0] correct;
        input [1:0] x;input integer r;
        begin case(r)
            0:correct=x;1:correct={~x[0],x[1]};2:correct=~x;3:correct={x[0],~x[1]};
            default:correct=2'bxx;
        endcase end
    endfunction
    always @(posedge clk)begin
        #1;
        if(!locked)begin
            track_mode=0;
            lock_age=0;
        end else if(!track_mode)begin
            if(lock_age>=handoff_delay)track_mode=1;
            else lock_age=lock_age+1;
        end
        if(dut.effective_track_mode)handoff_seen=1;
        if(locked!=previous_lock)begin
            $display("[DIAG] carrier lock=%b output=%d NCO_Hz=%f freq_metric=%d phase_metric=%d magnitude_metric=%d",locked,got,$itor($signed(dut.frequency_word))*2000000.0/4294967296.0,dut.freq_error_average,dut.phase_error_average,dut.magnitude_average);
            previous_lock=locked;
        end
        if(m_valid)begin
            if(got>=sent || (^{m_i,m_q})===1'bx)$fatal(1,"[FAIL] carrier unexpected/X output");
            if(got>=10000)begin
                if(got==10000)
                    $display("[DIAG] carrier scoring begins CFO=%d NCO_Hz=%f I=%d Q=%d freq_metric=%d phase_metric=%d magnitude_metric=%d",cfo,$itor($signed(dut.frequency_word))*2000000.0/4294967296.0,m_i,m_q,dut.freq_error_average,dut.phase_error_average,dut.magnitude_average);
                if(!locked)$fatal(1,"[FAIL] carrier unlocked CFO=%d n=%d",cfo,got);
                raw={m_q[17],m_i[17]};
                if(rotation<0)for(r=0;r<4;r=r+1)if(correct(raw,r)==expected[got])rotation=r;
                if(correct(raw,rotation)!==expected[got])
                    $fatal(1,"[FAIL] carrier symbol/slip CFO=%d n=%d I=%d Q=%d corrected=%d expected=%d phase_bad=%d",cfo,got,m_i,m_q,correct(raw,rotation),expected[got],phase_bad);
                // After removing the fixed quadrant, constellation must be near diagonals.
                if((m_i> -6000 && m_i<6000) || (m_q> -6000 && m_q<6000))
                    phase_bad=phase_bad+1;
                checked=checked+1;
            end
            got=got+1;
        end
    end
    initial begin
        fd=$fopen("carrier_config.txt","r");
        if(!fd)$fatal(1,"[FAIL] missing carrier_config.txt");
        parsed=$fscanf(fd,"%d %d %d %d\n",cfo,phase_deg,drift,handoff_delay);$fclose(fd);
        if(parsed!=4 || handoff_delay<0)$fatal(1,"[FAIL] malformed carrier configuration");
        phase=phase_deg*6.283185307179586/360;
        repeat(15)@(negedge clk);rst_n=1;
        for(n=0;n<31000;n=n+1)begin
            @(negedge clk);s_valid=1;expected[n]=prbs[1:0];sent=sent+1;
            xi=prbs[0]?-12000:12000;xq=prbs[1]?-12000:12000;
            s_i=$rtoi(xi*$cos(phase)-xq*$sin(phase));s_q=$rtoi(xi*$sin(phase)+xq*$cos(phase));
            prbs={prbs[5:0],prbs[6]^prbs[5]};
            freq=cfo+((n>15000)?drift*(n-15000)/16000.0:0);
            phase=phase+6.283185307179586*freq/2000000;
            @(negedge clk);s_valid=0;repeat(48)@(negedge clk);
        end
        repeat(30)@(negedge clk);
        if(got!=sent || checked<20000 || !handoff_seen)$fatal(1,"[FAIL] carrier count/drain/handoff");
        // min(abs(I),abs(Q)) >= 6000 for ideal components +/-12000 limits
        // residual phase to about 24 degrees. Keep symbol errors fail-fast;
        // defer this extra margin check so it cannot hide later cycle slips.
        if(phase_bad!=0)$fatal(1,"[FAIL] carrier residual phase margin: CFO=%d violations=%d/%d",cfo,phase_bad,checked);
        @(negedge clk);clear=1;@(posedge clk);#1;
        if(locked || m_valid)$fatal(1,"[FAIL] carrier clear");
        $display("[PASS] carrier CFO=%d phase=%d drift=%d handoff_delay=%d: %d symbols, fixed quadrant, continuous lock",cfo,phase_deg,drift,handoff_delay,checked);$finish;
    end
    initial begin #17000000;$fatal(1,"[FAIL] carrier timeout");end
endmodule
