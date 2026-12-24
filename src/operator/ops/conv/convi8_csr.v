// convi8_csr.v -- convi8 的控制寄存器文件(由 scripts/gen_csr.py 从 scripts/csr/specs/convi8.json 生成,不要手改)。
//   INT8 卷积(逐层或逐通道重量化,可接 BN / 残差加)。CTRL.start 起跑,mode.launch 选启动哪些部件。
//
// 布局(规则见 docs/算子重构-模板与路线.md §3;每个字段的含义见 docs/csr/convi8_csr.md):
//   reg0  0x00 CTRL   [0]start(写 1 出一拍 start,读回 0) [7:4]subfunc;子功能号不在表里 -> 不起跑,err=1
//   reg1  0x04 STATUS [0]done [1]err [2]busy [3]berr;done / err / berr 只有 start 清;berr = 这次 start 以来主口的读 / 写响应出过错
//   reg2  0x08 ID     [7:0]op_code=1(conv) [15:8]version=1 [31:16]FMT_SET
//   reg3  0x0C CYCLES busy 期间的时钟数,start 清零
//   reg4  0x10 FMT    [3:0]act_fmt [7:4]wt_fmt [11:8]out_fmt;起跑时格式不在 FMT_SET_* 里 -> 不起跑,err=1
//   起跑检查 start_ok_i 为 0 -> 同样不起跑,err=1。start_ok_i 的含义:写回 / 残差读 / BN / 参数表这几条公共 DMA 地址循环(common_dma_nest)里没有 0 次的层:CHout、Wout、Hout、effect_pixel 都不为 0,effect_pixel 放得进 log2_W+log2_H 位,⌈CHout/TOUT⌉ 不回绕成 0(某层次数为 0 时那一层永远等不到最后一次,循环走 2^32 步、写到输出区外);CHin、Hin、Win、Kx、Ky、Sx、Sy 也都不为 0(2026-12-10:为 0 时取数 / 计算的计数器收不了尾,Kx、Ky、CHin、Win 为 0 挂住,Hin 为 0 让下一个 op 算错)
//   reg5  0x14 status dma_dat_cycles[31:0](只读)
//   reg6  0x18 status dma_wt_cycles[31:0](只读)
//   reg7  0x1C status fsm_dat_cycles[31:0](只读)
//   reg8  0x20 status fsm_wt_cycles[31:0](只读)
//   reg9  0x24 status cfg_err[7:0](只读)
//   reg10 0x28 status rad_mismatch[0](只读)
//   reg16 0x40 addr   in_base[31:0]
//   reg17 0x44 addr   wt_base[31:0]
//   reg18 0x48 addr   out_base[31:0]
//   reg19 0x4C addr   bn_base[31:0]
//   reg20 0x50 addr   resadd_base[31:0]
//   reg21 0x54 addr   in_surface_stride[31:0]
//   reg22 0x58 addr   in_line_stride[31:0]
//   reg23 0x5C addr   out_surface_stride[31:0]
//   reg24 0x60 addr   out_line_stride[31:0]
//   reg32 0x80 shape  chin[15:0]
//   reg33 0x84 shape  win[15:0]
//   reg34 0x88 shape  hin[15:0]
//   reg35 0x8C shape  wout[15:0]
//   reg36 0x90 shape  hout[15:0]
//   reg37 0x94 shape  chout[15:0]
//   reg38 0x98 shape  effect_pixel[31:0]
//   reg39 0x9C shape  wt_size_bits[31:0]
//   reg40 0xA0 shape  chout_split_minus1[15:0]
//   reg41 0xA4 shape  kx[7:0] ky[15:8]
//   reg42 0xA8 shape  sx[7:0] sy[15:8]
//   reg43 0xAC shape  px[7:0] py[15:8]
//   reg48 0xC0 mode   launch_dma_dat[0] launch_dma_wt[1] launch_buf_init[2] launch_fsm_dat[3] launch_fsm_wt[4] launch_wdma[8] launch_bn[9] launch_resadd[10]
//   reg49 0xC4 mode   conv_relu[0] ew_mode[1] req_shift[6:2] pc_mode[7]
//   reg50 0xC8 mode   dma_wt_reuse[0] dma_dat_reuse[1]
//   reg51 0xCC mode   resadd_relu[0] bn_relu[1]
//   reg52 0xD0 mode   wt_rad_on[0](三模冗余)
//   其余偏移读 0、写无效;窗口内 0x100 以上(偏移 [WIN_AW-1:8] 不为 0)同样按映射外处理。
//
// AXI-Lite:地址握手与响应错开一拍(common_axi_lite_xbar_1ton 的隐含约定,原因见那个文件的文件头);
//   WSTRB 忽略,一律整字写。
module convi8_csr #(
    parameter [15:0] FMT_SET_ACT = 16'h0002,  // 本实例支持的激活格式掩码(位号见 common/fmt/acc_fmt.vh)
    parameter [15:0] FMT_SET_WT  = 16'h0002,  // 权重格式掩码
    parameter [15:0] FMT_SET_OUT = 16'h0002,  // 输出格式掩码
    parameter        WIN_AW      = 18        // 窗口内偏移的位数(控制互联每窗 256 KB);[WIN_AW-1:8] 不为 0 = 映射外
) (
    input             clk,                     // 时钟
    input             rst_n,                   // 复位,低有效

    // ---- AXI-Lite 从口 ----
    input             S_AXI_AWVALID,           // 写地址有效
    output reg        S_AXI_AWREADY,           // AW 与 W 同拍有效的下一拍高一拍
    input      [31:0] S_AXI_AWADDR,            // 窗口内偏移;[7:2] = 寄存器号
    input      [31:0] S_AXI_WDATA,             // 写数据
    input             S_AXI_WVALID,            // 写数据有效
    output reg        S_AXI_WREADY,            // 与 AWREADY 同拍
    input      [3:0]  S_AXI_WSTRB,             // 忽略
    output     [1:0]  S_AXI_BRESP,             // 恒 OKAY
    output reg        S_AXI_BVALID,            // AWREADY 的下一拍起拉高,等 BREADY
    input             S_AXI_BREADY,            // 写响应就绪
    input             S_AXI_ARVALID,           // 读地址有效
    output reg        S_AXI_ARREADY,           // 收到 ARVALID 的下一拍高一拍
    input      [31:0] S_AXI_ARADDR,            // 窗口内偏移;[7:2] = 寄存器号
    output reg [31:0] S_AXI_RDATA,             // 读数据
    output     [1:0]  S_AXI_RRESP,             // 恒 OKAY
    output reg        S_AXI_RVALID,            // ARREADY 的下一拍起拉高,等 RREADY
    input             S_AXI_RREADY,            // 读数据就绪

    // ---- 控制与状态 ----
    output reg        start,                   // 一拍脉冲
    output     [3:0]  subfunc,                 // CTRL[7:4]
    output     [3:0]  act_fmt,                 // FMT[3:0]
    output     [3:0]  wt_fmt,                  // FMT[7:4]
    output     [3:0]  out_fmt,                 // FMT[11:8]
    input             done_i,                  // 引擎 done 脉冲
    input             err_i,                   // 引擎出错(电平或脉冲都行;上升沿锁存,读 STATUS 时再或上电平)
    input             berr_i,                  // 主口的读 / 写响应出错(R 或 B 握手那一拍 RESP[1] = 1);锁存进 STATUS.berr,下一次 start 清
    output            done_o,                  // STATUS.done 的电平(给顶层做中断的边沿检测)
    input             start_ok_i,              // 起跑前的配置检查,0 = 不起跑、置 err:写回 / 残差读 / BN / 参数表这几条公共 DMA 地址循环(common_dma_nest)里没有 0 次的层:CHout、Wout、Hout、effect_pixel 都不为 0,effect_pixel 放得进 log2_W+log2_H 位,⌈CHout/TOUT⌉ 不回绕成 0(某层次数为 0 时那一层永远等不到最后一次,循环走 2^32 步、写到输出区外);CHin、Hin、Win、Kx、Ky、Sx、Sy 也都不为 0(2026-12-10:为 0 时取数 / 计算的计数器收不了尾,Kx、Ky、CHin、Win 为 0 挂住,Hin 为 0 让下一个 op 算错)

    // ---- 状态组的值(引擎给,只读) ----
    input      [31:0] dma_dat_cycles,          // reg5[31:0]
    input      [31:0] dma_wt_cycles,           // reg6[31:0]
    input      [31:0] fsm_dat_cycles,          // reg7[31:0]
    input      [31:0] fsm_wt_cycles,           // reg8[31:0]
    input      [7:0]  cfg_err,                 // reg9[7:0]
    input             rad_mismatch,            // reg10[0]

    // ---- 配置字段(电平,直接送引擎) ----
    output     [31:0] in_base,                 // reg16[31:0]
    output     [31:0] wt_base,                 // reg17[31:0]
    output     [31:0] out_base,                // reg18[31:0]
    output     [31:0] bn_base,                 // reg19[31:0]
    output     [31:0] resadd_base,             // reg20[31:0]
    output     [31:0] in_surface_stride,       // reg21[31:0]
    output     [31:0] in_line_stride,          // reg22[31:0]
    output     [31:0] out_surface_stride,      // reg23[31:0]
    output     [31:0] out_line_stride,         // reg24[31:0]
    output     [15:0] chin,                    // reg32[15:0]
    output     [15:0] win,                     // reg33[15:0]
    output     [15:0] hin,                     // reg34[15:0]
    output     [15:0] wout,                    // reg35[15:0]
    output     [15:0] hout,                    // reg36[15:0]
    output     [15:0] chout,                   // reg37[15:0]
    output     [31:0] effect_pixel,            // reg38[31:0]
    output     [31:0] wt_size_bits,            // reg39[31:0]
    output     [15:0] chout_split_minus1,      // reg40[15:0]
    output     [7:0]  kx,                      // reg41[7:0]
    output     [7:0]  ky,                      // reg41[15:8]
    output     [7:0]  sx,                      // reg42[7:0]
    output     [7:0]  sy,                      // reg42[15:8]
    output     [7:0]  px,                      // reg43[7:0]
    output     [7:0]  py,                      // reg43[15:8]
    output            launch_dma_dat,          // reg48[0]
    output            launch_dma_wt,           // reg48[1]
    output            launch_buf_init,         // reg48[2]
    output            launch_fsm_dat,          // reg48[3]
    output            launch_fsm_wt,           // reg48[4]
    output            launch_wdma,             // reg48[8]
    output            launch_bn,               // reg48[9]
    output            launch_resadd,           // reg48[10]
    output            conv_relu,               // reg49[0]
    output            ew_mode,                 // reg49[1]
    output     [4:0]  req_shift,               // reg49[6:2]
    output            pc_mode,                 // reg49[7]
    output            dma_wt_reuse,            // reg50[0]
    output            dma_dat_reuse,           // reg50[1]
    output            resadd_relu,             // reg51[0]
    output            bn_relu,                 // reg51[1]
    output            wt_rad_on,               // reg52[0],三模冗余

    // ---- 三模冗余字段的三份副本是否一致 ----
    output            wt_rad_on_tmr_mismatch   // wt_rad_on 的三份副本不一致(检出一次翻转)
);
    assign S_AXI_BRESP = 2'b00;
    assign S_AXI_RRESP = 2'b00;

    localparam [7:0]  OP_CODE = 8'd1;
    localparam [7:0]  VERSION = 8'd1;
    localparam [15:0] FMT_SET = FMT_SET_ACT | FMT_SET_WT | FMT_SET_OUT;

    // FMT 的复位值取各掩码里编号最小的格式:只支持一种格式的算子,固件不写 FMT 也能起跑
    function [3:0] lowest_fmt(input [15:0] m);
        integer fmt_bit;
        begin
            lowest_fmt = 4'd0;
            for (fmt_bit = 15; fmt_bit >= 0; fmt_bit = fmt_bit - 1)
                if (m[fmt_bit]) lowest_fmt = fmt_bit[3:0];
        end
    endfunction
    localparam [11:0] FMT_RESET = {lowest_fmt(FMT_SET_OUT), lowest_fmt(FMT_SET_WT), lowest_fmt(FMT_SET_ACT)};

    // 寄存器号 = 偏移[7:2];偏移[WIN_AW-1:8] 不为 0 的访问不命中任何寄存器
    wire       w_in_map = (S_AXI_AWADDR[WIN_AW-1:8] == 0);
    wire       r_in_map = (S_AXI_ARADDR[WIN_AW-1:8] == 0);
    wire [5:0] waddr    = S_AXI_AWADDR[7:2];
    wire [5:0] raddr    = S_AXI_ARADDR[7:2];

    localparam W_IDLE = 1'b0, W_RESP = 1'b1;
    localparam R_IDLE = 1'b0, R_RESP = 1'b1;
    reg        w_state, r_state;
    reg [3:0]  subfunc_q;
    reg [11:0] fmt_q;
    reg        done_q, err_q, busy_q, berr_q;
    reg        err_i_d;                    // err_i 上一拍,取上升沿
    reg [31:0] cycles_q;

    // 配置字段(只存声明了的位)
    reg [31:0] f_in_base;  // reg16[31:0]
    reg [31:0] f_wt_base;  // reg17[31:0]
    reg [31:0] f_out_base;  // reg18[31:0]
    reg [31:0] f_bn_base;  // reg19[31:0]
    reg [31:0] f_resadd_base;  // reg20[31:0]
    reg [31:0] f_in_surface_stride;  // reg21[31:0]
    reg [31:0] f_in_line_stride;  // reg22[31:0]
    reg [31:0] f_out_surface_stride;  // reg23[31:0]
    reg [31:0] f_out_line_stride;  // reg24[31:0]
    reg [15:0] f_chin;  // reg32[15:0]
    reg [15:0] f_win;  // reg33[15:0]
    reg [15:0] f_hin;  // reg34[15:0]
    reg [15:0] f_wout;  // reg35[15:0]
    reg [15:0] f_hout;  // reg36[15:0]
    reg [15:0] f_chout;  // reg37[15:0]
    reg [31:0] f_effect_pixel;  // reg38[31:0]
    reg [31:0] f_wt_size_bits;  // reg39[31:0]
    reg [15:0] f_chout_split_minus1;  // reg40[15:0]
    reg [7:0]  f_kx;  // reg41[7:0]
    reg [7:0]  f_ky;  // reg41[15:8]
    reg [7:0]  f_sx;  // reg42[7:0]
    reg [7:0]  f_sy;  // reg42[15:8]
    reg [7:0]  f_px;  // reg43[7:0]
    reg [7:0]  f_py;  // reg43[15:8]
    reg        f_launch_dma_dat;  // reg48[0]
    reg        f_launch_dma_wt;  // reg48[1]
    reg        f_launch_buf_init;  // reg48[2]
    reg        f_launch_fsm_dat;  // reg48[3]
    reg        f_launch_fsm_wt;  // reg48[4]
    reg        f_launch_wdma;  // reg48[8]
    reg        f_launch_bn;  // reg48[9]
    reg        f_launch_resadd;  // reg48[10]
    reg        f_conv_relu;  // reg49[0]
    reg        f_ew_mode;  // reg49[1]
    reg [4:0]  f_req_shift;  // reg49[6:2]
    reg        f_pc_mode;  // reg49[7]
    reg        f_dma_wt_reuse;  // reg50[0]
    reg        f_dma_dat_reuse;  // reg50[1]
    reg        f_resadd_relu;  // reg51[0]
    reg        f_bn_relu;  // reg51[1]

    assign subfunc = subfunc_q;
    assign act_fmt = fmt_q[3:0];
    assign wt_fmt  = fmt_q[7:4];
    assign out_fmt = fmt_q[11:8];
    assign done_o  = done_q;
    // 起跑那一刻用【这次写进来之前】的 FMT 判格式;CTRL 与 FMT 不在同一个寄存器,不会同拍写
    wire fmt_ok = FMT_SET_ACT[fmt_q[3:0]] & FMT_SET_WT[fmt_q[7:4]] & FMT_SET_OUT[fmt_q[11:8]];
    // 子功能号要在表里(这次 CTRL 写进来的 [7:4]):0 conv
    localparam [15:0] SUBFUNC_SET = 16'h0001;
    wire sf_ok = SUBFUNC_SET[S_AXI_WDATA[7:4]];
    // 配置检查(start_ok_i,引擎组合给出):写回 / 残差读 / BN / 参数表这几条公共 DMA 地址循环(common_dma_nest)里没有 0 次的层:CHout、Wout、Hout、effect_pixel 都不为 0,effect_pixel 放得进 log2_W+log2_H 位,⌈CHout/TOUT⌉ 不回绕成 0(某层次数为 0 时那一层永远等不到最后一次,循环走 2^32 步、写到输出区外);CHin、Hin、Win、Kx、Ky、Sx、Sy 也都不为 0(2026-12-10:为 0 时取数 / 计算的计数器收不了尾,Kx、Ky、CHin、Win 为 0 挂住,Hin 为 0 让下一个 op 算错)
    wire start_ok = fmt_ok & sf_ok & start_ok_i;
    // 一次写被收下的那一拍(地址 + 数据同拍有效、本拍还没回 READY)
    wire w_accept = (w_state == W_IDLE) & S_AXI_AWVALID & S_AXI_WVALID & ~S_AXI_AWREADY;

    // ---- 三模冗余字段:写那一拍三份同时写,输出取多数表决 ----
    wire        f_wt_rad_on;
    common_misc_tmr_reg #(.W(1), .RST_VAL(32'd0)) u_wt_rad_on_tmr (
        .clk        (clk),
        .rst_n      (rst_n),
        .wr_en      (w_accept & w_in_map & (waddr == 6'd52)),
        .wr_dat     (S_AXI_WDATA[0]),
        .dat_o      (f_wt_rad_on),
        .mismatch_o (wt_rad_on_tmr_mismatch)
    );

    always @(posedge clk or negedge rst_n) begin
        if (~rst_n) begin
            S_AXI_AWREADY <= 1'b0; S_AXI_WREADY <= 1'b0; S_AXI_BVALID <= 1'b0;
            S_AXI_ARREADY <= 1'b0; S_AXI_RVALID <= 1'b0; S_AXI_RDATA <= 32'b0;
            w_state <= W_IDLE; r_state <= R_IDLE;
            start <= 1'b0; subfunc_q <= 4'd0; fmt_q <= FMT_RESET;
            done_q <= 1'b0; err_q <= 1'b0; busy_q <= 1'b0; berr_q <= 1'b0; cycles_q <= 32'd0; err_i_d <= 1'b0;
            f_in_base <= 32'd0;
            f_wt_base <= 32'd0;
            f_out_base <= 32'd0;
            f_bn_base <= 32'd0;
            f_resadd_base <= 32'd0;
            f_in_surface_stride <= 32'd0;
            f_in_line_stride <= 32'd0;
            f_out_surface_stride <= 32'd0;
            f_out_line_stride <= 32'd0;
            f_chin <= 16'd0;
            f_win <= 16'd0;
            f_hin <= 16'd0;
            f_wout <= 16'd0;
            f_hout <= 16'd0;
            f_chout <= 16'd0;
            f_effect_pixel <= 32'd0;
            f_wt_size_bits <= 32'd0;
            f_chout_split_minus1 <= 16'd0;
            f_kx <= 8'd0;
            f_ky <= 8'd0;
            f_sx <= 8'd0;
            f_sy <= 8'd0;
            f_px <= 8'd0;
            f_py <= 8'd0;
            f_launch_dma_dat <= 1'd0;
            f_launch_dma_wt <= 1'd0;
            f_launch_buf_init <= 1'd0;
            f_launch_fsm_dat <= 1'd0;
            f_launch_fsm_wt <= 1'd0;
            f_launch_wdma <= 1'd0;
            f_launch_bn <= 1'd0;
            f_launch_resadd <= 1'd0;
            f_conv_relu <= 1'd0;
            f_ew_mode <= 1'd0;
            f_req_shift <= 5'd0;
            f_pc_mode <= 1'd0;
            f_dma_wt_reuse <= 1'd0;
            f_dma_dat_reuse <= 1'd0;
            f_resadd_relu <= 1'd0;
            f_bn_relu <= 1'd0;
        end else begin
            start <= 1'b0;                        // 单周期脉冲
            if (busy_q) cycles_q <= cycles_q + 32'd1;

            // ---- 写:第 1 拍收地址+数据,第 2 拍才给 B ----
            S_AXI_AWREADY <= 1'b0; S_AXI_WREADY <= 1'b0;
            case (w_state)
            W_IDLE: if (w_accept) begin
                        S_AXI_AWREADY <= 1'b1; S_AXI_WREADY <= 1'b1;
                        if (w_in_map) case (waddr)
                        6'd0: begin
                                  subfunc_q <= S_AXI_WDATA[7:4];
                                  if (S_AXI_WDATA[0]) begin
                                      done_q <= 1'b0; berr_q <= 1'b0; cycles_q <= 32'd0;
                                      if (start_ok) begin start <= 1'b1; busy_q <= 1'b1; err_q <= 1'b0; end
                                      else          begin busy_q <= 1'b0; err_q <= 1'b1; end
                                  end
                              end
                        6'd4: fmt_q <= S_AXI_WDATA[11:0];
                        6'd16: f_in_base <= S_AXI_WDATA;
                        6'd17: f_wt_base <= S_AXI_WDATA;
                        6'd18: f_out_base <= S_AXI_WDATA;
                        6'd19: f_bn_base <= S_AXI_WDATA;
                        6'd20: f_resadd_base <= S_AXI_WDATA;
                        6'd21: f_in_surface_stride <= S_AXI_WDATA;
                        6'd22: f_in_line_stride <= S_AXI_WDATA;
                        6'd23: f_out_surface_stride <= S_AXI_WDATA;
                        6'd24: f_out_line_stride <= S_AXI_WDATA;
                        6'd32: f_chin <= S_AXI_WDATA[15:0];
                        6'd33: f_win <= S_AXI_WDATA[15:0];
                        6'd34: f_hin <= S_AXI_WDATA[15:0];
                        6'd35: f_wout <= S_AXI_WDATA[15:0];
                        6'd36: f_hout <= S_AXI_WDATA[15:0];
                        6'd37: f_chout <= S_AXI_WDATA[15:0];
                        6'd38: f_effect_pixel <= S_AXI_WDATA;
                        6'd39: f_wt_size_bits <= S_AXI_WDATA;
                        6'd40: f_chout_split_minus1 <= S_AXI_WDATA[15:0];
                        6'd41: begin
                                  f_kx <= S_AXI_WDATA[7:0];
                                  f_ky <= S_AXI_WDATA[15:8];
                              end
                        6'd42: begin
                                  f_sx <= S_AXI_WDATA[7:0];
                                  f_sy <= S_AXI_WDATA[15:8];
                              end
                        6'd43: begin
                                  f_px <= S_AXI_WDATA[7:0];
                                  f_py <= S_AXI_WDATA[15:8];
                              end
                        6'd48: begin
                                  f_launch_dma_dat <= S_AXI_WDATA[0];
                                  f_launch_dma_wt <= S_AXI_WDATA[1];
                                  f_launch_buf_init <= S_AXI_WDATA[2];
                                  f_launch_fsm_dat <= S_AXI_WDATA[3];
                                  f_launch_fsm_wt <= S_AXI_WDATA[4];
                                  f_launch_wdma <= S_AXI_WDATA[8];
                                  f_launch_bn <= S_AXI_WDATA[9];
                                  f_launch_resadd <= S_AXI_WDATA[10];
                              end
                        6'd49: begin
                                  f_conv_relu <= S_AXI_WDATA[0];
                                  f_ew_mode <= S_AXI_WDATA[1];
                                  f_req_shift <= S_AXI_WDATA[6:2];
                                  f_pc_mode <= S_AXI_WDATA[7];
                              end
                        6'd50: begin
                                  f_dma_wt_reuse <= S_AXI_WDATA[0];
                                  f_dma_dat_reuse <= S_AXI_WDATA[1];
                              end
                        6'd51: begin
                                  f_resadd_relu <= S_AXI_WDATA[0];
                                  f_bn_relu <= S_AXI_WDATA[1];
                              end
                        default: ;                    // 只读、保留(三模冗余字段在上面写):写无效
                        endcase
                        w_state <= W_RESP;            // B 留到下一拍,和 AW 握手错开
                    end
            W_RESP: begin
                        S_AXI_BVALID <= 1'b1;
                        if (S_AXI_BVALID & S_AXI_BREADY) begin
                            S_AXI_BVALID <= 1'b0;
                            w_state <= W_IDLE;
                        end
                    end
            endcase

            // ---- 读:第 1 拍收地址,第 2 拍才给 R ----
            S_AXI_ARREADY <= 1'b0;
            case (r_state)
            R_IDLE: if (S_AXI_ARVALID & ~S_AXI_ARREADY) begin
                        S_AXI_ARREADY <= 1'b1;
                        if (~r_in_map) S_AXI_RDATA <= 32'd0;
                        else case (raddr)
                        6'd0: S_AXI_RDATA <= {24'd0, subfunc_q, 4'd0};
                        6'd1: S_AXI_RDATA <= {28'd0, berr_q, busy_q, err_q | err_i, done_q};
                        6'd2: S_AXI_RDATA <= {FMT_SET, VERSION, OP_CODE};
                        6'd3: S_AXI_RDATA <= cycles_q;
                        6'd4: S_AXI_RDATA <= {20'd0, fmt_q};
                        6'd5: S_AXI_RDATA <= dma_dat_cycles;
                        6'd6: S_AXI_RDATA <= dma_wt_cycles;
                        6'd7: S_AXI_RDATA <= fsm_dat_cycles;
                        6'd8: S_AXI_RDATA <= fsm_wt_cycles;
                        6'd9: S_AXI_RDATA <= {24'd0, cfg_err};
                        6'd10: S_AXI_RDATA <= {31'd0, rad_mismatch};
                        6'd16: S_AXI_RDATA <= f_in_base;
                        6'd17: S_AXI_RDATA <= f_wt_base;
                        6'd18: S_AXI_RDATA <= f_out_base;
                        6'd19: S_AXI_RDATA <= f_bn_base;
                        6'd20: S_AXI_RDATA <= f_resadd_base;
                        6'd21: S_AXI_RDATA <= f_in_surface_stride;
                        6'd22: S_AXI_RDATA <= f_in_line_stride;
                        6'd23: S_AXI_RDATA <= f_out_surface_stride;
                        6'd24: S_AXI_RDATA <= f_out_line_stride;
                        6'd32: S_AXI_RDATA <= {16'd0, f_chin};
                        6'd33: S_AXI_RDATA <= {16'd0, f_win};
                        6'd34: S_AXI_RDATA <= {16'd0, f_hin};
                        6'd35: S_AXI_RDATA <= {16'd0, f_wout};
                        6'd36: S_AXI_RDATA <= {16'd0, f_hout};
                        6'd37: S_AXI_RDATA <= {16'd0, f_chout};
                        6'd38: S_AXI_RDATA <= f_effect_pixel;
                        6'd39: S_AXI_RDATA <= f_wt_size_bits;
                        6'd40: S_AXI_RDATA <= {16'd0, f_chout_split_minus1};
                        6'd41: S_AXI_RDATA <= {16'd0, f_ky, f_kx};
                        6'd42: S_AXI_RDATA <= {16'd0, f_sy, f_sx};
                        6'd43: S_AXI_RDATA <= {16'd0, f_py, f_px};
                        6'd48: S_AXI_RDATA <= {21'd0, f_launch_resadd, f_launch_bn, f_launch_wdma, 3'd0, f_launch_fsm_wt, f_launch_fsm_dat, f_launch_buf_init, f_launch_dma_wt, f_launch_dma_dat};
                        6'd49: S_AXI_RDATA <= {24'd0, f_pc_mode, f_req_shift, f_ew_mode, f_conv_relu};
                        6'd50: S_AXI_RDATA <= {30'd0, f_dma_dat_reuse, f_dma_wt_reuse};
                        6'd51: S_AXI_RDATA <= {30'd0, f_bn_relu, f_resadd_relu};
                        6'd52: S_AXI_RDATA <= {31'd0, f_wt_rad_on};
                        default: S_AXI_RDATA <= 32'd0;
                        endcase
                        r_state <= R_RESP;            // R 留到下一拍,和 AR 握手错开
                    end
            R_RESP: begin
                        S_AXI_RVALID <= 1'b1;
                        if (S_AXI_RVALID & S_AXI_RREADY) begin
                            S_AXI_RVALID <= 1'b0;
                            r_state <= R_IDLE;
                        end
                    end
            endcase

            // ---- 状态锁存:写在 start 之后,同拍时引擎的 done/err 赢 ----
            if (done_i) begin done_q <= 1'b1; busy_q <= 1'b0; end
            if (err_i & ~err_i_d) err_q <= 1'b1;  // 只认上升沿:上一次挂着没落的 err 不算到这一次
            err_i_d <= err_i;
            if (berr_i) berr_q <= 1'b1;  // done 之后才回来的写响应也算这一次的;写在 start 之后,同拍时它赢
        end
    end

    assign in_base            = f_in_base;
    assign wt_base            = f_wt_base;
    assign out_base           = f_out_base;
    assign bn_base            = f_bn_base;
    assign resadd_base        = f_resadd_base;
    assign in_surface_stride  = f_in_surface_stride;
    assign in_line_stride     = f_in_line_stride;
    assign out_surface_stride = f_out_surface_stride;
    assign out_line_stride    = f_out_line_stride;
    assign chin               = f_chin;
    assign win                = f_win;
    assign hin                = f_hin;
    assign wout               = f_wout;
    assign hout               = f_hout;
    assign chout              = f_chout;
    assign effect_pixel       = f_effect_pixel;
    assign wt_size_bits       = f_wt_size_bits;
    assign chout_split_minus1 = f_chout_split_minus1;
    assign kx                 = f_kx;
    assign ky                 = f_ky;
    assign sx                 = f_sx;
    assign sy                 = f_sy;
    assign px                 = f_px;
    assign py                 = f_py;
    assign launch_dma_dat     = f_launch_dma_dat;
    assign launch_dma_wt      = f_launch_dma_wt;
    assign launch_buf_init    = f_launch_buf_init;
    assign launch_fsm_dat     = f_launch_fsm_dat;
    assign launch_fsm_wt      = f_launch_fsm_wt;
    assign launch_wdma        = f_launch_wdma;
    assign launch_bn          = f_launch_bn;
    assign launch_resadd      = f_launch_resadd;
    assign conv_relu          = f_conv_relu;
    assign ew_mode            = f_ew_mode;
    assign req_shift          = f_req_shift;
    assign pc_mode            = f_pc_mode;
    assign dma_wt_reuse       = f_dma_wt_reuse;
    assign dma_dat_reuse      = f_dma_dat_reuse;
    assign resadd_relu        = f_resadd_relu;
    assign bn_relu            = f_bn_relu;
    assign wt_rad_on          = f_wt_rad_on;

endmodule
