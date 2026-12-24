`include "POOL_defines.vh"

//=================================================================
// pool_2d_calculation —— 2D 窗口归约 + avg 缩放 + 输出截位。它的输出就是整个算子的结果像素。
//
//   谁例化它:pool_2d_top(实例 u_2d_calculation)。
//   它例化谁:common_misc_hs_fifo ×1(实例名 u_hs_fifo_pool_1d_out,深 8)。
//             ⚠ 这个实例名有误导:它是本模块的【输入】FIFO(接 u_2d_buf(common_buf_pingpong)的读出),与 1D 的输出无关;
//               pool_1d_calculation、pool_2d_top 里各有一个同名实例。
//
//   接口:
//     pool_2D_dat_in / _vld / _rdy  来自 u_2d_buf,每通道 12 位有符号的 1D 结果。rdy = 输入 FIFO 不满。
//     pool_2D_out_pd / _vld / _rdy  去 pool_wdma,一拍一个输出像素(TOUT 个 INT8)。
//       输出是【组合】的,没有输出寄存器:
//         pool_2D_out_vld = 输入 FIFO 有数 & pool_2D_out_rdy & 当前是纵向窗口的最后一行 —— vld 依赖 rdy。
//         输入 FIFO 只在 pool_2D_out_rdy=1 时出队(不管是不是窗口最后一行);最后一行出队的那一拍同时给出结果。
//
//   归约(win_acc / win_acc_nxt,每通道 `POOL_MAX_DAT_DW+2*`POOL_log2_K = 16 位有符号):规则同 pool_1d_calculation。
//     纵向窗口 = 当前高度 tile 的 in_height_now 行(h_ky_cnt 数到 in_height_now−1)。
//     zero padding:窗口第一行、且处在第一个高度 tile(P_up>0)或最后一个高度 tile(P_down>0)时,
//       min 取 min(x,0)、max 取 max(x,0),avg 不变。
//   缩放:min / max 取归约结果的低 8 位。
//         avg:product = 16 位的和 × {1'b0, One_div_KxKy}(有符号乘,取低 16 位),结果 = product[15:8];
//              默认再加 product[7](四舍五入),定义了 POOL_AVG_FLOOR 时不加(截断)。One_div_KxKy 来自 CSR 23。
//   截位(Tin_factor,CSR 43):1 → 8 位原样;2 → 低 4 位;4 → 低 2 位;其它任何值 → 最低 1 位。都按有符号扩展回 8 位。
//     ⚠ Tin_factor 的复位值是 0,落在「其它」分支:不写 reg43=1 的话每通道只剩最低 1 位。
//
//   宏:POOL_AVG_FLOOR(由构建脚本传入)决定 avg 是截断还是四舍五入。
//       `POOL_Multi_Approx_Precision 没有任何地方定义,第 5 节里它的 `ifdef 分支不参与编译。
//
//   目录:1. 输入 FIFO  2. 位置计数器(与 pool_2d_fsm 相同的一套)  3. 归约  4. 窗口结果与 avg 缩放  5. Tin_factor 截位
//=================================================================
module pool_2d_calculation
#(
    parameter TOUT = `POOL_Tout  // 每拍并行通道数(= 一个像素的字节数),由 pool_top 逐级传下
)
(
    input                                             clk,                 // 时钟
    input                                             rst_n,               // 复位,低有效
    input      [4:0]                                  Tin_factor,          // 输出截位:1=8bit, 2=4bit, 4=2bit, 其它值=1bit

    // from u_2d_buf
    input      [TOUT*(`POOL_MAX_DAT_DW+`POOL_log2_K)-1:0] pool_2D_dat_in,      // 缓冲读出的 1D 结果,TOUT 个 12 位有符号
    input                                             pool_2D_dat_in_vld,  // = u_2d_buf 的 dat_out_vld,进输入 FIFO
    output                                            pool_2D_dat_in_rdy,  // = 输入 FIFO 不满
    input      [1:0]                                  pooling_method,      // 0 min / 1 max / 其它 avg,CSR reg 2
    input      [`POOL_MAX_DW:0]                         One_div_KxKy,        // avg 的乘数 ≈ 256/(Kx·Ky),CSR reg 23;位宽这里写的是 `POOL_MAX_DW,别处同一信号用 `POOL_MAX_DAT_DW(两个宏相等)
    input      [`POOL_log2_P-1:0]                       P_up,                // 上 padding 行数,CSR reg 27;这一级只看是否 >0
    input      [`POOL_log2_P-1:0]                       P_down,              // 下 padding 行数,CSR reg 30;这一级只看是否 >0
    input      [`POOL_log2_W-1:0]                       split_w_num,         // 宽度方向 tile 数,CSR reg 12

    input      [`POOL_log2_W-1:0]                       first_width_out,     // 第一个宽度 tile 的输出列数,CSR reg 16
    input      [`POOL_log2_W-1:0]                       middle_width_out,    // 中间宽度 tile 的输出列数,CSR reg 17
    input      [`POOL_log2_W-1:0]                       last_width_out,      // 最后一个宽度 tile 的输出列数,CSR reg 18

    input      [`POOL_log2_H-1:0]                       split_h_num,         // 高度方向 tile 数,CSR reg 31;须等于 h_out
    input      [`POOL_log2_H-1:0]                       first_height_in,     // 第一个高度 tile 的输入行数,CSR reg 32
    input      [`POOL_log2_H-1:0]                       middle_height_in,    // 中间高度 tile 的输入行数,CSR reg 33
    input      [`POOL_log2_H-1:0]                       last_height_in,      // 最后一个高度 tile 的输入行数,CSR reg 34

    // pool_2D_out
    output reg [TOUT*`POOL_MAX_DAT_DW-1:0]              pool_2D_out_pd,      // 输出像素,TOUT 个 INT8,通道 i 在 [8i+7:8i];组合给出
    output                                            pool_2D_out_vld,     // 组合:输入 FIFO 有数 & pool_2D_out_rdy & 窗口最后一行
    input                                             pool_2D_out_rdy      // = pool_wdma 的 dat_en & mcif 写口 rdy;为 1 才让输入 FIFO 出队
);


