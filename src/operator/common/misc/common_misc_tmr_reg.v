// common_misc_tmr_reg —— 三模冗余寄存器(SEU 加固)
//
// 存储三份副本,输出取多数表决。单个副本被粒子翻转不影响输出,
// 并由 mismatch_o 上报(可用于 scrubbing 计数或告警)。
//
// 用于抗辐射模式开关这类"翻了就全错"的控制位:普通寄存器一旦翻转,
// 整个保护机制会被静默关闭或误开,而这正是最不该失效的地方。
//
// 关键:三份副本必须避免被综合工具合并 —— 合并后 TMR 静默失效,
//   而失效方式不可见(功能仿真照样对)。实测 yosys 会把三份合成一份。
//   因此除属性外,再用 keep + 每份独立子模块隔离,并在 ASIC/Vivado 流程
//   分别加 DONT_TOUCH / dont_touch 约束。综合后务必核对触发器数量 = 3*W。
//
// 接口:wr_en 那拍沿三份同时写入 wr_dat;dat_o、mismatch_o 都是三份副本的组合输出。
//   rst_n 低有效异步复位,三份都回 RST_VAL 的低 W 位。
// 例化者:scripts/gen_csr.py 生成的 <op>_csr.v 里标了 "tmr" 的寄存器(每个字段一份)。目前只有 convi8_csr 的
//   mode.rad.wt_rad_on(INT8 卷积的抗辐射开关)。
//   本文件还定义单份副本 common_misc_tmr_leg。
// ⚠ RST_VAL 固定 32 位,W > 32 时 RST_VAL[W-1:0] 越界。
module common_misc_tmr_reg #(
    parameter        W       = 1,     // 位宽,须 <= 32(RST_VAL 只有 32 位)
    parameter [31:0] RST_VAL = 32'd0  // 复位值,取低 W 位
)(
    input          clk,        // 时钟
    input          rst_n,      // 复位,低有效
    input          wr_en,      // 高一拍,那拍沿三份同时写入 wr_dat
    input  [W-1:0] wr_dat,     // 写入的值,wr_en 那拍同时写进三份
    output [W-1:0] dat_o,      // 三份逐位多数表决,组合
    output         mismatch_o  // 三份不一致 = 检出一次翻转
);

wire [W-1:0] copy0, copy1, copy2;

// 每份副本封在独立子模块里,阻止综合工具跨份合并
common_misc_tmr_leg #(.W(W), .RST_VAL(RST_VAL)) u_leg0 (.clk(clk), .rst_n(rst_n),
    .wr_en  (wr_en),
    .wr_dat (wr_dat),
    .q      (copy0));
common_misc_tmr_leg #(.W(W), .RST_VAL(RST_VAL)) u_leg1 (.clk(clk), .rst_n(rst_n),
    .wr_en  (wr_en),
    .wr_dat (wr_dat),
    .q      (copy1));
common_misc_tmr_leg #(.W(W), .RST_VAL(RST_VAL)) u_leg2 (.clk(clk), .rst_n(rst_n),
    .wr_en  (wr_en),
    .wr_dat (wr_dat),
    .q      (copy2));

// 逐位多数表决:任意两份一致即为输出
assign dat_o = (copy0 & copy1) | (copy1 & copy2) | (copy0 & copy2);

// 任一份与表决结果不同 -> 检出翻转
assign mismatch_o = |((copy0 ^ dat_o) | (copy1 ^ dat_o) | (copy2 ^ dat_o));

endmodule

// 单份副本。独立模块 + keep 属性,综合时不与其他份合并。
(* keep_hierarchy = "yes" *)
module common_misc_tmr_leg #(parameter W = 1, parameter [31:0] RST_VAL = 32'd0)(  // W / RST_VAL 同 common_misc_tmr_reg
    input clk, input rst_n, input wr_en,  // wr_en 那拍沿写入 wr_dat
    input [W-1:0] wr_dat, output [W-1:0] q  // q = 本份寄存器的值
);
(* keep = "true", dont_touch = "true" *) reg [W-1:0] r;
always @(posedge clk or negedge rst_n)
    if (!rst_n)     r <= RST_VAL[W-1:0];
    else if (wr_en) r <= wr_dat;
assign q = r;
endmodule
