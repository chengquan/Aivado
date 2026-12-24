`timescale 1ns/1ps
// 全 RTL 路径:物理行 -> 交织拆分 -> 两个 SECDED 解码器 -> 检查
// 交织是编译期参数,故两档各自例化一份(ILV_ON=1 / 0)。
module tb_ilv;
  parameter W=256;
  reg rad_on=1;
  reg  [2*W-1:0] phys;
  wire [W-1:0] ca1,cb1,fa1,fb1, ca0,cb0,fa0,fb0;
  wire a1d,a1c,a1u,b1d,b1c,b1u, a0d,a0c,a0u,b0d,b0c,b0u;

  common_misc_wt_ecc_ilv #(.W(W), .ILV_ON(1)) u_i1 (.phys_i(phys), .phys_o(),
      .cw_a_o(ca1), .cw_b_o(cb1), .cw_a_i(fa1), .cw_b_i(fb1));
  common_misc_wt_ecc_fp16_dec ua1 (.word_i(ca1),.rad_on_i(rad_on),.wt_o(fa1),
      .err_detected_o(a1d),.err_corrected_o(a1c),.err_uncorrectable_o(a1u));
  common_misc_wt_ecc_fp16_dec ub1 (.word_i(cb1),.rad_on_i(rad_on),.wt_o(fb1),
      .err_detected_o(b1d),.err_corrected_o(b1c),.err_uncorrectable_o(b1u));

  common_misc_wt_ecc_ilv #(.W(W), .ILV_ON(0)) u_i0 (.phys_i(phys), .phys_o(),
      .cw_a_o(ca0), .cw_b_o(cb0), .cw_a_i(fa0), .cw_b_i(fb0));
  common_misc_wt_ecc_fp16_dec ua0 (.word_i(ca0),.rad_on_i(rad_on),.wt_o(fa0),
      .err_detected_o(a0d),.err_corrected_o(a0c),.err_uncorrectable_o(a0u));
  common_misc_wt_ecc_fp16_dec ub0 (.word_i(cb0),.rad_on_i(rad_on),.wt_o(fb0),
      .err_detected_o(b0d),.err_corrected_o(b0c),.err_uncorrectable_o(b0u));

  parameter NV=300;
  // ★只比数据位:每个 FP16 的高 14 位。容器低 2 位里有 23 个空闲位,
  //   翻转对权重数值零影响,算进去会得到假的"失败"(Python 侧已踩过)。
  function dat_eq(input [W-1:0] x, input [W-1:0] y);
    integer q; begin
      dat_eq = 1'b1;
      for (q=0;q<16;q=q+1)
        if (x[q*16+15 -: 14] !== y[q*16+15 -: 14]) dat_eq = 1'b0;
    end
  endfunction
  reg [W-1:0] cwa [0:NV-1];
  reg [W-1:0] cwb [0:NV-1];
  integer t,j,seed,c1,d1,s1,c0,d0,s0,clean_bad;
  integer fp;   // ★翻转位置要独立变量:j 被 for 循环当计数器用,会被覆盖
  initial begin
    $readmemh("cw_a.hex", cwa); $readmemh("cw_b.hex", cwb);
    seed=7; c1=0;d1=0;s1=0; c0=0;d0=0;s0=0; clean_bad=0;

    // 1) 干净数据:两档都必须原样还原
    for (t=0;t<NV;t=t+1) begin
      for (j=0;j<W;j=j+1) begin phys[2*j]=cwa[t][j]; phys[2*j+1]=cwb[t][j]; end
      #1; if (!dat_eq(fa1,cwa[t]) || !dat_eq(fb1,cwb[t]) || a1d||b1d) clean_bad=clean_bad+1;
      phys = {cwb[t], cwa[t]};
      #1; if (!dat_eq(fa0,cwa[t]) || !dat_eq(fb0,cwb[t]) || a0d||b0d) clean_bad=clean_bad+1;
    end

    // 2) 物理相邻双错(MBU):同一个物理行,两档各自解读
    for (t=0;t<NV;t=t+1) begin
      fp = {$random(seed)} % (2*W-1);
      // 交织档的物理行
      for (j=0;j<W;j=j+1) begin phys[2*j]=cwa[t][j]; phys[2*j+1]=cwb[t][j]; end
      phys[fp]=~phys[fp]; phys[fp+1]=~phys[fp+1];
      #1;
      if (dat_eq(fa1,cwa[t]) && dat_eq(fb1,cwb[t])) c1=c1+1;
      else if (a1u||b1u||a1d||b1d)      d1=d1+1;
      else                              s1=s1+1;
      // 顺排档的物理行,【同一个】翻转位置 fp
      phys = {cwb[t], cwa[t]};
      phys[fp]=~phys[fp]; phys[fp+1]=~phys[fp+1];
      #1;
      if (dat_eq(fa0,cwa[t]) && dat_eq(fb0,cwb[t])) c0=c0+1;
      else if (a0u||b0u||a0d||b0d)      d0=d0+1;
      else                              s0=s0+1;
    end
    $display("干净数据两档回环失败: %0d (应为 0)", clean_bad);
    $display("MBU %0d 例  顺排:  完全纠正 %0d (%.1f%%)  仅检出 %0d  静默 %0d", NV,c0,c0*100.0/NV,d0,s0);
    $display("MBU %0d 例  交织:  完全纠正 %0d (%.1f%%)  仅检出 %0d  静默 %0d", NV,c1,c1*100.0/NV,d1,s1);
    $display((clean_bad==0 && s1==0 && s0==0 && c1==NV) ? "TB_OK" : "TB_FAIL");
    $finish;
  end
endmodule