//=== 1. 输入 FIFO =============================================
wire                                        pool_2D_dat_in_vld_fifo;
wire                                        pool_2D_dat_in_rdy_fifo = pool_2D_out_rdy;
wire [(`POOL_MAX_DAT_DW+`POOL_log2_K)*TOUT-1:0] pool_2D_dat_in_fifo;

// revised by chengquan
wire in_fifo_rdy;  // 下面这个 FIFO 自己的 rdy:只用来数握手;给上游的 rdy 由后面的占用计数留一个空位之后给出
common_misc_hs_fifo #
(
    .DATA_WIDTH      ((`POOL_MAX_DAT_DW + `POOL_log2_K) * TOUT),
    .FIFO_DEPTH      (8),
    .log2_FIFO_DEPTH (3)
)u_hs_fifo_pool_1d_out
(
    .clk          (clk),
    .rst_n        (rst_n),

    .data_in_vld  (pool_2D_dat_in_vld),
    .data_in      (pool_2D_dat_in),
    .data_in_rdy  (in_fifo_rdy),

    .data_out_vld (pool_2D_dat_in_vld_fifo),
    .data_out     (pool_2D_dat_in_fifo),
    .data_out_rdy (pool_2D_dat_in_rdy_fifo)
);



// 输入 FIFO 的占用数;对读地址发生器的 rdy 留一个空位给「已经发出、下一拍才到」的那一拍
//   (pool_2d_fsm 发读只看这个 rdy。Pool.lean 的 rf_fix_safe。)
reg  [3:0] in_fifo_cnt;
wire       in_fifo_push = pool_2D_dat_in_vld & in_fifo_rdy;
wire       in_fifo_pop = pool_2D_dat_in_vld_fifo & pool_2D_dat_in_rdy_fifo;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        in_fifo_cnt <= 4'd0;
    else
        in_fifo_cnt <= in_fifo_cnt + {3'd0, in_fifo_push} - {3'd0, in_fifo_pop};
