`timescale 1ns/1ps
// 复刻 gemm_buf 里的接线:两块 bank 同拍读出 -> 解交织 -> 两个解码器 -> 按 addr[0] 选
// 目的:验证【集成后的顺序】是对的(解交织→解码→选),而不是只验模块本身。
module tb_bufilv;
  parameter W=256;
  reg  [W-1:0] wtb0, wtb1;      // 两块 bank 同拍读出
  reg          sel;             // = addr[0] 打拍后
  reg          rad_on=1;

  wire [2*W-1:0] phys_row = {wtb1, wtb0};
  wire [W-1:0] cw_a, cw_b, fix_a, fix_b;
  wire ad,ac,au,bd,bc,bu;
  common_misc_wt_ecc_ilv #(.W(W), .ILV_ON(1)) u_ilv (.phys_i(phys_row), .phys_o(),
      .cw_a_o(cw_a), .cw_b_o(cw_b), .cw_a_i({W{1'b0}}), .cw_b_i({W{1'b0}}));
  common_misc_wt_ecc_fp16_dec u_a (.word_i(cw_a),.rad_on_i(rad_on),.wt_o(fix_a),
      .err_detected_o(ad),.err_corrected_o(ac),.err_uncorrectable_o(au));
  common_misc_wt_ecc_fp16_dec u_b (.word_i(cw_b),.rad_on_i(rad_on),.wt_o(fix_b),
      .err_detected_o(bd),.err_corrected_o(bc),.err_uncorrectable_o(bu));
  wire [W-1:0] out = sel ? fix_b : fix_a;

  parameter NV=300;
  reg [W-1:0] cwa [0:NV-1];
  reg [W-1:0] cwb [0:NV-1];
  integer t,j,fp,seed,clean_bad,corr,det,sil;

  function dat_eq(input [W-1:0] x, input [W-1:0] y);
    integer q; begin dat_eq=1'b1;
      for(q=0;q<16;q=q+1) if (x[q*16+15 -: 14] !== y[q*16+15 -: 14]) dat_eq=1'b0;
    end
  endfunction

  // 按交织布局把一对码字摆进两块 bank:phys[2i]=a[i], phys[2i+1]=b[i]
  task place(input [W-1:0] a, input [W-1:0] b);
    integer k; begin
      // 交织布局:物理行 phys[2i]=a[i], phys[2i+1]=b[i];低半段进 bank0,高半段进 bank1
      for(k=0;k<W;k=k+1) begin
        phys_tmp[2*k]   = a[k];
        phys_tmp[2*k+1] = b[k];
      end
      wtb0 = phys_tmp[W-1:0];
      wtb1 = phys_tmp[2*W-1:W];
    end
  endtask
  reg [2*W-1:0] phys_tmp;

  initial begin
    $readmemh("cw_a.hex", cwa); $readmemh("cw_b.hex", cwb);
    seed=13; clean_bad=0; corr=0; det=0; sil=0;

    // 1) 干净数据:两个 sel 都要能原样取回对应的码字
    for(t=0;t<NV;t=t+1) begin
      place(cwa[t], cwb[t]);
      sel=0; #1; if(!dat_eq(out,cwa[t]) || ad||bd) clean_bad=clean_bad+1;
      sel=1; #1; if(!dat_eq(out,cwb[t]) || ad||bd) clean_bad=clean_bad+1;
    end

    // 2) 物理相邻双错:两个码字各挨一位 -> 都应被纠回
    for(t=0;t<NV;t=t+1) begin
      place(cwa[t], cwb[t]);
      fp = {$random(seed)} % (2*W-1);
      phys_tmp[fp]=~phys_tmp[fp]; phys_tmp[fp+1]=~phys_tmp[fp+1];
      wtb0 = phys_tmp[W-1:0]; wtb1 = phys_tmp[2*W-1:W];
      sel=0; #1;
      if (dat_eq(out,cwa[t])) begin
        sel=1; #1;
        if (dat_eq(out,cwb[t])) corr=corr+1;
        else if (bd) det=det+1; else sil=sil+1;
      end else if (ad) det=det+1; else sil=sil+1;
    end
    $display("干净数据回环失败: %0d (应为 0)", clean_bad);
    $display("MBU %0d 例: 两个码字都纠回 %0d (%.1f%%)  仅检出 %0d  静默 %0d",
             NV, corr, corr*100.0/NV, det, sil);
    $display((clean_bad==0 && sil==0 && corr==NV) ? "TB_OK" : "TB_FAIL");
    $finish;
  end
endmodule
