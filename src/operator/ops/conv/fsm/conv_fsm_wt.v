`include "CONV_defines.vh"
//=================================================================
// conv_fsm_wt —— 权重读地址发生器:按卷积的循环顺序,一拍一个地向 conv_buf 要权重。
//
//   输出 chout_grp_base_o 把内部寄存器 chout_bias(当前【权重侧】输出通道组的首通道号 = 组号*TOUT)原样引出去,
//   给 INT8 档的逐通道参数通路用。
//   谁例化:conv_fsm(实例 u_fsm_wt);两个端到端 tb 按层次路径读本模块的
//           stripe_cnt / chout / tout / chout_bias。本模块不例化别的模块。
//
//   循环嵌套(内 → 外),每次握手(rd_wt_addr_vld & rd_wt_addr_rdy)走一步:
//     tout              0..max_num_of_chout_now    一个输出通道组里的第几个输出通道(lane)
//     KyKxCHin_div_Tin  0..Ky*Kx*CHin_div_Tin-1    归约步
//     chout             0..chout_per_split-1       输出通道组(reg14 拆分时只走本趟的子集)
//     stripe_cnt        0..Hout_x_Wout_div_Tout-1  像素条
//   读地址 addr 每握手一次加 1;一个像素条的全部通道组读完就回 0,下一个像素条把全部权重重读一遍。
//
//   握手:start(单拍)后 rd_wt_addr_vld 一直为 1,直到 done;conv_buf 用 rd_wt_addr_rdy 让它等。
//         done 是单拍:最后一个像素条的最后一次握手那一拍。
//   给 MAC 的 wt_cnt = tout 打 TOTAL_BUF_RD_LATENCY 拍(每拍都移,不看握手)。
//   wt_tout_cnt_first / rd_wt_last_comb 是组合输出,与握手同拍。
//
//   用的时候要知道:
//   · start 只清 addr 和置工作标志;tout / KyKxCHin_div_Tin / chout / stripe_cnt 只有复位清零,
//     靠上一次跑完时各自绕回 0。
//   · Ky*Kx 和 Ky*Kx*CHin_div_Tin 各寄存一拍,配置要在 start 之前就稳定。
//   · chout_bias 这个名字里的 bias 不是 requant 的 bias;max_num_of_chout_now 是「本组最后一个 lane 的
//     下标」,不是个数。tb 按这两个名字读。
//=================================================================
module conv_fsm_wt #
(
    parameter TOUT                 = 8,                     // 输出通道并行度,一组 TOUT 个通道(默认档 8,CNN 档 32)
    parameter LOG2_TOUT            = $clog2(TOUT),          // log2(TOUT);分组靠移位,TOUT 须是 2 的幂
    parameter TIN                  = 16,                    // 输入通道并行度(conv_top 传)
    parameter LOG2_TIN             = $clog2(TIN),           // log2(TIN);分组靠移位,TIN 须是 2 的幂
    parameter LOG2_WT_BUF_DEPTH    = 13,                    // 权重 SRAM 地址位宽 = 块内地址位宽 + 块号位宽(conv_top 按档位传,13 只是占位)
    parameter log2_K               = `log2_K,               // 核尺寸 Kx / Ky 的位宽
    parameter log2_CH              = `log2_CH,              // 通道数 / 通道号的位宽
    parameter log2_W               = `log2_W,               // 宽度 / 列号的位宽
    parameter log2_H               = `log2_H,               // 高度 / 行号的位宽
    parameter log2_KyKx            = `log2_KyKx,            // Ky·Kx 乘积的位宽
    parameter TOTAL_BUF_RD_LATENCY = `TOTAL_BUF_RD_LATENCY  // 读请求握手到数据出 BUF 的拍数(4),给 MAC 的控制位按它延迟
)
(
    input                                  clk,                   // 时钟
    input                                  rst_n,                 // 复位,低有效

    // from CSR
    input                                  start,                 // 启动脉冲,一拍
    output                                 done,                  // 最后一步读请求握手的那一拍,一拍脉冲

    input  [log2_K-1:0]                    Kx,                    // 核宽(CSR reg23)
    input  [log2_K-1:0]                    Ky,                    // 核高(CSR reg24)
    input  [log2_CH-LOG2_TIN-1:0]          CHin_div_Tin,          // 输入通道的 Tin 组数 = ceil(CHin / TIN)
    // reg14 硬件 CHout 拆分:
    //   chout_per_split   = 本趟遍历的输出通道组数 = CHout_div_Tout/split_times。
    //   chout_max_chan_in = 本趟最后一组的最大有效通道号(0 起)。reg14==0 时 == CHout-1(不拆分);
    //                       reg14>0 整除约束下 == chout_per_split*TOUT-1(每组满载)。
    input  [log2_CH-LOG2_TOUT-1:0]         chout_per_split,       // 本趟要算的输出通道组数(reg14=0 时 = CHout_div_Tout)
    input  [log2_CH-1:0]                   chout_max_chan_in,     // 本趟最后一组的最大输出通道号(reg14=0 时 = CHout-1)
    input  [(log2_W+log2_H-LOG2_TOUT-1):0] Hout_x_Wout_div_Tout,  // ceil(Wout*Hout/Tout) = 像素条条数

    // rd_wt_addr to BUF
    output                                 rd_wt_addr_vld,        // 权重读请求 vld = 工作中(start 置位、done 清零)
    output [LOG2_WT_BUF_DEPTH-1:0]         rd_wt_addr,            // 权重读地址 = 权重 SRAM 行号(低 LOG2_WT_BRAM_NUM 位是块号)
    output                                 rd_wt_last_comb,       // 读完一个 tap 整组权重的那次握手,组合
    input                                  rd_wt_addr_rdy,        // 就绪:BUF 能收这次权重读请求(与 rd_wt_addr_vld 同拍为 1 才算发出)
    output                                 wt_tout_cnt_first,     // 读组内第 0 个输出通道那一行的握手拍(没有人读)

    // wt to CMAC
    output [LOG2_TOUT-1:0]                 wt_cnt,                // BUF2MAC_wt 这一行是组内第几个输出通道(已与 BUF2MAC_wt 对齐)

    // per-channel requant 用:权重侧当前输出通道组的首通道号(= 组号*TOUT)。
    //  只是把内部寄存器 chout_bias 引出去,不改变任何已有行为 / 时序。
    //  conv_top 只在【没有】定义 I8_PC_GRP_FROM_DAT 时用它来选参数行。
    output [log2_CH-1:0]                   chout_grp_base_o       // 权重侧正在取的那一组的首通道号(= 组号*TOUT),没有延迟对齐
);
// ⚠ chout_bias 的声明在下面(与 chout 一起),这里先用后声明;Vivado / Verilator 目前都接受,挪动代码时留意。
assign chout_grp_base_o = chout_bias;
reg [log2_KyKx-1:0]         Ky_mul_Kx;
reg [log2_KyKx+log2_CH-1:0] Ky_mul_Kx_mul_CHin_div_Tin;
always @(posedge clk)
begin
    Ky_mul_Kx <= Kx * Ky;
    Ky_mul_Kx_mul_CHin_div_Tin <= Ky_mul_Kx * CHin_div_Tin;
end

wire [LOG2_TOUT-1:0] max_num_of_chout_now;
reg  [LOG2_TOUT-1:0] tout;  // 组内 lane 计数:0..max_num_of_chout_now(满组时 = TOUT-1)
wire                 tout_is_max_now = (tout == max_num_of_chout_now);
wire                 tout_will_update_now = rd_wt_addr_vld & rd_wt_addr_rdy;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        tout <= 'd0;
    else
        if (tout_will_update_now)
        begin
            if (tout_is_max_now)
                tout <= 'd0;
            else
                tout <= tout + 'd1;
        end



reg  [log2_KyKx+log2_CH-1:0] KyKxCHin_div_Tin;
wire                         KyKxCHin_div_Tin_is_max_now = (KyKxCHin_div_Tin == Ky_mul_Kx_mul_CHin_div_Tin - 1);
wire                         KyKxCHin_div_Tin_will_update_now = tout_is_max_now & tout_will_update_now;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        KyKxCHin_div_Tin <= 'd0;
    else
        if (KyKxCHin_div_Tin_will_update_now)
        begin
            if (KyKxCHin_div_Tin_is_max_now)
                KyKxCHin_div_Tin <= 'd0;
            else
                KyKxCHin_div_Tin <= KyKxCHin_div_Tin + 'd1;
        end

// INT8 改:与 conv_fsm_dat 同步把 chout(通道组)挪到 stripe_cnt(像素条组)里面。
//   新嵌套:tout → KyKxCHin_div_Tin(reduction) → chout → stripe_cnt。
//   chout 在 reduction 完成时推进;stripe_cnt 在所有 chout 组完成时推进。
//   权重读地址:每个 stripe_cnt 把全部 chout 组的权重(0..total-1)顺序读一遍,stripe_cnt 推进时回到起点。
reg [log2_CH-1:0] chout;  // 输出通道组号(0..chout_per_split-1)
// ⚠ chout_bias = chout*TOUT(本组首通道号),与 requant 的 bias 无关。tb 按层次路径引用它。
reg [log2_CH-1:0] chout_bias;
// 上限改 chout_per_split-1(本趟只遍历子集);reg14==0 时 chout_per_split==CHout_div_Tout,等价原行为。
wire chout_is_max_now = (chout == chout_per_split - 1);
wire chout_will_update_now = KyKxCHin_div_Tin_is_max_now & KyKxCHin_div_Tin_will_update_now;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        chout <= 'd0;
        chout_bias <= 'b0;
    end
    else
    begin
        if (chout_will_update_now)
        begin
            if (chout_is_max_now)
            begin
                chout <= 'd0;
                chout_bias <= 'd0;
            end
            else
            begin
                chout <= chout + 'd1;
                chout_bias <= chout_bias + TOUT;
            end
        end
    end

reg  [(log2_W+log2_H-LOG2_TOUT-1):0] stripe_cnt;
wire                                 stripe_cnt_is_max_now = (stripe_cnt == (Hout_x_Wout_div_Tout - 1));
wire                                 stripe_cnt_will_update_now = chout_is_max_now & chout_will_update_now;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        stripe_cnt <= 'd0;
    else
        if (stripe_cnt_will_update_now)
        begin
            if (stripe_cnt_is_max_now)
                stripe_cnt <= 'd0;
            else
                stripe_cnt <= stripe_cnt + 'd1;
        end

// 尾组上限用 chout_max_chan_in:reg14==0 时由 conv_top 传 CHout-1,
//   reg14>0 时传本趟子集最后通道号。整除约束下尾组仍满载 → 退化成 TOUT-1。
// ⚠ max_num_of_chout_now 是「本组最后一个有效 lane 的下标」,不是个数(最后一组可能不满)。
// ⚠ 权重的 DRAM 约定(对拍定下来的):CSR 的 CHout 不是 TOUT 的倍数时,尾组每个 tap 只读
//   CHout − 组首 行、地址连续往下走,所以 DRAM 里尾组必须【紧排】(每个 tap 只放有效行,wt_size_bits 按紧排算、
//   向上取到 AXI 一拍)。尾组按 TOUT 行补齐、CHout 却填原值 —— 两边对不上,尾组从第二个 tap 起读错行,输出错、
//   不报错(RTL 看不出 DRAM 是哪种排法)。交付固件全都把 CHout 补齐到 TOUT 的倍数、权重也补齐,不走这条路。
//   台:tb_convint8_pc 的 TB_CHOUT_REG=原值 + TB_WT_COMPACT_TAIL(两档、INT8 / INT4、pc_mode 0 / 1)。
assign max_num_of_chout_now = chout_is_max_now ? (chout_max_chan_in - chout_bias) : (TOUT - 1);

reg [LOG2_WT_BUF_DEPTH-1:0] addr;
// ⚠ addr_bias 复位和 start 时都赋 0,此外没有别的赋值 —— 它恒为 0,下面的 addr<=addr_bias 等于 addr<=0。
reg [LOG2_WT_BUF_DEPTH-1:0] addr_bias;  // 权重集起点,恒 0(每个 stripe_cnt 从头读全部 chout 权重)
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        begin
            addr <= 'd0;
            addr_bias <= 'd0;
        end
    else
        if (start)
        begin
            addr <= 'd0;
            addr_bias <= 'd0;
        end
        else
            if (tout_will_update_now)
            begin
                if (stripe_cnt_will_update_now)
                    addr <= addr_bias;  // 所有 chout 组读完 → 回起点,下个像素重读全部权重
                else
                    addr <= addr + 1;   // 顺序流过(组内 reduction tap 及跨 chout 组都连续)
            end

reg wt_fsm_working;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        wt_fsm_working <= 1'b0;
    else
        if (start)
            wt_fsm_working <= 1'b1;
        else
            if (done)
                wt_fsm_working <= 1'b0;

assign done = stripe_cnt_is_max_now & stripe_cnt_will_update_now;  // stripe_cnt 现在最外层
assign rd_wt_addr_vld = wt_fsm_working;
assign rd_wt_addr = addr;


assign wt_tout_cnt_first = rd_wt_addr_vld & rd_wt_addr_rdy & (tout == 0);
wire [LOG2_TOUT-1:0] wt_cnt_comb = tout;
assign rd_wt_last_comb = KyKxCHin_div_Tin_will_update_now;

(* MAX_FANOUT=128 *)reg [TOTAL_BUF_RD_LATENCY*LOG2_TOUT-1:0]wt_cnt_d;
assign wt_cnt = wt_cnt_d[TOTAL_BUF_RD_LATENCY*LOG2_TOUT-1 -: LOG2_TOUT];

generate
if (TOTAL_BUF_RD_LATENCY == 1)
    begin
        always @(posedge clk or negedge rst_n)
            if (~rst_n)
                wt_cnt_d <= 0;
            else
                wt_cnt_d <= wt_cnt_comb;
    end
else
    begin
        always @(posedge clk or negedge rst_n)
            if (~rst_n)
                wt_cnt_d <= 0;
            else
                wt_cnt_d <= {wt_cnt_d[(TOTAL_BUF_RD_LATENCY-1)*LOG2_TOUT-1:0], wt_cnt_comb};
    end
endgenerate

endmodule