assign pool_2D_dat_in_rdy = (in_fifo_cnt < 4'd7);

//=== 2. 位置计数器(与 pool_2d_fsm 相同的一套)================
reg [`POOL_log2_H-1:0] split_h_cnt;
reg [`POOL_log2_H-1:0] in_height_now;
always @(*)
begin
    case (split_h_cnt)
                0: in_height_now = first_height_in;
    split_h_num - 1: in_height_now = last_height_in;
          default: in_height_now = middle_height_in;
    endcase
end

reg  [`POOL_log2_K-1:0] h_ky_cnt;
wire                  h_ky_cnt_will_update_now = pool_2D_dat_in_vld_fifo & pool_2D_dat_in_rdy_fifo;
wire                  h_ky_cnt_is_max_now = (h_ky_cnt == in_height_now - 1);

always @(posedge clk or negedge rst_n)
begin
    if (~rst_n)
        h_ky_cnt <= 0;
    else
        if (h_ky_cnt_will_update_now)
        begin
            if (h_ky_cnt_is_max_now)
                h_ky_cnt <= 0;
            else
                h_ky_cnt <= h_ky_cnt + 1;

        end
end

reg [`POOL_log2_W-1:0] out_w_per_split_cnt;
reg [`POOL_log2_W-1:0] split_w_cnt;
reg [`POOL_log2_W-1:0] out_width_now;
always @(*)
begin
    case (split_w_cnt)
                0: out_width_now = first_width_out;
    split_w_num - 1: out_width_now = last_width_out;
          default: out_width_now = middle_width_out;
    endcase
end

wire out_w_per_split_cnt_will_update_now = h_ky_cnt_will_update_now & h_ky_cnt_is_max_now;
wire out_w_per_split_cnt_is_max_now = (out_w_per_split_cnt == out_width_now - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        out_w_per_split_cnt <= 'd0;
    else
        if (out_w_per_split_cnt_will_update_now)
        begin
            if (out_w_per_split_cnt_is_max_now)
                out_w_per_split_cnt <= 'd0;
            else
                out_w_per_split_cnt <= out_w_per_split_cnt + 'd1;
        end

wire split_w_cnt_will_update_now = out_w_per_split_cnt_will_update_now & out_w_per_split_cnt_is_max_now;
wire split_w_cnt_is_max_now = (split_w_cnt == split_w_num - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        split_w_cnt <= 'd0;
    else
        if (split_w_cnt_will_update_now)
        begin
            if (split_w_cnt_is_max_now)
                split_w_cnt <= 'd0;
            else
                split_w_cnt <= split_w_cnt + 'd1;
        end

wire split_h_cnt_will_update_now = split_w_cnt_will_update_now & split_w_cnt_is_max_now;
wire split_h_cnt_is_max_now = (split_h_cnt == (split_h_num - 1));
always @(posedge clk or negedge rst_n)
begin
    if (~rst_n)
        split_h_cnt <= 0;
    else
        if (split_h_cnt_will_update_now)
        begin
            if (split_h_cnt_is_max_now)
                split_h_cnt <= 0;
            else
                split_h_cnt <= split_h_cnt + 1;
        end
end

//=== 3. 归约 =================================================
// up / down_padding_region = 正处在第一个 / 最后一个高度 tile 且对应方向有 padding。
wire up_padding_region = (split_h_cnt == 0) & (P_up > 0);
wire down_padding_region = (split_h_cnt == (split_h_num - 1)) & (P_down > 0);

// cnt_2D_will_update_now = 纵向窗口的最后一行被消费(与 out_w_per_split_cnt_will_update_now 是同一个表达式)。
wire cnt_2D_will_update_now = h_ky_cnt_will_update_now & h_ky_cnt_is_max_now;

reg signed [((`POOL_MAX_DAT_DW+`POOL_log2_K)+`POOL_log2_K)-1:0] win_acc_nxt [TOUT-1:0];
reg signed [((`POOL_MAX_DAT_DW+`POOL_log2_K)+`POOL_log2_K)-1:0] win_acc [TOUT-1:0];

genvar i;
generate
for (i = 0; i < TOUT; i = i + 1)
begin:op_out_b
        always @(*)
            if (h_ky_cnt == 0)
            begin
                if (up_padding_region | down_padding_region)
                begin
                    case (pooling_method)
                    2'd0: // min
                        win_acc_nxt[i] = $signed(pool_2D_dat_in_fifo[(`POOL_MAX_DAT_DW+(`POOL_log2_K))*i+:(`POOL_MAX_DAT_DW+(`POOL_log2_K))]) > 0 ?
                                          0 : $signed(pool_2D_dat_in_fifo[(`POOL_MAX_DAT_DW+(`POOL_log2_K))*i+:(`POOL_MAX_DAT_DW+(`POOL_log2_K))]);
                    2'd1: // max
                        win_acc_nxt[i] = $signed(pool_2D_dat_in_fifo[(`POOL_MAX_DAT_DW+(`POOL_log2_K))*i+:(`POOL_MAX_DAT_DW+(`POOL_log2_K))]) > 0 ?
                                          $signed(pool_2D_dat_in_fifo[(`POOL_MAX_DAT_DW+(`POOL_log2_K))*i+:(`POOL_MAX_DAT_DW+(`POOL_log2_K))]) : 0;
                    default: // mean
                        win_acc_nxt[i] = $signed(pool_2D_dat_in_fifo[(`POOL_MAX_DAT_DW+(`POOL_log2_K))*i+:(`POOL_MAX_DAT_DW+(`POOL_log2_K))]);
                    endcase
                end
                else
                    win_acc_nxt[i] = $signed(pool_2D_dat_in_fifo[(`POOL_MAX_DAT_DW+(`POOL_log2_K))*i+:(`POOL_MAX_DAT_DW+(`POOL_log2_K))]);
            end
            else
            begin
                case (pooling_method)
                2'd0: // min
                    win_acc_nxt[i] = ($signed(pool_2D_dat_in_fifo[(`POOL_MAX_DAT_DW+(`POOL_log2_K))*i+:(`POOL_MAX_DAT_DW+(`POOL_log2_K))]) > $signed(win_acc[i])) ?
                                      $signed(win_acc[i]) : $signed(pool_2D_dat_in_fifo[(`POOL_MAX_DAT_DW+(`POOL_log2_K))*i+:(`POOL_MAX_DAT_DW+(`POOL_log2_K))]);
                2'd1: // max
                    win_acc_nxt[i] = ($signed(pool_2D_dat_in_fifo[(`POOL_MAX_DAT_DW+(`POOL_log2_K))*i+:(`POOL_MAX_DAT_DW+(`POOL_log2_K))]) > $signed(win_acc[i])) ?
                                      $signed(pool_2D_dat_in_fifo[(`POOL_MAX_DAT_DW+(`POOL_log2_K))*i+:(`POOL_MAX_DAT_DW+(`POOL_log2_K))]) : $signed(win_acc[i]);
                default: // mean
                    win_acc_nxt[i] = $signed(pool_2D_dat_in_fifo[(`POOL_MAX_DAT_DW+(`POOL_log2_K))*i+:(`POOL_MAX_DAT_DW+(`POOL_log2_K))]) + $signed(win_acc[i]);
                endcase
            end
