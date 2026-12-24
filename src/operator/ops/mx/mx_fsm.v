`include "mx_fmt.vh"

//=================================================================
// mx_fsm —— GEMM 的 MX 档(MX 矩阵 × 向量)的控制:锁存配置、起跑、按 token 组 / 行 / 拍给读响应排序,出 done / err / ierr。
//   上级:mx_shell(实例 u_fsm)。下级:无。参数:WT_FMT_SET(编进来的权重格式;随它变的位宽见 mx_fmt.vh)、ROWS(阵列行数 = 一组最多几个 token)。
//
//   起跑:start 那拍(且不忙)检查配置;不合法置 err、不启动,done 永远不来。合法就锁存全部配置、busy 置 1,
//     再过两拍出一拍 go(第一拍算 wt_beats = N·RB,第二拍它才稳定);go 同拍清零各层的计数器,读请求从下一拍开始发。
//   约束:K 是 64 的倍数且 64 <= K <= 2^KMAX_LOG2(缺省 8192;MXFP6 是 128 的倍数;RD_DW = 512 时 MXFP4 / NVFP4 也是 128 的倍数);N 是 16 的倍数且 16 <= N <= 0xFFFF0;
//     三个首地址和四个步长都 32 字节对齐(RD_DW = 512 时权重流首地址 64 字节对齐),不对齐时起跑检查拒绝:
//     读突发到 4 KB 边界的拍数只看地址的 [11:5],不对齐时一笔连续读会跨页(formal 的对拍 s_unaltok 覆盖这一点)。
//
//   读响应按请求的次序回来,本模块记住每一拍属于哪儿(phase_act / phase_wt 由 mx_dma_rd 用来给 rd_resp_rdy):
//     token 按 ROWS 个一组(最后一组可以不满)。一组 = 先每个 token 的 K/16 拍激活(phase_act,mx_core_quant 量化进
//     激活缓存的第 act_slot 行,一个 token 收完给一次 act_done),再 N 行权重(phase_wt),整个权重流一组只读一遍;
//     一行权重 = SB 个缩放拍 + DB 个数据拍,RB = SB + DB:
//       MXINT8 SB = ceil(K/1024)、DB = K/32;MXFP4 SB = ceil(K/1024)、DB = K/64;NVFP4 SB = ceil(K/512)、DB = K/64
//       (NVFP4 的块缩放每 16 个元素一个字节,一拍 32 个字节只管 512 个元素);MXFP6 E2M3 SB = ceil(K/1024)、DB = 3K/128
//       (128 个 6 位元素放 3 拍)。
//     row = 行号,rbc = 行内拍号;rbc < SB 的是缩放拍(给 mx_core_scale),其余是数据拍(给 mx_core_mac)。
//     RD_DW = 512(一拍读 512 位):缩放拍还是 SB 拍(每拍只用低 256 位),数据拍两个 256 位的半拍并成一拍,DB 减半
//     (DB 一定是偶数:字节格式 K/32、K 是 64 的倍数;4 位格式 K/64,起跑检查要求 K 是 128 的倍数);
//     MXFP6 两组(8 块、6 个 256 位拍)一个 512 位三拍组,组数是奇数时打包脚本补一个全 0 的组:DB = 3·⌈K/256⌉。
//     dat_idx 是 512 位拍的拍号,mx_shell 把它变成两个半拍的号 2·dat_idx、2·dat_idx + 1。
//     tok_next(一拍,mx_core_quant 从第 0 块重新量化):组内还有 token 时在 act_done 那拍;
//     最后一行的最后一拍收下、后面还有组时在那一拍(回到 phase_act)。最后一组的权重流收完就空闲。
//   done:整个调用的最后一笔写(nonposted)的完成脉冲 wr_rsp_complete 的下一拍,一拍;同时 busy 清 0。
//   ierr:内部一致性错(tmax FIFO 空读 / 溢出、移位量为负),只为调试;go 清,电平。
//
//   文件结构:1. 配置锁存、起跑、派生量  2. 读响应的阶段与行 / 拍计数  3. 当前权重拍的位置  4. done 与 ierr
//=================================================================
module mx_fsm
#(
    parameter [15:0] WT_FMT_SET = 16'h1080,                  // 编进来的权重格式:MXINT8 | MXFP4
    parameter        ROWS       = 1,                        // 阵列行数
    parameter        KMAX_LOG2  = 13,                       // K 的上限 2^KMAX_LOG2(激活缓存的容量,11..15;缺省 8192)
    parameter        RD_DW      = 256,                      // 一拍读几位:256,或 512(数据拍两个半拍并成一拍)
    parameter        RW         = (ROWS > 1) ? $clog2(ROWS) : 1,  // 行号位宽
    parameter        KW         = KMAX_LOG2 + 1,            // K 的位数(派生,不要改)
    parameter        BW         = KMAX_LOG2 - 4,            // 块号 / 行内拍号的位数:K/32 块,一行最多 K/32 + K/1024(NVFP4 K/512)拍(派生)
    parameter        AW         = KMAX_LOG2 - 3             // 一个 token 的激活拍数 K/16 的位数(派生)
)
(
    input                                clk,              // 算子时钟
    input                                rst_n,            // 异步复位,低有效

    // ---- 配置(来自 mx_csr 的寄存器电平,start 那拍锁存)----
    input                                start,            // 一拍脉冲;busy 期间来的 start 被忽略
    input      [31:0]                    act_base,         // 激活(FP16)首地址
    input      [31:0]                    wt_base,          // 权重流首地址
    input      [31:0]                    out_base,         // 输出(FP16)首地址
    input      [31:0]                    act_gstride,      // 激活相邻两组(16 个通道)的字节距离;32 = 连续
    input      [31:0]                    act_tstride,      // 激活相邻两个 token 的字节距离
    input      [31:0]                    out_gstride,      // 输出相邻两组的字节距离
    input      [31:0]                    out_tstride,      // 输出相邻两个 token 的字节距离
    input      [31:0]                    K,                // 归约长度(一行的权重个数):64 的倍数,64..2^KMAX_LOG2
    input      [31:0]                    N,                // 输出个数(行数):16 的倍数,>= 16
    input      [`MX_FW(WT_FMT_SET)-1:0]  fmt,              // 格式旗标(mx_fmt.vh):[0] 是 MXINT8,NVFP4 / MXFP6 各一位(编进时才有)
    input      [15:0]                    NT,               // token 数,0 当 1
    output reg                           done,             // 一拍脉冲:最后一笔写的完成响应回来的下一拍
    output reg                           err,              // 配置不合法(电平,下次被接受的 start 清)
    output reg                           ierr,             // 内部一致性错(电平,go 清;只为调试)

    // ---- 锁存后的配置与派生量 → 各层 ----
    output                               go,               // 一拍:本次调用开始,各层清零计数器
    output reg [`MX_FW(WT_FMT_SET)-1:0]  cfg_fmt,          // 锁存的格式旗标
    output reg [31:0]                    cfg_act_base,     // 激活首地址
    output reg [31:0]                    cfg_wt_base,      // 权重流首地址
    output reg [31:0]                    cfg_out_base,     // 输出首地址
    output reg [31:0]                    cfg_act_gstride,  // 激活组距
    output reg [31:0]                    cfg_act_tstride,  // 激活 token 距
    output reg [31:0]                    cfg_out_gstride,  // 输出组距
    output reg [31:0]                    cfg_out_tstride,  // 输出 token 距
    output reg [15:0]                    cfg_nt,           // token 数(>= 1)
    output     [BW-1:0]                  nblk,             // K/32 = 一个 token 的块数(<= 2^(KMAX_LOG2-5))
    output     [AW-1:0]                  act_beats,        // 一个 token 的激活拍数 = K/16
    output reg [31:0]                    wt_beats,         // 整个权重流的拍数 = N·RB(go 那拍已稳定)
    output     [15:0]                    out_beats,        // 一个 token 的输出拍数 = N/16

    // ---- 读响应的阶段 ----
    output                               phase_act,        // 现在回来的读响应是激活拍
    output                               phase_wt,         // 现在回来的读响应是权重拍
    input                                act_done,         // mx_core_quant:这个 token 的最后一块量化完(一拍)
    input                                wt_hs,            // mx_dma_rd:收下一个权重拍
    output                               tok_next,         // 一拍:下一个 token 的激活要来了(组内的下一个,或下一组的第一个)
    output     [RW-1:0]                  act_slot,         // 正在收激活的 token 是组里第几个(写激活缓存的哪一行)

    // ---- 正在 rd_resp_pkt 上的权重拍是哪一拍(组合)----
    output                               scl_take,         // 收下一个缩放拍(= wt_hs 且是缩放拍)
    output                               scl_first,        // 是这一行的第一个缩放拍
    output                               scl_last,         // 是这一行的最后一个缩放拍
    output     [`MX_SIW(WT_FMT_SET, KMAX_LOG2)-1:0] scl_idx,          // 缩放拍号(0..SB-1)
    output                               dat_take,         // 收下一个数据拍(= wt_hs 且是数据拍)
    output                               dat_first,        // 是这一行的第一个数据拍
    output     [BW-1:0]                  dat_idx,          // 数据拍号(0..DB-1)
    output                               row_end,          // 是这一行的最后一拍
    output                               row_odd,          // 行号是奇数(tbuf 按行号奇偶双缓冲)

    // ---- 一致性检查 ----
    input                                tm_err,           // mx_core_scale:tmax FIFO 空读或溢出(一拍)
    input                                shift_neg,        // mx_core_mac:移位量为负(一拍)

    // ---- 写回完成 ----
    input                                wr_rsp_complete   // nonposted 那一笔(整个调用的最后一笔)写完成的脉冲
);

