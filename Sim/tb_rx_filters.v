`timescale 1ns/1ps
// Independent integer convolution vectors from check_rx_chain.py, actual IPs.
module tb_rx_filters;
    reg clk=0;always #5 clk=~clk;
    reg rst_n=0,en=1,dv=0,rv=0,restart_phase=0;
    reg signed [17:0] di=0,dq=0;
    reg signed [19:0] ri=0,rq=0;
    wire signed [19:0] doi,doq,roi,roq;
    wire dov,rov;
    rx_decim_fir decim(.clk(clk),.rst_n(rst_n),.en(en),.s_i(di),.s_q(dq),.s_valid(dv),.m_i(doi),.m_q(doq),.m_valid(dov));
    rx_rrc_filter rrc(.clk(clk),.rst_n(rst_n),.en(en),.s_i(ri),.s_q(rq),.s_valid(rv),.m_i(roi),.m_q(roq),.m_valid(rov));
    integer dei[0:4095],deq[0:4095],rei[0:4095],req[0:4095];
    integer rd=0,rr=0,nd,nr,n,fd,p,a,b,c,d,gap,dsent=0,rsent=0;
    integer rcycle[0:4095],cycle=0;
    integer dcycle[0:4095],raw_count=0,masked_count=0,raw_delay;
    integer rraw_count=0,rmasked_count=0;
    integer restart_dsent=0,restart_rsent=0,restart_dout=0,restart_rout=0;
    always @(posedge clk)begin
        cycle=cycle+1;
        if(rst_n)begin
            if(en && dv && !restart_phase)begin
                if(dsent%10==9)dcycle[dsent/10]=cycle;
                dsent=dsent+1;
            end
            if(en && rv && !restart_phase)begin rcycle[rsent]=cycle;rsent=rsent+1;end
            if(en && dv && restart_phase)restart_dsent=restart_dsent+1;
            if(en && rv && restart_phase)restart_rsent=restart_rsent+1;
            #1;
            if(!restart_phase)begin
                // IP valid is observed separately because warm-up outputs are
                // intentionally hidden until retained history is overwritten.
                if(decim.i_m_axis_data_tvalid)begin
                    if(raw_count>=nd)$fatal(1,"[FAIL] extra decim IP output");
                    raw_delay=cycle-dcycle[raw_count];
                    if(raw_count==0 || !dov)
                        $display("[DIAG] decim IP output=%d cycle_delta_from_10th_input=%d wrapper_valid=%b delayed_valid=%b clean=%b",raw_count,raw_delay,dov,decim.valid_pipe[13],decim.clean_pipe[13]);
                    if(dov)begin
                        if(doi!==dei[raw_count][19:0] || doq!==deq[raw_count][19:0])
                            $fatal(1,"[FAIL] decim convolution n=%d actual=%d,%d expected=%d,%d",raw_count,doi,doq,dei[raw_count],deq[raw_count]);
                        rd=rd+1;
                    end else masked_count=masked_count+1;
                    raw_count=raw_count+1;
                end
                if(rrc.i_m_axis_data_tvalid)begin
                    if(rraw_count>=nr)$fatal(1,"[FAIL] extra RRC IP output");
                    if(rov)begin
                        if(roi!==rei[rraw_count][19:0] || roq!==req[rraw_count][19:0] || cycle-rcycle[rraw_count]!=18)
                            $fatal(1,"[FAIL] RRC convolution/latency n=%d actual=%d,%d expected=%d,%d",rraw_count,roi,roq,rei[rraw_count],req[rraw_count]);
                        rr=rr+1;
                    end else rmasked_count=rmasked_count+1;
                    rraw_count=rraw_count+1;
                end
            end else begin
                if(!en && (dov || rov))$fatal(1,"[FAIL] FIR valid while disabled");
                if(dov)begin
                    if(restart_dsent<93 || doi!==20'sd0 || doq!==20'sd0)
                        $fatal(1,"[FAIL] decim restart history/zero output accepted=%d data=%d,%d",restart_dsent,doi,doq);
                    restart_dout=restart_dout+1;
                end
                if(rov)begin
                    if(restart_rsent<41 || roi!==20'sd0 || roq!==20'sd0)
                        $fatal(1,"[FAIL] RRC restart history/zero output accepted=%d data=%d,%d",restart_rsent,roi,roq);
                    restart_rout=restart_rout+1;
                end
            end
        end
    end
    initial begin
        fd=$fopen("decim_expected.txt","r");if(!fd)$fatal(1,"[FAIL] decim vectors missing");
        p=$fscanf(fd,"%d\n",nd);if(p!=1 || nd<1 || nd>4096)$fatal(1,"[FAIL] decim length");
        for(n=0;n<nd;n=n+1)begin p=$fscanf(fd,"%d %d\n",dei[n],deq[n]);if(p!=2)$fatal(1,"[FAIL] decim expected");end
        $fclose(fd);
        fd=$fopen("rrc_vectors.txt","r");if(!fd)$fatal(1,"[FAIL] RRC vectors missing");
        nr=0;
        while(!$feof(fd))begin
            p=$fscanf(fd,"%d %d %d %d %d\n",a,b,c,d,gap);
            if(p!=5 || nr>=4096)$fatal(1,"[FAIL] malformed RRC");
            rei[nr]=c;req[nr]=d;nr=nr+1;
        end
        $fclose(fd);
        repeat(15)@(negedge clk);rst_n=1;
        fd=$fopen("decim_input.txt","r");if(!fd)$fatal(1,"[FAIL] decim input missing");
        while(!$feof(fd))begin
            p=$fscanf(fd,"%d %d\n",a,b);if(p!=2)$fatal(1,"[FAIL] malformed decim");
            @(negedge clk);di=a;dq=b;dv=1;
        end
        @(negedge clk);dv=0;$fclose(fd);repeat(100)@(negedge clk);
        fd=$fopen("rrc_vectors.txt","r");
        for(n=0;n<nr;n=n+1)begin
            p=$fscanf(fd,"%d %d %d %d %d\n",a,b,c,d,gap);
            @(negedge clk);ri=a;rq=b;rv=1;
            @(negedge clk);rv=0;repeat(gap-1)@(negedge clk);
        end
        $fclose(fd);repeat(100)@(negedge clk);
        $display("[DIAG] decim accepted=%d IP_outputs=%d wrapper_outputs=%d warmup_masked=%d",dsent,raw_count,rd,masked_count);
        $display("[DIAG] RRC accepted=%d IP_outputs=%d wrapper_outputs=%d warmup_masked=%d",rsent,rraw_count,rr,rmasked_count);
        if(raw_count!=nd || raw_count!=dsent/10 || rd+masked_count!=nd || masked_count!=9 ||
           rraw_count!=nr || rraw_count!=rsent || rr+rmasked_count!=nr || rmasked_count!=40)
            $fatal(1,"[FAIL] filter count/drain decim=%d+%d/%d RRC=%d+%d/%d",rd,masked_count,nd,rr,rmasked_count,nr);

        // Runtime disable/re-enable must not expose retained IP history.  Zero
        // inputs make any leaked old random sample immediately visible.
        restart_phase=1;dv=0;rv=0;en=0;
        repeat(7)@(negedge clk);
        en=1;
        // Decim can accept every clock.  RRC is specified for the 10 MHz
        // event stream, so keep ten 100 MHz clocks between its valid inputs.
        for(n=0;n<520;n=n+1)begin
            @(negedge clk);di=0;dq=0;ri=0;rq=0;
            dv=(n<120);rv=(n%10==0);
        end
        @(negedge clk);dv=0;rv=0;repeat(100)@(negedge clk);
        if(restart_dout<1 || restart_rout<1)
            $fatal(1,"[FAIL] FIR restart did not resume decim=%d RRC=%d",restart_dout,restart_rout);
        $display("[PASS] filters convolution, AXIS latency/drain and resetless-IP restart history guard");$finish;
    end
    initial begin #2000000;$fatal(1,"[FAIL] filters timeout");end
endmodule
