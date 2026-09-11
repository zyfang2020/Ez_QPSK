`timescale 1ns/1ps
module tb_rx_sync_resolver;
    reg clk=0; always #5 clk=~clk;
    reg rst_n=0,en=1,clear=0,s_valid=0;
    reg [1:0] s_sym=0;
    wire [1:0] m_sym; wire m_valid,m_sync,sync_lock;
    localparam [63:0] SYNC=64'h3897ddca927a314c;
    integer rot,k,offset,checks=0;
    reg [6:0] prbs;
    reg [1:0] sym;
    rx_sync_resolver dut(.clk(clk),.rst_n(rst_n),.en(en),.clear(clear),
        .s_sym(s_sym),.s_valid(s_valid),.m_sym(m_sym),.m_valid(m_valid),.m_sync(m_sync),.sync_lock(sync_lock));
    // Transmit rotation derived geometrically: (I,Q)->(-Q,I).
    function [1:0] rotate;
        input [1:0] x;input integer r;
        integer i,q,t,j;
        begin
            i=x[0]?-1:1;q=x[1]?-1:1;
            for(j=0;j<r;j=j+1)begin t=i;i=-q;q=t;end
            rotate={q<0,i<0};
        end
    endfunction
    task step;
        input [1:0] value;input integer payload,sync,locked;
        begin
            @(negedge clk);s_valid=1;s_sym=rotate(value,rot);
            @(posedge clk);#1;
            if(m_valid!==payload[0] || m_sync!==sync[0] || sync_lock!==locked[0])
                $fatal(1,"[FAIL] sync flags rot=%d value=%d actual=%b%b%b expected=%d%d%d",rot,value,m_valid,m_sync,sync_lock,payload,sync,locked);
            if(payload && m_sym!==value)$fatal(1,"[FAIL] rotated payload");
            checks=checks+1;
            @(negedge clk);s_valid=0;
            repeat(2)begin @(posedge clk);#1;if(m_valid || m_sync)$fatal(1,"[FAIL] sync bubble");end
        end
    endtask
    task syncword;
        input integer errors,was_locked,will_lock;
        integer j;
        reg [1:0] v;
        begin
            for(j=0;j<32;j=j+1)begin
                v=SYNC[63-2*j -:2];if(j<errors)v=v^2'b01;
                step(v,0,(j==31 && will_lock && errors<=((was_locked)?4:2)),(j==31)?will_lock:was_locked);
            end
        end
    endtask
    task payload;
        integer j;
        begin
            prbs=7'h5d;
            for(j=0;j<256;j=j+1)begin
                step(prbs[1:0],1,0,1);prbs={prbs[5:0],prbs[6]^prbs[5]};
            end
        end
    endtask
    task reset_search;
        begin
            @(negedge clk);clear=1;s_valid=0;
            @(posedge clk);#1;if(m_valid || m_sync || sync_lock)$fatal(1,"[FAIL] clear");
            @(negedge clk);clear=0;
        end
    endtask
    initial begin
        repeat(5)@(negedge clk);rst_n=1;
        for(rot=0;rot<4;rot=rot+1)begin
            for(offset=0;offset<32;offset=offset+1)begin
                reset_search;
                for(k=0;k<offset;k=k+1)step(0,0,0,0);
                syncword(0,0,1);payload;
            end
            reset_search;syncword(3,0,0); // 29/32 must not capture
            reset_search;syncword(2,0,1);payload; // 30/32 capture
            syncword(4,1,1);payload; // 28/32 tracking
            syncword(5,1,1);payload; // first miss retains lock
            syncword(5,1,0); // second miss drops lock
            syncword(0,0,1);payload;
            @(negedge clk);en=0;
            @(posedge clk);#1;if(m_valid || m_sync || sync_lock)$fatal(1,"[FAIL] disable");
            @(negedge clk);en=1;
        end
        $display("[PASS] sync four quadrants, 32 starts, thresholds, payload, two misses, reacquisition; checks=%d",checks);$finish;
    end
    initial begin #3000000;$fatal(1,"[FAIL] sync timeout");end
endmodule