end
endgenerate

generate
for (i = 0; i < TOUT; i = i + 1)
begin:op_tp_b
    always @(posedge clk or negedge rst_n)
        if (~rst_n)
        begin
            win_acc[i] <= 0;
        end
        else
            if (h_ky_cnt_will_update_now)
            begin
                win_acc[i] <= win_acc_nxt[i];
            end
end
endgenerate

//=== 4. 窗口结果与 avg 缩放(全是组合逻辑)====================
assign pool_2D_out_vld = cnt_2D_will_update_now;

// pool_2D_win_result:窗口最后一行那一拍 = 各通道的 win_acc_nxt(16 位 / 通道),其余时间 0。
// ⚠ 下面这个块是组合块(always @(*)),但里面判了 rst_n 并用非阻塞赋值(<=);第 5 节的组合块也用 <=。
//   仿真与综合对这种写法的处理是否一致,没有核对过。
reg [(`POOL_MAX_DAT_DW+`POOL_log2_K+`POOL_log2_K)*TOUT-1:0] pool_2D_win_result;

generate
for (i = 0; i < TOUT; i = i + 1)
begin:pool_2D_dat_out_b
    always @(*)
    begin
        if (~rst_n)
            pool_2D_win_result[((`POOL_MAX_DAT_DW+`POOL_log2_K)+`POOL_log2_K)*i+:((`POOL_MAX_DAT_DW+`POOL_log2_K)+`POOL_log2_K)] <= 0;
        else
            if (cnt_2D_will_update_now)
                pool_2D_win_result[((`POOL_MAX_DAT_DW+`POOL_log2_K)+`POOL_log2_K)*i+:((`POOL_MAX_DAT_DW+`POOL_log2_K)+`POOL_log2_K)] <= $signed(win_acc_nxt[i]);
            else
                pool_2D_win_result[((`POOL_MAX_DAT_DW+`POOL_log2_K)+`POOL_log2_K)*i+:((`POOL_MAX_DAT_DW+`POOL_log2_K)+`POOL_log2_K)] <= 0;
    end
end
endgenerate

reg  [`POOL_MAX_DAT_DW-1:0] pool_2D_dat_8b[TOUT-1:0];
wire [`POOL_MAX_DAT_DW+1:0] One_div_KxKy_zext = {1'b0, One_div_KxKy};

// ⚠ product[i] 只在 avg 分支里赋值(min / max 时不赋值),是不完整的组合赋值;它的读者也只在 avg 分支里。
//   综合结果里有没有因此留下锁存器,没有核对过。
reg signed [(`POOL_MAX_DAT_DW*2-1):0] product[TOUT-1:0];

