`timescale 1ns/1ps
// tb_i4dq -- A/B: gemm_int4_dequant(新,双缓冲) vs s_int4_dequant_ref(原版停走式)。
//   同一 beat 序列各自独立回放(各有各的握手节奏),输出序列必须逐字节一致;
//   phase A 全油门数周期(证吞吐),phase B 随机断流,phase C 随机背压。
module tb_i4dq;
    localparam AXI_DW = 256;
    localparam NGRP   = 6;          // 6 组 x [1 scale + 32 wt]
    localparam NBEAT  = NGRP*33;
    localparam NOUT   = NGRP*32*4;  // 期望输出拍数

    reg clk=0, rst_n=0;
    always #5 clk=~clk;

    // ---- 激励序列(两个 DUT 共用同一 ROM)----
    reg [AXI_DW-1:0] beat_rom [0:NBEAT-1];
    reg              is_scale_rom [0:NBEAT-1];
    integer gi, bi, k;
    initial begin
        for(gi=0; gi<NGRP; gi=gi+1) begin
            for(k=0;k<AXI_DW/32;k=k+1)
                beat_rom[gi*33][k*32 +: 32] = $random ^ (gi*32'h9E3779B9);
            is_scale_rom[gi*33] = 1'b1;
            for(bi=1; bi<33; bi=bi+1) begin
                for(k=0;k<AXI_DW/32;k=k+1)
                    beat_rom[gi*33+bi][k*32 +: 32] = $random + gi*131 + bi;
                is_scale_rom[gi*33+bi] = 1'b0;
            end
        end
    end

    // ---- 每个 DUT 一套独立驱动/收集 ----
    // DUT: new
    reg  n_vld; reg [AXI_DW-1:0] n_pkt; reg n_iss; wire n_rdy;
    wire n_ovld; reg n_ordy; wire [AXI_DW-1:0] n_opkt;
    gemm_int4_dequant #(.TOUT(16), .AXI_DW(AXI_DW)) u_new
      (.clk(clk),.rst_n(rst_n),.int4_en(1'b1),
       .in_vld(n_vld),.in_rdy(n_rdy),.in_pkt(n_pkt),.in_is_scale(n_iss),
       .out_vld(n_ovld),.out_rdy(n_ordy),.out_pkt(n_opkt));
    // REF: old
    reg  r_vld; reg [AXI_DW-1:0] r_pkt; reg r_iss; wire r_rdy;
    wire r_ovld; reg r_ordy; wire [AXI_DW-1:0] r_opkt;
    s_int4_dequant_ref #(.TOUT(16), .AXI_DW(AXI_DW)) u_ref
      (.clk(clk),.rst_n(rst_n),.int4_en(1'b1),
       .in_vld(r_vld),.in_rdy(r_rdy),.in_pkt(r_pkt),.in_is_scale(r_iss),
       .out_vld(r_ovld),.out_rdy(r_ordy),.out_pkt(r_opkt));

    // 输出收集
    reg [AXI_DW-1:0] n_out [0:NOUT-1]; integer n_cnt=0;
    reg [AXI_DW-1:0] r_out [0:NOUT-1]; integer r_cnt=0;
    always @(posedge clk) if(n_ovld & n_ordy) begin n_out[n_cnt]<=n_opkt; n_cnt<=n_cnt+1; end
    always @(posedge clk) if(r_ovld & r_ordy) begin r_out[r_cnt]<=r_opkt; r_cnt<=r_cnt+1; end

    // 驱动指针
    integer n_ptr=0, r_ptr=0;
    reg [31:0] lfsr_n=32'hACE1, lfsr_r=32'hBEEF;
    integer phase=0;   // 0=全油门 1=随机in 2=随机out
    task tick_drv; begin
        // new 侧
        if(n_ptr<NBEAT) begin
            n_vld = (phase==1) ? lfsr_n[0] : 1'b1;
            n_pkt = beat_rom[n_ptr]; n_iss = is_scale_rom[n_ptr];
        end else n_vld = 0;
        n_ordy = (phase==2) ? lfsr_n[1] : 1'b1;
        // ref 侧
        if(r_ptr<NBEAT) begin
            r_vld = (phase==1) ? lfsr_r[0] : 1'b1;
            r_pkt = beat_rom[r_ptr]; r_iss = is_scale_rom[r_ptr];
        end else r_vld = 0;
        r_ordy = (phase==2) ? lfsr_r[1] : 1'b1;
    end endtask
    always @(posedge clk) begin
        lfsr_n <= {lfsr_n[30:0], lfsr_n[31]^lfsr_n[21]^lfsr_n[1]^lfsr_n[0]};
        lfsr_r <= {lfsr_r[30:0], lfsr_r[31]^lfsr_r[10]^lfsr_r[2]^lfsr_r[1]};
        if(rst_n & n_vld & n_rdy) n_ptr <= n_ptr+1;   // 复位期不推进(否则拍被 reset 黑洞吃掉)
        if(rst_n & r_vld & r_rdy) r_ptr <= r_ptr+1;
    end
    always @(negedge clk) tick_drv;

    integer cyc=0, a_start=0, a_end_n=0, a_end_r=0;
    always @(posedge clk) begin
        cyc<=cyc+1;
        if(phase==0 && n_cnt==NOUT && a_end_n==0) a_end_n=cyc;
        if(phase==0 && r_cnt==NOUT && a_end_r==0) a_end_r=cyc;
    end

    integer errs, i, ph;
    initial begin
        for(ph=0; ph<3; ph=ph+1) begin
            @(negedge clk);                       // rst 只在负沿翻转,避开与 posedge 逻辑的调度竞态
            phase=ph; rst_n=0; n_ptr=0; r_ptr=0; n_cnt=0; r_cnt=0; a_end_n=0; a_end_r=0;
            repeat(4) @(negedge clk); rst_n=1; a_start=cyc;
            // 等两侧都吐完(上限兜底)
            begin: waitdone
                repeat(200000) begin
                    @(posedge clk);
                    if(n_cnt==NOUT && r_cnt==NOUT) disable waitdone;
                end
            end
            if(n_cnt!=NOUT || r_cnt!=NOUT) begin
                $display("PHASE%0d TIMEOUT n=%0d r=%0d exp=%0d  n_ptr=%0d r_ptr=%0d NBEAT=%0d",
                         ph, n_cnt, r_cnt, NOUT, n_ptr, r_ptr, NBEAT);
                $display("  new: emitting=%b emit=%0d wt_next_vld=%b scale_next_vld=%b in_vld=%b in_rdy=%b",
                         u_new.emitting, u_new.emit, u_new.wt_next_vld, u_new.scale_next_vld, n_vld, n_rdy);
                $display("  ref: emitting=%b emit=%0d in_vld=%b in_rdy=%b",
                         u_ref.emitting, u_ref.emit, r_vld, r_rdy);
                $finish;
            end
            errs=0;
            for(i=0;i<NOUT;i=i+1) if(n_out[i]!==r_out[i]) begin
                if(errs<3) $display("PHASE%0d MISMATCH @%0d new=%h ref=%h", ph, i, n_out[i], r_out[i]);
                errs=errs+1;
            end
            if(ph==0)
                $display("PHASE0 fullthrottle: NEW %0d cyc (%0d beats -> %0.3f cyc/beat)  REF %0d cyc (%0.3f)",
                         a_end_n-a_start, NOUT, (a_end_n-a_start)*1.0/NOUT,
                         a_end_r-a_start, (a_end_r-a_start)*1.0/NOUT);
            $display("PHASE%0d %s (errs=%0d)", ph, errs==0 ? "BYTE-EXACT-OK" : "FAIL", errs);
            if(errs!=0) $finish;
        end
        $display("ALL PASS");
        $finish;
    end
endmodule
