`include "ELEM_defines.vh"
//-----------------------------------------------------------------
// filter_s1_buf.v —— Filter 阶段 1 的行缓冲:收一片输入、做边沿填充和对齐,然后给卷积提供 21 个样本的读窗口,
//   并在每个输出点之后整体左移 1 个样本。由 filter_s1_top 例化(实例 u_s1_buf),不例化别的模块。
//
//   存储:line_buf[0 .. LB_LEN_PAD],每项一个 FP16 样本,全是触发器(不是 RAM)。
//         LB_LEN_PAD = 把 CONV1D_LINE_BUF_LEN 向上取到 TOUT 的整数倍。最顶上那一项 line_buf[LB_LEN_PAD]
//         不是寄存器,而是 x_last 的组合拷贝 —— 左移时从这里移入。
//
//   三个阶段:
//   ① 收数(start → 最后一拍)。rd_resp_rdy = linebuf_load_working,不反压。第 n 拍(wr_slot_now,从 0 数)
//      写进第 n 个「槽」= 样本 [n×TOUT, n×TOUT+TOUT-1]。本模块自己按突发数拍数(beat_cnt / burst_cnt),
//      一共收 Dat_In_Num_div_Tout 拍。mode 决定边沿怎么处理:
//        slice_pos = 1(首片):令 S = (Px + input_vld_start_index) >> LOG2_TOUT。第一拍到达时,槽 0..S-1 全部填成
//                       第一拍的 lane 0(左边沿复制),第一拍本身写进槽 S;之后的第 n 拍写进槽 n + S。
//        slice_pos = 2(末片):最后一拍到达时,下标 ≥ Dat_In_Num 的样本全部填成最后一个有效样本
//                       (最后一拍的第 (Dat_In_Num-1) mod TOUT 个 lane),同一个值存进 x_last。
//        其它值:原样写入。
//   ② 对齐(仅当 input_vld_start_index ≠ 0)。最后一拍之后,整条缓冲每拍左移 1 个样本,共移
//      input_vld_start_index 拍,然后才给 linebuf_load_done;为 0 时最后一拍握手的同拍就给。
//   ③ 读窗口(由 filter_s1_dat_fsm 驱动)。rd_dat_en 那一拍取 line_buf[rd_dat_addr × 21 + 0..20],下一拍出现在
//      dat_out,同时 dat_out_vld = 1。fsm_shift_en 为 1 的那一拍整条缓冲左移 1 个样本(移位优先于写入)。
//
//   x_last 只在末片的最后一拍更新,其余时间保持原值(复位后是 0)。
//
// ⚠ rd_dat_addr 的单位是「权重组」(一组 21 个样本),不是样本下标,也不是存储器地址。
// ⚠ 末突发的判定与读命令 u_s1_rdma(common_dma_rd)不一致:这里用 Dat_In_Num_div_Tout >> log2_AXI_BURST_LEN,rdma 用
//   (Dat_In_Num_div_Tout - 1) >> log2_AXI_BURST_LEN。拍数恰好是 AXI_BURST_LEN 的整数倍时两边差一个突发
//   (本模块会多等一个不存在的突发)。默认 AXI_BURST_LEN=128 而一片最多 CONV1D_LINE_BUF_LEN / TOUT 拍,
//   到不了这个条件;把 AXI_BURST_LEN 调小才可能碰到。未验证。
// ⚠ 输出口 linebuf_load_working 在模块外没有读者(模块内用它当 rd_resp_rdy),输入口 output_index 在模块内没有被读。
//   两个都是有意留着的:删掉它们行为不变,但综合网表会变
//   (单是 linebuf_load_working 从输出口改成内部寄存器,transformer 配置里本模块就差两千多个 LUT)。
//   记录见 docs/rtl-cleanup/2026-11-18/D-02_ElementWise.md 开头。
//-----------------------------------------------------------------

module filter_s1_buf
#(
    parameter TOUT      = 16,                     // 每拍 AXI 数据里的 FP16 个数(2 的幂;transformer bit 为 16)
    parameter LOG2_TOUT = $clog2(TOUT),              // log2(TOUT);除以 TOUT 都写成右移它
    parameter AXI_DW    = `MAX_DAT_DW * TOUT * `Tb,  // 一拍 AXI 数据的位宽 = TOUT 个 FP16
    // 行缓冲按 TOUT 像素分槽:槽数须向上取整,否则当 CONV1D_LINE_BUF_LEN 不是 TOUT 的整数倍
    // (如 264 对 Tout=16 → 16.5)时,生成循环 264/16=16 槽只覆盖 0..255,索引 256..263 永不写/移,
    // 残留 X 被左移链拉入有效区 → 数据错/卡死。取整后槽数*TOUT 覆盖全长(Tout=8 时 33*8=264,与不取整相同)。
    parameter LB_SLOTS                 = (`CONV1D_LINE_BUF_LEN + TOUT - 1) / TOUT,  // 槽数(一槽 = TOUT 个样本)= ceil(CONV1D_LINE_BUF_LEN / TOUT)
    parameter LB_LEN_PAD               = LB_SLOTS * TOUT,                           // 行缓冲样本数,取到 TOUT 的整数倍(transformer bit 为 288)
    parameter AXI_BURST_LEN            = `AXI_BURST_LEN,                            // 一个满突发的拍数;上层没传,取宏 `AXI_BURST_LEN
    parameter CONV1D_Tin               = `CONV1D_Tin,                               // 读窗口的样本数(21)
    parameter MAX_DAT_DW               = `MAX_DAT_DW,                               // 一个数据元素的位宽(FP16 = 16)
    parameter log2_AXI_BURST_LEN       = `log2_AXI_BURST_LEN,                       // 突发长度的 log2,也是包里「拍数-1」字段的位宽
    parameter log2_CONV1D_LINE_BUF_LEN = `log2_CONV1D_LINE_BUF_LEN,                 // rd_dat_addr、wr_slot_now 的位宽
    parameter log2_CONV1D_MAX_WT_NUM   = `log2_CONV1D_MAX_WT_NUM                    // 8;Px 和 first_start_point 的位宽
)
(
    input                                     clk,                    // 时钟
    input                                     rst_n,                  // 复位,低有效

    input                                     start,                  // 1 拍脉冲(S1 的 start),开始收数
    output reg                                linebuf_load_working,   // 模块外没有读者;留着是因为删掉会让综合映射结果变化(行为不变,但拿不到「网表相同」的证明)
    output                                    linebuf_load_done,      // 装好(含对齐移位)的单拍,启动两个 fsm

    input      [1:0]                          slice_pos,              // 片的位置:1 首片(左填充)/ 2 末片(右填充)/ 0、3 中间片(原样写)
    input      [log2_CONV1D_MAX_WT_NUM-1:0]   Px,                     // 首片左边沿填充样本数;与 input_vld_start_index 相加后按槽取整
    input      [32-1:0]                       Dat_In_Num,             // 本片有效样本数;末片时下标 ≥ 它的样本填成最后一个有效样本
    input      [32-1:0]                       Dat_In_Num_div_Tout,    // 一共收几拍
    input      [LOG2_TOUT-1:0]                input_vld_start_index,  // 装完后整条左移几个样本(0 = 不移)

    input                                     rd_resp_vld,            // MCIF 读响应(数据):有效
    input      [AXI_DW-1:0]                   rd_resp_pkt,            // 一拍 = TOUT 个 FP16 样本,lane j 进槽内第 j 项
    output                                    rd_resp_rdy,            // = linebuf_load_working,不反压
    output                                    rd_fifo_pop,            // 读响应握手那拍为 1,MCIF 据此归还 1 个读 credit

    input      [32-1:0]                       output_index,           // 没有被读;与 filter_s1_dat_fsm 的同名输出口一起留着,原因同上
    input                                     rd_dat_en,              // dat_fsm 每拍读一组窗口
    input      [log2_CONV1D_LINE_BUF_LEN-1:0] rd_dat_addr,            // 第几个权重组;窗口起点 = 它 × 21 个样本
    input                                     fsm_shift_en,           // 为 1 那拍整条左移 1 个样本(一个输出点读完)
    output reg                                dat_out_vld,            // = rd_dat_en 打一拍
    output reg [CONV1D_Tin*MAX_DAT_DW-1:0]    dat_out                 // 窗口里的 21 个 FP16 样本,第 k 个在 [16k+:16]

);
assign rd_fifo_pop = rd_resp_vld & rd_resp_rdy;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        linebuf_load_working <= 1'b0;
    else
        if (start)
            linebuf_load_working <= 1'b1;
        else
            if (linebuf_load_done)
                linebuf_load_working <= 1'b0;

////////////////////////////////////////////////////////////////////////////
wire [log2_AXI_BURST_LEN-1:0] cmd_length_minus1;
reg  [log2_AXI_BURST_LEN-1:0] beat_cnt;
wire                          beat_cnt_will_update_now = rd_resp_vld & rd_resp_rdy;
wire                          beat_cnt_is_max_now = (beat_cnt == cmd_length_minus1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        beat_cnt <= 0;
    else
        if (beat_cnt_will_update_now)
        begin
            if (beat_cnt_is_max_now)
                beat_cnt <= 0;
            else
                beat_cnt <= beat_cnt + 1;
        end

reg  [32-log2_AXI_BURST_LEN-1:0] burst_cnt;
wire                             burst_cnt_will_update_now = beat_cnt_will_update_now & beat_cnt_is_max_now;
wire                             burst_cnt_is_max_now = (burst_cnt == (Dat_In_Num_div_Tout >> log2_AXI_BURST_LEN));
always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        burst_cnt <= 0;
    end
    else
    begin
        if (burst_cnt_will_update_now)
        begin
            if (burst_cnt_is_max_now)
            begin
                burst_cnt <= 0;
            end
            else
            begin
                burst_cnt <= burst_cnt + 1;
            end
        end
    end
wire dat_rx_done = burst_cnt_will_update_now & burst_cnt_is_max_now;
assign cmd_length_minus1 = (burst_cnt_is_max_now ? (Dat_In_Num_div_Tout[log2_AXI_BURST_LEN-1:0] - 1) : (AXI_BURST_LEN - 1));
assign rd_resp_rdy = linebuf_load_working;

///////////////////////////////// shift line buf ////////////////////////////////////
wire shift_start = dat_rx_done & (input_vld_start_index != 0);
reg  shift_working;
wire shift_done;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        shift_working <= 1'b0;
    else
        if (shift_start)
            shift_working <= 1'b1;
        else
            if (shift_done)
                shift_working <= 1'b0;

reg  [log2_AXI_BURST_LEN-1:0] shift_cnt;
wire                          shift_cnt_will_update_now = shift_working & (input_vld_start_index != 0);
wire                          shift_cnt_is_max_now = (shift_cnt == input_vld_start_index - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        shift_cnt <= 0;
    else
        if (shift_cnt_will_update_now)
        begin
            if (shift_cnt_is_max_now)
                shift_cnt <= 0;
            else
                shift_cnt <= shift_cnt + 1;
        end

assign shift_done = ( ((input_vld_start_index != 0) & shift_cnt_will_update_now & shift_cnt_is_max_now) |
                      ((input_vld_start_index == 0) & dat_rx_done                              ) );

wire align_shift_en = shift_working & (input_vld_start_index != 0);
assign linebuf_load_done = ( ((input_vld_start_index != 0) & shift_done) | ((input_vld_start_index == 0) & dat_rx_done) );

///////////////////////////////// write line buf ////////////////////////////////////

wire input_vld = rd_resp_vld & rd_resp_rdy;
wire first_Tout_input_now = (slice_pos == 2'd1) & input_vld & (burst_cnt == 0) & (beat_cnt == 0);
wire last_Tout_input_now = (slice_pos == 2'd2) & input_vld & burst_cnt_is_max_now & beat_cnt_is_max_now;

// buffer 容量取整到 LB_LEN_PAD(>=CONV1D_LINE_BUF_LEN),顶端 x_last 哨兵放在 LB_LEN_PAD。
reg  [MAX_DAT_DW-1:0]               line_buf[LB_LEN_PAD:0];
wire [log2_CONV1D_LINE_BUF_LEN-1:0] wr_slot_now = burst_cnt * AXI_BURST_LEN + beat_cnt;
wire [log2_CONV1D_MAX_WT_NUM-1:0]   first_start_point = Px + input_vld_start_index;

// Tout 档位适配:x_last = 末片最后一个有效样本(右边沿 pad 值)。
//   不能固定取顶 lane(TOUT-1):那只在 (Dat_In_Num-1)%TOUT==TOUT-1 时对。
//   T8:(232-1)%8=7、T16:(208-1)%16=15 恰好是顶 lane;
//   T32:(208-1)%32=15 ≠ 31,顶 lane 是越界的无效数据 → 右 pad 错 → 末片尾部输出错。
//   通式:取 lane = (Dat_In_Num-1) & (TOUT-1)(TOUT 为 2 的幂)。
wire [LOG2_TOUT-1:0]  last_valid_lane = (Dat_In_Num - 1) & (TOUT - 1);
reg  [MAX_DAT_DW-1:0] x_last;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        x_last <= 0;
    else
        if (last_Tout_input_now)
            x_last <= rd_resp_pkt[MAX_DAT_DW*last_valid_lane+:MAX_DAT_DW];

always @(*)  line_buf[LB_LEN_PAD] = x_last;

genvar i, j;
generate
    for (i = 0; i < LB_SLOTS; i = i + 1)
    begin:index
        for (j = 0; j < TOUT; j = j + 1)
        begin:tout
            always @(posedge clk)
            begin
                if (fsm_shift_en | align_shift_en)
                    line_buf[i*TOUT+j] <= line_buf[i*TOUT+j+1];
                else
                    case (slice_pos)
                        2'd1:
                                if (first_Tout_input_now)
                                    begin
                                        if (i < (first_start_point >> LOG2_TOUT))
                                            line_buf[i*TOUT+j] <= rd_resp_pkt[MAX_DAT_DW-1:0];
                                        else
                                            if (i == (first_start_point >> LOG2_TOUT))
                                                line_buf[i*TOUT+j] <= rd_resp_pkt[MAX_DAT_DW*j+:MAX_DAT_DW];
                                    end
                                else
                                    if ( (i == wr_slot_now + (first_start_point >> LOG2_TOUT)) & input_vld )
                                        line_buf[i*TOUT+j] <= rd_resp_pkt[MAX_DAT_DW*j+:MAX_DAT_DW];

                        2'd2:
                                if (last_Tout_input_now)
                                    begin
                                        if (i * TOUT + j >= Dat_In_Num)
                                            // 右 pad 取真正最后有效样本的 lane(同 x_last),非固定顶 lane
                                            line_buf[i*TOUT+j] <= rd_resp_pkt[MAX_DAT_DW*last_valid_lane+:MAX_DAT_DW];
                                        else
                                            if ( (i == wr_slot_now) & input_vld  )
                                                line_buf[i*TOUT+j] <= rd_resp_pkt[MAX_DAT_DW*j+:MAX_DAT_DW];
                                    end
                                else
                                    if ( (i == wr_slot_now) & input_vld )
                                        line_buf[i*TOUT+j] <= rd_resp_pkt[MAX_DAT_DW*j+:MAX_DAT_DW];

                        default:
                                if ( (i == wr_slot_now) & input_vld )
                                    line_buf[i*TOUT+j] <= rd_resp_pkt[MAX_DAT_DW*j+:MAX_DAT_DW];
                    endcase
            end
        end
    end
endgenerate

///////////////////////////////// read line buf ////////////////////////////////////

wire [log2_CONV1D_LINE_BUF_LEN-1:0] rd_sample_base = rd_dat_addr * CONV1D_Tin;
genvar k;
generate
    for (k = 0; k < CONV1D_Tin; k = k + 1)
    begin:out_index

        always @(posedge clk)
        begin
            if (rd_dat_en)
                dat_out[MAX_DAT_DW*k+:MAX_DAT_DW] <= line_buf[rd_sample_base+k];
        end
    end
endgenerate


always @(posedge clk or negedge rst_n)
    if (~rst_n)
        dat_out_vld <= 0;
    else
        dat_out_vld <= rd_dat_en;

endmodule
