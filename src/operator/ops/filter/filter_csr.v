// filter_csr.v -- filter 的控制寄存器文件(由 scripts/gen_csr.py 从 scripts/csr/specs/filter.json 生成,不要手改)。
//   一维信号滤波(21 抽头卷积 + 平方累加 + 峰值检测),输入一片一片地喂;三个阶段是三个子功能。寄存器用信号处理的说法(CSR v2)。
//
// 布局(规则见 docs/算子重构-模板与路线.md §3;每个字段的含义见 docs/csr/filter_csr.md):
//   reg0  0x00 CTRL   [0]start(写 1 出一拍 start,读回 0) [7:4]subfunc;子功能号不在表里 -> 不起跑,err=1
//   reg1  0x04 STATUS [0]done [1]err [2]busy [3]berr;done / err / berr 只有 start 清;berr = 这次 start 以来主口的读 / 写响应出过错
//   reg2  0x08 ID     [7:0]op_code=4(filter) [15:8]version=2 [31:16]FMT_SET
//   reg3  0x0C CYCLES busy 期间的时钟数,start 清零
//   reg4  0x10 FMT    [3:0]act_fmt [7:4]wt_fmt [11:8]out_fmt;起跑时格式不在 FMT_SET_* 里 -> 不起跑,err=1
//   起跑检查 start_ok_i 为 0 -> 同样不起跑,err=1。start_ok_i 的含义:S0、S1:tap_groups 在 1 … 抽头缓冲深度(默认 8 组);S1:in_len 在 1 … 行缓冲长度(transformer bit 288)、out_len 在 1 … 512(平方累加缓冲)。为 0 时循环收不了尾或地址越界,超过缓冲时写地址截位盖掉前面的。S2 不查
//   reg16 0x40 addr   taps_base[31:0]
//   reg17 0x44 addr   in_base[31:0]
//   reg18 0x48 addr   out_base[31:0]
//   reg19 0x4C addr   hits_base[31:0]
//   reg32 0x80 shape  in_len[31:0]
//   reg33 0x84 shape  out_len[31:0]
//   reg34 0x88 shape  pad_left[7:0]
//   reg35 0x8C shape  tap_groups[7:0]
//   reg48 0xC0 mode   threshold[19:0]
//   reg49 0xC4 mode   slice_pos[1:0] valid_start[6:2]
//   其余偏移读 0、写无效;窗口内 0x100 以上(偏移 [WIN_AW-1:8] 不为 0)同样按映射外处理。
//
// AXI-Lite:地址握手与响应错开一拍(common_axi_lite_xbar_1ton 的隐含约定,原因见那个文件的文件头);
//   WSTRB 忽略,一律整字写。
module filter_csr #(
    parameter [15:0] FMT_SET_ACT = 16'h0004,  // 本实例支持的激活格式掩码(位号见 common/fmt/acc_fmt.vh)
    parameter [15:0] FMT_SET_WT  = 16'h0004,  // 权重格式掩码
    parameter [15:0] FMT_SET_OUT = 16'h0004,  // 输出格式掩码
    parameter        WIN_AW      = 18        // 窗口内偏移的位数(控制互联每窗 256 KB);[WIN_AW-1:8] 不为 0 = 映射外
) (
    input             clk,            // 时钟
    input             rst_n,          // 复位,低有效

    // ---- AXI-Lite 从口 ----
    input             S_AXI_AWVALID,  // 写地址有效
    output reg        S_AXI_AWREADY,  // AW 与 W 同拍有效的下一拍高一拍
    input      [31:0] S_AXI_AWADDR,   // 窗口内偏移;[7:2] = 寄存器号
    input      [31:0] S_AXI_WDATA,    // 写数据
    input             S_AXI_WVALID,   // 写数据有效
    output reg        S_AXI_WREADY,   // 与 AWREADY 同拍
    input      [3:0]  S_AXI_WSTRB,    // 忽略
    output     [1:0]  S_AXI_BRESP,    // 恒 OKAY
    output reg        S_AXI_BVALID,   // AWREADY 的下一拍起拉高,等 BREADY
    input             S_AXI_BREADY,   // 写响应就绪
    input             S_AXI_ARVALID,  // 读地址有效
    output reg        S_AXI_ARREADY,  // 收到 ARVALID 的下一拍高一拍
    input      [31:0] S_AXI_ARADDR,   // 窗口内偏移;[7:2] = 寄存器号
    output reg [31:0] S_AXI_RDATA,    // 读数据
    output     [1:0]  S_AXI_RRESP,    // 恒 OKAY
    output reg        S_AXI_RVALID,   // ARREADY 的下一拍起拉高,等 RREADY
    input             S_AXI_RREADY,   // 读数据就绪

    // ---- 控制与状态 ----
    output reg        start,          // 一拍脉冲
    output     [3:0]  subfunc,        // CTRL[7:4]
    output     [3:0]  act_fmt,        // FMT[3:0]
    output     [3:0]  wt_fmt,         // FMT[7:4]
    output     [3:0]  out_fmt,        // FMT[11:8]
    input             done_i,         // 引擎 done 脉冲
    input             err_i,          // 引擎出错(电平或脉冲都行;上升沿锁存,读 STATUS 时再或上电平)
    input             berr_i,         // 主口的读 / 写响应出错(R 或 B 握手那一拍 RESP[1] = 1);锁存进 STATUS.berr,下一次 start 清
    output            done_o,         // STATUS.done 的电平(给顶层做中断的边沿检测)
    input             start_ok_i,     // 起跑前的配置检查,0 = 不起跑、置 err:S0、S1:tap_groups 在 1 … 抽头缓冲深度(默认 8 组);S1:in_len 在 1 … 行缓冲长度(transformer bit 288)、out_len 在 1 … 512(平方累加缓冲)。为 0 时循环收不了尾或地址越界,超过缓冲时写地址截位盖掉前面的。S2 不查
    output     [3:0]  start_subfunc,  // 这次写 CTRL 的子功能号(组合,= WDATA[7:4]),给 start_ok_i 按子功能分情况用

    // ---- 配置字段(电平,直接送引擎) ----
    output     [31:0] taps_base,      // reg16[31:0]
    output     [31:0] in_base,        // reg17[31:0]
    output     [31:0] out_base,       // reg18[31:0]
    output     [31:0] hits_base,      // reg19[31:0]
    output     [31:0] in_len,         // reg32[31:0]
    output     [31:0] out_len,        // reg33[31:0]
    output     [7:0]  pad_left,       // reg34[7:0]
    output     [7:0]  tap_groups,     // reg35[7:0]
    output     [19:0] threshold,      // reg48[19:0]
    output     [1:0]  slice_pos,      // reg49[1:0]
    output     [4:0]  valid_start     // reg49[6:2]
);
    assign S_AXI_BRESP = 2'b00;
    assign S_AXI_RRESP = 2'b00;

    localparam [7:0]  OP_CODE = 8'd4;
    localparam [7:0]  VERSION = 8'd2;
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
    reg [31:0] f_taps_base;  // reg16[31:0]
    reg [31:0] f_in_base;  // reg17[31:0]
    reg [31:0] f_out_base;  // reg18[31:0]
    reg [31:0] f_hits_base;  // reg19[31:0]
    reg [31:0] f_in_len;  // reg32[31:0]
    reg [31:0] f_out_len;  // reg33[31:0]
    reg [7:0]  f_pad_left;  // reg34[7:0]
    reg [7:0]  f_tap_groups;  // reg35[7:0]
    reg [19:0] f_threshold;  // reg48[19:0]
    reg [1:0]  f_slice_pos;  // reg49[1:0]
    reg [4:0]  f_valid_start;  // reg49[6:2]

    assign subfunc = subfunc_q;
    assign act_fmt = fmt_q[3:0];
    assign wt_fmt  = fmt_q[7:4];
    assign out_fmt = fmt_q[11:8];
    assign done_o  = done_q;
    // 起跑那一刻用【这次写进来之前】的 FMT 判格式;CTRL 与 FMT 不在同一个寄存器,不会同拍写
    wire fmt_ok = FMT_SET_ACT[fmt_q[3:0]] & FMT_SET_WT[fmt_q[7:4]] & FMT_SET_OUT[fmt_q[11:8]];
    // 子功能号要在表里(这次 CTRL 写进来的 [7:4]):0 s0, 1 s1, 2 s2
    localparam [15:0] SUBFUNC_SET = 16'h0007;
    wire sf_ok = SUBFUNC_SET[S_AXI_WDATA[7:4]];
    assign start_subfunc = S_AXI_WDATA[7:4];  // 起跑检查按这次的子功能分情况(subfunc 端口写 CTRL 那一拍还是旧值)
    // 配置检查(start_ok_i,引擎组合给出):S0、S1:tap_groups 在 1 … 抽头缓冲深度(默认 8 组);S1:in_len 在 1 … 行缓冲长度(transformer bit 288)、out_len 在 1 … 512(平方累加缓冲)。为 0 时循环收不了尾或地址越界,超过缓冲时写地址截位盖掉前面的。S2 不查
    wire start_ok = fmt_ok & sf_ok & start_ok_i;
    // 一次写被收下的那一拍(地址 + 数据同拍有效、本拍还没回 READY)
    wire w_accept = (w_state == W_IDLE) & S_AXI_AWVALID & S_AXI_WVALID & ~S_AXI_AWREADY;

    always @(posedge clk or negedge rst_n) begin
        if (~rst_n) begin
            S_AXI_AWREADY <= 1'b0; S_AXI_WREADY <= 1'b0; S_AXI_BVALID <= 1'b0;
            S_AXI_ARREADY <= 1'b0; S_AXI_RVALID <= 1'b0; S_AXI_RDATA <= 32'b0;
            w_state <= W_IDLE; r_state <= R_IDLE;
            start <= 1'b0; subfunc_q <= 4'd0; fmt_q <= FMT_RESET;
            done_q <= 1'b0; err_q <= 1'b0; busy_q <= 1'b0; berr_q <= 1'b0; cycles_q <= 32'd0; err_i_d <= 1'b0;
            f_taps_base <= 32'd0;
            f_in_base <= 32'd0;
            f_out_base <= 32'd0;
            f_hits_base <= 32'd0;
            f_in_len <= 32'd0;
            f_out_len <= 32'd0;
            f_pad_left <= 8'd0;
            f_tap_groups <= 8'd0;
            f_threshold <= 20'd0;
            f_slice_pos <= 2'd0;
            f_valid_start <= 5'd0;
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
                        6'd16: f_taps_base <= S_AXI_WDATA;
                        6'd17: f_in_base <= S_AXI_WDATA;
                        6'd18: f_out_base <= S_AXI_WDATA;
                        6'd19: f_hits_base <= S_AXI_WDATA;
                        6'd32: f_in_len <= S_AXI_WDATA;
                        6'd33: f_out_len <= S_AXI_WDATA;
                        6'd34: f_pad_left <= S_AXI_WDATA[7:0];
                        6'd35: f_tap_groups <= S_AXI_WDATA[7:0];
                        6'd48: f_threshold <= S_AXI_WDATA[19:0];
                        6'd49: begin
                                  f_slice_pos <= S_AXI_WDATA[1:0];
                                  f_valid_start <= S_AXI_WDATA[6:2];
                              end
                        default: ;                    // 只读、保留:写无效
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
                        6'd16: S_AXI_RDATA <= f_taps_base;
                        6'd17: S_AXI_RDATA <= f_in_base;
                        6'd18: S_AXI_RDATA <= f_out_base;
                        6'd19: S_AXI_RDATA <= f_hits_base;
                        6'd32: S_AXI_RDATA <= f_in_len;
                        6'd33: S_AXI_RDATA <= f_out_len;
                        6'd34: S_AXI_RDATA <= {24'd0, f_pad_left};
                        6'd35: S_AXI_RDATA <= {24'd0, f_tap_groups};
                        6'd48: S_AXI_RDATA <= {12'd0, f_threshold};
                        6'd49: S_AXI_RDATA <= {25'd0, f_valid_start, f_slice_pos};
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

    assign taps_base   = f_taps_base;
    assign in_base     = f_in_base;
    assign out_base    = f_out_base;
    assign hits_base   = f_hits_base;
    assign in_len      = f_in_len;
    assign out_len     = f_out_len;
    assign pad_left    = f_pad_left;
    assign tap_groups  = f_tap_groups;
    assign threshold   = f_threshold;
    assign slice_pos   = f_slice_pos;
    assign valid_start = f_valid_start;

endmodule