//=== 1. 配置锁存、起跑、派生量 ===============================================
localparam HAS_NV = `MX_HAS_NV(WT_FMT_SET);
localparam HAS_F6 = `MX_HAS_F6(WT_FMT_SET);
localparam FW     = `MX_FW(WT_FMT_SET);
localparam FB_NV  = `MX_FB_NV(WT_FMT_SET);
localparam FB_F6  = `MX_FB_F6(WT_FMT_SET);
localparam HAS_F8 = `MX_HAS_F8(WT_FMT_SET);
localparam HAS_M8 = `MX_HAS_M8(WT_FMT_SET);
localparam FB_F8  = `MX_FB_F8(WT_FMT_SET);
localparam FB_M8  = `MX_FB_M8(WT_FMT_SET);
localparam HAS_M5 = `MX_HAS_M5(WT_FMT_SET);
localparam FB_M5  = `MX_FB_M5(WT_FMT_SET);
localparam SIW    = `MX_SIW(WT_FMT_SET, KMAX_LOG2);
localparam SBW    = SIW + 1;  // SB 的位数(SB <= 8,编进 NVFP4 时 <= 16)

reg [KW-1:0] cfg_k;
reg [19:0] cfg_n;
reg        busy;
reg [1:0]  go_sr;  // start 被接受后第 2 拍出 go:第 1 拍算 wt_beats