generate
for (i = 0; i < TOUT; i = i + 1)
begin:tp_pool_2D_dat_out_b
    always @(*)
    begin
        case (pooling_method)
        2'd0, 2'd1: // min,max
                pool_2D_dat_8b[i] = $signed(pool_2D_win_result[i*(`POOL_MAX_DAT_DW+`POOL_log2_K+`POOL_log2_K)+:(`POOL_MAX_DAT_DW+`POOL_log2_K+`POOL_log2_K)]);
        default: // mean
            begin
                product[i] = $signed(pool_2D_win_result[i*(`POOL_MAX_DAT_DW+`POOL_log2_K+`POOL_log2_K)+:(`POOL_MAX_DAT_DW+`POOL_log2_K+`POOL_log2_K)]) * $signed(One_div_KxKy_zext);
`ifdef POOL_AVG_FLOOR
                // floor mode (macro-guarded, default OFF): drop the round-half-up carry so avg = sum>>shift
                //   (matches software floor GAP `sum>>GSH`; lets ResNet GAP offload to the pool byte-exact)
                pool_2D_dat_8b[i] = product[i][(`POOL_MAX_DAT_DW*2-1):`POOL_MAX_DAT_DW];
`else
                pool_2D_dat_8b[i] = product[i][(`POOL_MAX_DAT_DW*2-1):`POOL_MAX_DAT_DW] + product[i][(`POOL_MAX_DAT_DW-1)];  // round-half-up (default)
`endif
                // won't overflow becasue it is mean OP
            end
        endcase
    end
end
endgenerate

//=== 5. Tin_factor 截位 ======================================
// ⚠ `POOL_Multi_Approx_Precision 没有任何地方定义:下面到 `else 为止的分支不参与编译,实际生效的是 `else 之后那一份。
`ifdef POOL_Multi_Approx_Precision  // revised by chengquan

generate
    for (i = 0; i < TOUT; i = i + 1)
    begin:pool_2D_out_pd_b
        always @(*)
        begin
            case (Tin_factor[0]) // 1 meams 8bit, 0 means 4bit
                1'b1: pool_2D_out_pd[i*`POOL_MAX_DAT_DW+:`POOL_MAX_DAT_DW] <= $signed(pool_2D_dat_8b[i]);
                1'b0: pool_2D_out_pd[i*`POOL_MAX_DAT_DW+:`POOL_MAX_DAT_DW] <= $signed(pool_2D_dat_8b[i][3:0]);
            endcase
        end
    end
endgenerate

`else

generate
    for (i = 0; i < TOUT; i = i + 1)
    begin:pool_2D_out_pd_b
        always @(*)
        begin
            case (Tin_factor)  // 1=8bit, 2=4bit, 4=2bit, 其它值(含复位值 0)=1bit。字面量写成 4 位,Tin_factor 是 5 位(比较时零扩展)
                4'b0001: pool_2D_out_pd[i*`POOL_MAX_DAT_DW+:`POOL_MAX_DAT_DW] <= $signed(pool_2D_dat_8b[i]);
                4'b0010: pool_2D_out_pd[i*`POOL_MAX_DAT_DW+:`POOL_MAX_DAT_DW] <= $signed(pool_2D_dat_8b[i][3:0]);
                4'b0100: pool_2D_out_pd[i*`POOL_MAX_DAT_DW+:`POOL_MAX_DAT_DW] <= $signed(pool_2D_dat_8b[i][1:0]);
                default: pool_2D_out_pd[i*`POOL_MAX_DAT_DW+:`POOL_MAX_DAT_DW] <= $signed(pool_2D_dat_8b[i][0:0]);
            endcase
        end
    end
endgenerate

`endif


endmodule
