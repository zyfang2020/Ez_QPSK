`timescale 1ns/1ps
// ADC waveform is independently TX-RRC shaped and quantized by check_rx_chain.py.
// Public output ports only; no calibration against DUT internal state.
module tb_qpsk_rx_demod_end2end;
    reg clk=0;always #5 clk=~clk;
    reg rst_n=0,en=1,s_valid=0;
    reg [9:0] s_adc=512;
    wire [1:0] m_sym;wire m_valid,m_lock,m_sync;
    qpsk_rx_demod dut(.clk(clk),.rst_n(rst_n),.en(en),.s_adc(s_adc),.s_valid(s_valid),
        .cfg_phase_inc(32'h11eb851f),.m_sym(m_sym),.m_valid(m_valid),.m_lock(m_lock),.m_sync(m_sync));
    integer fd,p,n,total,adc,stage,required,checked=0,payload_index=0;
    integer phase_checked=0,previous_stage=-1,stage_cycles=0,frames=0;
    integer cycle=0,last_payload_cycle=0,unconfirmed_blocks=0;
    reg [6:0] prbs=7'h5d;
    reg aligned=0,scoring=0,old_sync=0;
    // stage=0: no signal; stage=1: acquisition allowed; stage=2: strict tracking.
    // Each reacquisition gets a fresh stage=1 and must reach stage=2.
    always @(posedge clk)begin
        #1;
        cycle=cycle+1;
        if(rst_n && en)begin
            if((^{m_valid,m_lock,m_sync})===1'bx)$fatal(1,"[FAIL] end2end X flags");
            if(stage!=previous_stage)begin
                if(previous_stage==2 && phase_checked<required)
                    $fatal(1,"[FAIL] insufficient locked payload %d/%d",phase_checked,required);
                previous_stage=stage;stage_cycles=0;
                if(stage==0)begin aligned=0;scoring=0;end
                if(stage==2)begin phase_checked=0;scoring=0;end
            end
            stage_cycles=stage_cycles+1;
            if(stage==0 && stage_cycles>100000 && m_lock)$fatal(1,"[FAIL] lock persists without signal");
            if(stage==2 && !m_lock)$fatal(1,"[FAIL] end2end lock missing/dropped sample=%d",n);
            // Acquisition may lose/reacquire sync; discard its old reference.
            // Strict-stage lock loss has already failed immediately above.
            if(!m_lock)begin aligned=0;scoring=0;end
            if(m_sync && old_sync)$fatal(1,"[FAIL] sync wider than one clock");
            old_sync=m_sync;
            if(m_sync)begin
                if(scoring && payload_index!=256)$fatal(1,"[FAIL] payload frame length=%d",payload_index);
                payload_index=0;prbs=7'h5d;aligned=1;
                scoring=(stage==2);frames=frames+1;
            end
            if(m_valid)begin
                if(!m_lock || m_sync)$fatal(1,"[FAIL] payload lock/sync gating");
                if(aligned)begin
                    // A first missed sync confirmation legally retains lock
                    // and emits another 256-symbol payload WITHOUT m_sync.
                    // Its PRBS seed still restarts. Do not mistake it for an
                    // overlength frame. The 32-symbol quiet interval must be
                    // present: these vectors use ~50 ADC clocks/symbol, so
                    // 1500 clocks is a conservative lower bound on the gap.
                    if(payload_index==256)begin
                        if(scoring && cycle-last_payload_cycle<1500)
                            $fatal(1,"[FAIL] payload exceeds 256 without sync interval");
                        payload_index=0;prbs=7'h5d;
                        unconfirmed_blocks=unconfirmed_blocks+1;
                    end
                    if(scoring)begin
                        if(m_sym!==prbs[1:0])$fatal(1,"[FAIL] payload sample=%d index=%d got=%d expected=%d",n,payload_index,m_sym,prbs[1:0]);
                        phase_checked=phase_checked+1;checked=checked+1;
                    end
                    payload_index=payload_index+1;prbs={prbs[5:0],prbs[6]^prbs[5]};
                end
                last_payload_cycle=cycle;
            end
        end
    end
    initial begin
        fd=$fopen("end2end_input.txt","r");if(!fd)$fatal(1,"[FAIL] end2end vectors missing");
        p=$fscanf(fd,"%d %d\n",total,required);
        if(p!=2 || total<1 || required<10000)$fatal(1,"[FAIL] end2end header");
        stage=0;
        repeat(15)@(negedge clk);rst_n=1;
        for(n=0;n<total;n=n+1)begin
            @(negedge clk);p=$fscanf(fd,"%d %d\n",adc,stage);
            if(p!=2 || adc<0 || adc>1023 || stage<0 || stage>2)$fatal(1,"[FAIL] malformed ADC vector %d",n);
            s_adc=adc;s_valid=1;
            if(n%200000==0)$display("[PROGRESS] ADC=%d/%d stage=%d payload=%d lock=%b",n,total,stage,checked,m_lock);
        end
        @(negedge clk);s_valid=0;$fclose(fd);
        repeat(100)@(negedge clk);
        if(stage!=2 || phase_checked<required || frames<40)$fatal(1,"[FAIL] end2end insufficient coverage checked=%d frames=%d",phase_checked,frames);
        @(negedge clk);en=0;repeat(3)@(negedge clk);
        if(m_valid || m_lock || m_sync)$fatal(1,"[FAIL] end2end disable");
        $display("[PASS] end2end zero payload errors: checked=%d syncs=%d unconfirmed_blocks=%d",checked,frames,unconfirmed_blocks);$finish;
    end
    initial begin #150000000;$fatal(1,"[FAIL] end2end timeout");end
endmodule