wire           cfg_i8 = cfg_fmt[0];                // 这次调用的权重是 MXINT8
wire           cfg_nv = HAS_NV & cfg_fmt[FB_NV];   // 这次调用的权重是 NVFP4(没编进 NVFP4 时恒 0)
wire           cfg_f8 = HAS_F8 & cfg_fmt[FB_F8];   // 这次调用的权重是 FP8 E4M3 按通道(没编进时恒 0)
wire           cfg_m8 = HAS_M8 & cfg_fmt[FB_M8];   // 这次调用的权重是 MXFP8 E4M3(没编进时恒 0)
wire           cfg_m5 = HAS_M5 & cfg_fmt[FB_M5];   // 这次调用的权重是 MXFP8 E5M2(没编进时恒 0)
wire           cfg_b8 = cfg_i8 | cfg_f8 | cfg_m8 | cfg_m5;  // 元素一个字节:数据拍 K/32
wire [SBW-1:0] sb_x;                               // 块缩放的拍数(OCP MX ⌈K/1024⌉,NVFP4 ⌈K/512⌉)
wire [SBW-1:0] sb;                                 // 一行的缩放拍数 SB:FP8 按通道只有一拍(FP32 行缩放)
generate
    if (HAS_NV)
    begin: g_sb_nv
        assign sb_x = cfg_nv ? (cfg_k + 511) >> 9 : (cfg_k + 1023) >> 10;
    end
    else
    begin: g_sb_mx
        assign sb_x = (cfg_k + 1023) >> 10;
    end
endgenerate
assign sb = cfg_f8 ? {{(SBW-1){1'b0}}, 1'b1} : sb_x;
wire [BW-1:0] db_raw;  // 一行的 256 位数据拍数
wire [BW-1:0] db;      // 一行的数据拍数 DB(RD_DW = 512 时是 db_raw / 2)
wire       cfg_bad;  // 起跑时的配置不合法
generate
    if (HAS_F6)
    begin: g_db_f6
        wire cfg_f6 = cfg_fmt[FB_F6];  // 这次调用的权重是 MXFP6
        wire fmt_f6 = fmt[FB_F6];      // 起跑那拍的格式是 MXFP6
        assign db_raw  = cfg_b8 ? cfg_k[KW-1:5] : cfg_f6 ? {1'b0, cfg_k[KW-1:7], 1'b0} + {2'b0, cfg_k[KW-1:7]} : {1'b0, cfg_k[KW-1:6]};
        assign cfg_bad = (K == 32'd0) | (K[5:0] != 6'd0) | (K > (32'd1 << KMAX_LOG2)) | (N == 32'd0) | (N[3:0] != 4'd0) | (N > 32'h000FFFF0)
                       | (fmt_f6 & K[6]);
    end
    else
    begin: g_db_mx
        assign db_raw  = cfg_b8 ? cfg_k[KW-1:5] : {1'b0, cfg_k[KW-1:6]};
        assign cfg_bad = (K == 32'd0) | (K[5:0] != 6'd0) | (K > (32'd1 << KMAX_LOG2)) | (N == 32'd0) | (N[3:0] != 4'd0) | (N > 32'h000FFFF0);
    end
endgenerate
//   RD_DW = 512:4 位格式(起跑那拍的格式不是字节格式)的 K 必须是 128 的倍数,数据拍才凑得成整的 512 位拍
wire fmt_b8 = fmt[0] | (HAS_F8 & fmt[FB_F8]) | (HAS_M8 & fmt[FB_M8]) | (HAS_M5 & fmt[FB_M5]);  // 起跑那拍的格式是字节格式
wire cfg_bad_dw = (RD_DW == 512) & ~fmt_b8 & K[6];
//   地址和步长的对齐:读写的突发长度按 32 字节一拍、4 KB 边界按地址 [11:5] 算,低 5 位不为 0 时一笔突发会跨页
wire cfg_bad_al = (|act_base[4:0]) | (|wt_base[4:0]) | (|out_base[4:0]) | (|act_gstride[4:0]) | (|act_tstride[4:0])
                | (|out_gstride[4:0]) | (|out_tstride[4:0]) | ((RD_DW == 512) & wt_base[5]);
wire [BW-1:0] k256 = (cfg_k + 255) >> 8;  // MXFP6 在 512 位时:两组一个三拍组,⌈K/256⌉ 个
wire          db_f6 = HAS_F6 & cfg_fmt[FB_F6];
assign db = (RD_DW != 512) ? db_raw : db_f6 ? {k256[BW-2:0], 1'b0} + k256 : {1'b0, db_raw[BW-1:1]};
wire [BW-1:0] rb = {{(BW-SBW){1'b0}}, sb} + db;  // 一行的拍数 RB(K = 8192 时 <= 264)

assign nblk      = cfg_k[KW-1:5];
assign act_beats = cfg_k[KW-1:4];
assign out_beats = cfg_n[19:4];
assign go        = go_sr[1];

always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        busy            <= 1'b0;
        err             <= 1'b0;
        go_sr           <= 2'b0;
        cfg_act_base    <= 0;
        cfg_wt_base     <= 0;
        cfg_out_base    <= 0;
        cfg_act_gstride <= 0;
        cfg_act_tstride <= 0;
        cfg_out_gstride <= 0;
        cfg_out_tstride <= 0;
        cfg_k           <= 0;
        cfg_n           <= 0;
        cfg_fmt         <= {FW{1'b0}};
        cfg_nt          <= 0;
        wt_beats        <= 0;
    end
    else
    begin
        go_sr <= {go_sr[0], 1'b0};
        if (start & ~busy)
        begin
            if (cfg_bad | cfg_bad_dw | cfg_bad_al)
                err <= 1'b1;
            else
            begin
                err             <= 1'b0;
                busy            <= 1'b1;
                go_sr[0]        <= 1'b1;
                cfg_act_base    <= act_base;
                cfg_wt_base     <= wt_base;
                cfg_out_base    <= out_base;
                cfg_act_gstride <= act_gstride;
                cfg_act_tstride <= act_tstride;
                cfg_out_gstride <= out_gstride;
                cfg_out_tstride <= out_tstride;
                cfg_k           <= K[KW-1:0];
                cfg_n           <= N[19:0];
                cfg_fmt         <= fmt;
                cfg_nt          <= (NT == 16'd0) ? 16'd1 : NT;
            end
        end
        if (go_sr[0])
            wt_beats <= cfg_n * rb;
        if (done)
            busy <= 1'b0;
    end

//=== 2. 读响应的阶段与行 / 拍计数 ============================================
localparam CN_IDLE = 2'd0, CN_ACT = 2'd1, CN_WT = 2'd2;
reg [1:0]    cn_st;
reg [15:0]   cn_tok;  // 正在收第几个 token(激活阶段)/ 这一组的最后一个 token(权重阶段)
reg [RW-1:0] cn_r;    // 这个 token 是组里第几个
reg [19:0]   row;     // 行号
reg [BW-1:0] rbc;     // 行内拍号

wire tok_more = (cn_tok + 16'd1 < cfg_nt);                          // 后面还有 token
wire grp_full = ({{(16-RW){1'b0}}, cn_r} == ROWS - 1) | ~tok_more;  // 这个 token 是组里最后一个
wire tok_end  = row_end & (row == cfg_n - 20'd1);                   // 这一拍是这一组权重流的最后一拍

assign phase_act = (cn_st == CN_ACT);
assign phase_wt  = (cn_st == CN_WT);
assign act_slot  = cn_r;
assign tok_next  = (act_done & ~grp_full) | (wt_hs & tok_end & tok_more);

always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        cn_st  <= CN_IDLE;
        cn_tok <= 0;
        cn_r   <= 0;
        row    <= 0;
        rbc    <= 0;
    end
    else if (go)
    begin
        cn_st  <= CN_ACT;
        cn_tok <= 16'd0;
        cn_r   <= 0;
    end
    else
    begin
        if (act_done)
        begin
            if (grp_full)    // 这一组的激活收齐、量化完:接着收权重流
            begin
                cn_st <= CN_WT;
                row   <= 20'd0;
                rbc   <= {BW{1'b0}};
            end
            else             // 组内下一个 token 的激活
            begin
                cn_tok <= cn_tok + 16'd1;
                cn_r   <= cn_r + 1'b1;
            end
        end
        if (wt_hs)
        begin
            if (row_end)
            begin
                rbc <= {BW{1'b0}};
                row <= row + 20'd1;
                if (tok_end)
                begin
                    if (tok_more)    // 下一组
                    begin
                        cn_st  <= CN_ACT;
                        cn_tok <= cn_tok + 16'd1;
                        cn_r   <= 0;
                    end
                    else
                        cn_st <= CN_IDLE;
                end
            end
            else
                rbc <= rbc + 1'b1;
        end
    end

//=== 3. 当前权重拍的位置 ====================================================
wire [BW-1:0] sb9  = {{(BW-SBW){1'b0}}, sb};
wire       is_scl = (rbc < sb9);

assign scl_take  = wt_hs & is_scl;
assign scl_first = (rbc == {BW{1'b0}});
assign scl_last  = (rbc == sb9 - 1'b1);
assign scl_idx   = rbc[SIW-1:0];
assign dat_take  = wt_hs & ~is_scl;
assign dat_first = (rbc == sb9);
assign dat_idx   = rbc - sb9;
assign row_end   = (rbc == rb - 1'b1);
assign row_odd   = row[0];

//=== 4. done 与 ierr ========================================================
always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        done <= 1'b0;
        ierr <= 1'b0;
    end
    else
    begin
        done <= busy & wr_rsp_complete;
        if (go)
            ierr <= 1'b0;
        if (tm_err | shift_neg)
            ierr <= 1'b1;
    end

endmodule
