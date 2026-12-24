`include "mx_fmt.vh"

//=================================================================
// mx_core_scale —— 权重缩放拍:每块的指数 T 写进 tbuf,并求每行的 T_max,压进 tmax FIFO。
//   上级:mx_shell(实例 u_core_scale)。下级:无。
//   参数:WT_FMT_SET(编进来的权重格式;随它变的位宽见 mx_fmt.vh)、ROWS(阵列行数)。
//
//   一行权重以 SB 个缩放拍开头(mx_fsm 数拍),块指 32 个元素的块(激活的缩放 SA 也是每 32 个一个):
//     OCP MX(MXINT8 / MXFP4 / MXFP6):SB = ceil(K/1024);缩放拍 s 的第 j 个字节 = 第 32s+j 块的 E8M0 缩放 SW,T = SA + SW。
//     NVFP4(编进时):SB = ceil(K/512);缩放拍 s 的第 2j / 2j+1 个字节 = 第 16s+j 块前 / 后 16 个元素的 E4M3 缩放 c0 / c1。
//       E4M3 拆成 sm · 2^se(sm = M 或 8+M、带号,se = 0 或 E-1;0x7F / 0xFF 是 NaN),m = min(se0, se1),T = SA + m;
//       块的 {d1 = se1 - m, d0 = se0 - m, sm1, sm0} 存进 nbuf(只跟权重有关,所有行共用一份),数据拍(mx_core_dot)按它乘、对齐。
//       与 models/mx/mx_mac_ref.py 的 block_scale(NVFP4 支)逐位一致;缩放码是 NaN 的块让这一行出 NaN(也只跟权重有关,共用一份)。
//     超出 K/32 的块不看,T 记 0。SA 是激活同一块的缩放(mx_buf_act 的缩放表组合读出:OCP MX 一拍 32 块整行,
//     NVFP4 一拍 16 块是缩放表一行的一半,由缩放拍号的最低位选)。
//   阵列的每一行(组里的每个 token)有自己的 SA,所以 T、tbuf、行内取大和 tmax FIFO 每行一份;
//   各行的压 / 弹在同一拍,FIFO 的读写指针和 tm_err 只要一份。第 r 行的端口在 [宽·r +: 宽]。
//   流水:
//     ①  每块的 T(9 位)寄存成 tv1(NVFP4 的 {d, sm} 寄存成 nv1);同拍带上 {行号奇偶, 缩放拍号}、是不是行的第一 / 最后一个缩放拍
//     ①' tv1 写 tbuf[{行号奇偶, 缩放拍号}](nv1 写 nbuf 的同一个地址;按行号奇偶双缓冲,数据拍读的是本行那一半)
//     ②  32 → 8 取大  ③ 8 → 2 取大  ④ 2 → 1,与前几个缩放拍的结果合成本行的 T_max(rmax;NVFP4 同时合成行的 NaN 旗标)
//     行的最后一个缩放拍到 ④ 时,T_max 压进 tmax FIFO(8 项,每行一项;NVFP4 的 NaN 旗标压进旁边一位宽的队列)。
//     数据拍的移位级在行末弹出(tm_pop)。
//   给数据拍的读口(组合):tb_rdata = tbuf[tb_raddr],nb_rdata = nbuf[tb_raddr];
//     tm_head = 队头,tm_next = 队头的下一项,每行 QW 位:[8:0] T_max,NVFP4 另有 [9] 这一行有 NaN 缩放(各行相同)。
//     tm_next 那一支在现在的流格式下走不到(formal/AivadoFormal/MxFlow.lean 的 mxt_next_unreachable),留着不影响功能。
//   tm_err:空的时候弹,或者满 8 项的时候压(一拍,mx_fsm 记进 ierr)。
//
//   文件结构:1. 缩放拍的位置(共用)  2. NVFP4 的块缩放与 NaN(共用)  3. tmax FIFO 的指针(共用)
//             4. 每行一份:T 与 tbuf、行内取大、tmax FIFO
//=================================================================
module mx_core_scale
#(
    parameter [15:0] WT_FMT_SET = 16'h1080,  // 编进来的权重格式:MXINT8 | MXFP4
    parameter        ROWS       = 1,             // 阵列行数
    parameter        KMAX_LOG2  = 13,            // K 的上限 2^KMAX_LOG2(mx_shell 传下来)
    parameter        BW         = KMAX_LOG2 - 4, // nblk 的位数(派生)
    parameter        SAW        = KMAX_LOG2 - 5, // 块号的位数(派生)
    parameter        RW         = (ROWS > 1) ? $clog2(ROWS) : 1  // 行号位宽(派生)
)
(
    input                                   clk,        // 算子时钟
    input                                   rst_n,      // 异步复位,低有效
    input                                   go,         // 一拍:本次调用开始,清空 tmax FIFO
    input  [`MX_FW(WT_FMT_SET)-1:0]         fmt,        // 格式旗标(mx_fmt.vh);这里只看 NVFP4 那一位,一次调用内不变
    input  [BW-1:0]                         nblk,       // 一个 token 的块数 K/32

    // ---- 缩放拍(mx_fsm 给位置,数据是读响应)----
    input                                   scl_take,   // 收下一个缩放拍
    input                                   scl_first,  // 是这一行的第一个缩放拍
    input                                   scl_last,   // 是这一行的最后一个缩放拍
    input  [`MX_SIW(WT_FMT_SET, KMAX_LOG2)-1:0] scl_idx,    // 缩放拍号
    input                                   row_odd,    // 行号奇偶
    input  [255:0]                          wt_beat,    // 缩放拍:32 个字节(E8M0,或 NVFP4 的 E4M3),第 j 个在 [8j+7:8j]
    input  [ROWS*256-1:0]                   sa,         // 每行激活缩放表的一行(32 块,mx_buf_act 组合读出;FP8 按通道时是数据拍的块所在的行)

    // ---- 激活量化写缩放表(mx_core_quant;只有编进 FP8 按通道时用:这个 token 的 SA 最大值就是它的 T_max − 127)----
    input                                   sa_we,      // 写一块的缩放
    input  [RW-1:0]                         sa_wslot,   // 写哪一行(组内第几个 token)
    input  [SAW-1:0]                        sa_waddr,   // 块号
    input  [7:0]                            sa_wdata,   // E8M0 缩放

    // ---- 给数据拍(mx_core_mac)----
    input  [`MX_SIW(WT_FMT_SET, KMAX_LOG2):0] tb_raddr,   // tbuf / nbuf 读地址 {行号奇偶, 缩放拍号}
    output [ROWS*288-1:0]                   tb_rdata,   // 每行 32 块的 T,第 j 个在 [9j+8:9j](组合读)
    output [16*18-1:0]                      nb_rdata,   // NVFP4:16 块的 {d1, d0, sm1, sm0},第 j 块在 [18j +: 18](没编进时恒 0)
    input                                   tm_pop,     // 一行的最后一个数据拍到了移位级:弹出队头
    output [ROWS*`MX_QW(WT_FMT_SET)-1:0]    tm_head,    // 每行 tmax FIFO 的队头
    output [ROWS*`MX_QW(WT_FMT_SET)-1:0]    tm_next,    // 每行队头的下一项
    output                                  tm_err      // 一拍:空的时候弹,或者满的时候压
);

localparam HAS_NV = `MX_HAS_NV(WT_FMT_SET);
localparam FB_NV  = `MX_FB_NV(WT_FMT_SET);
localparam SIW    = `MX_SIW(WT_FMT_SET, KMAX_LOG2);
localparam QW     = `MX_QW(WT_FMT_SET);
localparam HAS_F8 = `MX_HAS_F8(WT_FMT_SET);
localparam FB_F8  = `MX_FB_F8(WT_FMT_SET);

wire is_nv = HAS_NV & fmt[FB_NV];  // 权重是 NVFP4(没编进 NVFP4 时恒 0)
wire is_f8 = HAS_F8 & fmt[FB_F8];  // 权重是 FP8 E4M3 按通道(没编进时恒 0)

//=== 1. 缩放拍的位置(共用)=================================================
reg           ts1_v;      // ①:tv1 有效
reg           ts1_first;  // 行的第一个缩放拍
reg           ts1_last;   // 行的最后一个缩放拍
reg           ts1_p;      // 行号奇偶
reg [SIW-1:0] ts1_s;      // 缩放拍号
reg           ts2_v;      // ②:m8 有效
reg           ts2_first;  // m8 是行的第一个缩放拍的
reg           ts2_last;   // m8 是行的最后一个缩放拍的
reg           ts3_v;      // ③:m2 有效
reg           ts3_first;  // m2 是行的第一个缩放拍的
reg           ts3_last;   // m2 是行的最后一个缩放拍的

always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        ts1_v     <= 1'b0;
        ts1_first <= 1'b0;
        ts1_last  <= 1'b0;
        ts1_p     <= 1'b0;
        ts1_s     <= {SIW{1'b0}};
        ts2_v     <= 1'b0;
        ts2_first <= 1'b0;
        ts2_last  <= 1'b0;
        ts3_v     <= 1'b0;
        ts3_first <= 1'b0;
        ts3_last  <= 1'b0;
    end
    else
    begin
        ts1_v     <= scl_take;
        ts1_first <= scl_first;
        ts1_last  <= scl_last;
        ts1_p     <= row_odd;
        ts1_s     <= scl_idx;
        ts2_v     <= ts1_v;
        ts2_first <= ts1_first;
        ts2_last  <= ts1_last;
        ts3_v     <= ts2_v;
        ts3_first <= ts2_first;
        ts3_last  <= ts2_last;
    end

//=== 2. NVFP4 的块缩放与 NaN(共用,只跟权重有关)===========================
// e4m3s —— NVFP4 的 E4M3 缩放码拆成 {nan, se[3:0], sm[4:0]}(sm 带号);与 common/fmt/fmt_block_mac.v 的同名函数相同
function [9:0] e4m3s;
    input [7:0] c;  // E4M3 缩放码
    reg   [3:0] m;
    begin
        m     = (c[6:3] == 4'd0) ? {1'b0, c[2:0]} : {1'b1, c[2:0]};
        e4m3s = {(c[6:0] == 7'h7F),
                 (c[6:3] == 4'd0) ? 4'd0 : (c[6:3] - 4'd1),
                 c[7] ? -{1'b0, m} : {1'b0, m}};
    end
endfunction

wire [16*4-1:0] nv_m;     // NVFP4:16 块各自的 m = min(se0, se1)(给每行的 T 用)
wire            tn_head;  // NaN 队列的队头
wire            tn_next;  // 队头的下一项
reg  [3:0]      tm_wp;    // tmax FIFO 的写指针(第 3 节)
reg  [3:0]      tm_rp;    // 读指针
wire            tm_push = ts3_v & ts3_last;  // 行的最后一个缩放拍:T_max 定了

genvar gb;
generate
    if (HAS_NV)
    begin: g_nv
        wire [16*18-1:0] nv_c;   // 这一拍 16 块的 {d1, d0, sm1, sm0}
        wire [15:0]      nan_b;  // 每块:缩放是 NaN
        for (gb = 0; gb < 16; gb = gb + 1)
        begin: nvb
            wire [9:0] s0 = e4m3s(wt_beat[16*gb     +: 8]);  // 前 16 个元素的缩放
            wire [9:0] s1 = e4m3s(wt_beat[16*gb + 8 +: 8]);  // 后 16 个元素的缩放
            wire [3:0] m  = (s0[8:5] < s1[8:5]) ? s0[8:5] : s1[8:5];
            wire       ok = ({scl_idx, gb[3:0]} < {1'b0, nblk});
            assign nv_m[4*gb +: 4]   = m;
            assign nv_c[18*gb +: 18] = ok ? {s1[8:5] - m, s0[8:5] - m, s1[4:0], s0[4:0]} : 18'd0;
            assign nan_b[gb]         = ok & (s0[9] | s1[9]);
        end

        reg [16*18-1:0] nv1;   // ①
        reg             nan1;  // ① / ② / ③:这一拍有 NaN 缩放
        reg             nan2;
        reg             nan3;
        always @(posedge clk)
        begin
            nv1  <= nv_c;
            nan1 <= is_nv & (|nan_b);
            nan2 <= nan1;
            nan3 <= nan2;
        end

        // 行内合成 NaN 旗标(和第 4 节的 rmax 同拍)
        reg  rnan;                                   // 本行到目前为止有没有 NaN 缩放
        wire rnann = (~ts3_first & rnan) | nan3;     // 并进这一拍之后
        always @(posedge clk or negedge rst_n)
            if (~rst_n)
                rnan <= 1'b0;
            else if (ts3_v)
                rnan <= rnann;

        reg [16*18-1:0] nbuf [0:2**(SIW+1)-1];
        always @(posedge clk)
            if (ts1_v)
                nbuf[{ts1_p, ts1_s}] <= nv1;
        assign nb_rdata = nbuf[tb_raddr];

        // NaN 旗标的队列(和 tmax FIFO 同指针)
        reg tnq [0:7];
        always @(posedge clk)
            if (tm_push)
                tnq[tm_wp[2:0]] <= rnann;
        assign tn_head = tnq[tm_rp[2:0]];
        assign tn_next = tnq[tm_rp[2:0] + 3'd1];
    end
    else
    begin: g_mx
        assign nv_m     = {(16*4){1'b0}};
        assign nb_rdata = {(16*18){1'b0}};
        assign tn_head  = 1'b0;
        assign tn_next  = 1'b0;
    end
endgenerate

// FP8 按通道的行缩放(共用,只跟权重有关):每行唯一的缩放拍的低 32 位,跟 T_max 同时压进自己的队列(和 tmax FIFO 同指针)。
//   压队列在缩放拍之后 3 拍(ts3),所以行缩放跟着缩放拍走同样的 3 级(rs1 .. rs3),压的是这一行自己的那个值。
//   (不能只用一个寄存器、靠「一行至少 3 拍」:读口 512 位时 K = 64 的一行只有 2 拍,下一行的缩放拍会先把它盖掉,
//    这一行就用了下一行的行缩放 —— 单元台用例 e_f8_64 在 MX_RD_DW=512 时覆盖这一点,变异见 tb/run_mx_mut.sh。)
wire [31:0] rs_head;  // 行缩放队列的队头
wire [31:0] rs_next;  // 队头的下一项
generate
    if (HAS_F8)
    begin: g_rs
        reg [31:0] rs1, rs2, rs3;  // 和 ts1 .. ts3 同拍
        always @(posedge clk)
        begin
            rs1 <= wt_beat[31:0];
            rs2 <= rs1;
            rs3 <= rs2;
        end
        reg [31:0] rsq [0:7];
        always @(posedge clk)
            if (tm_push)
                rsq[tm_wp[2:0]] <= rs3;
        assign rs_head = rsq[tm_rp[2:0]];
        assign rs_next = rsq[tm_rp[2:0] + 3'd1];
    end
    else
    begin: g_no_rs
        assign rs_head = 32'd0;
        assign rs_next = 32'd0;
    end
endgenerate

//=== 3. tmax FIFO 的指针(共用,8 项,每行一项)==============================
always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        tm_wp <= 0;
        tm_rp <= 0;
    end
    else if (go)
    begin
        tm_wp <= 0;
        tm_rp <= 0;
    end
    else
    begin
        if (tm_push)
            tm_wp <= tm_wp + 4'd1;
        if (tm_pop)
            tm_rp <= tm_rp + 4'd1;
    end

assign tm_err = (tm_pop & (tm_wp == tm_rp)) | (tm_push & (tm_wp - tm_rp == 4'd8));

//=== 4. 每行一份:T 与 tbuf、行内取大(32 → 8 → 2 → 1)、tmax FIFO ==========
function [8:0] max9;
    input [8:0] a;  // 一个 T
    input [8:0] b;  // 另一个 T
    max9 = (a > b) ? a : b;
endfunction

genvar gr;
generate
    for (gr = 0; gr < ROWS; gr = gr + 1)
    begin: row
        // ① 每块的 T,写 tbuf
        wire [9*32-1:0] t_mx;  // OCP MX:T = SA + SW,超出 K/32 的块记 0
        wire [9*32-1:0] t_c;   // 这一拍 32 块的 T
        for (gb = 0; gb < 32; gb = gb + 1)
        begin: mxb
            assign t_mx[9*gb +: 9] = ({scl_idx, gb[4:0]} < {1'b0, nblk}) ? ({1'b0, sa[256*gr + 8*gb +: 8]} + {1'b0, wt_beat[8*gb +: 8]}) : 9'd0;
        end
        if (HAS_NV)
        begin: g_t_nv
            // NVFP4:一拍 16 块,第 j 块的 SA 在缩放表这一行的第 16·scl_idx[0] + j 路,T = SA + m
            wire [9*32-1:0] t_nv;
            for (gb = 0; gb < 16; gb = gb + 1)
            begin: nvb
                wire [7:0] sab = sa[256*gr + 8*(16*scl_idx[0] + gb) +: 8];
                wire       ok  = ({scl_idx, gb[3:0]} < {1'b0, nblk});
                assign t_nv[9*gb +: 9] = ok ? {1'b0, sab} + {5'd0, nv_m[4*gb +: 4]} : 9'd0;
            end
            assign t_nv[9*32-1:9*16] = {(9*16){1'b0}};
            assign t_c = is_nv ? t_nv : t_mx;
        end
        else
        begin: g_t_mx
            assign t_c = t_mx;
        end

        reg [9*32-1:0] tv1;  // 32 块的 T
        always @(posedge clk)
            tv1 <= t_c;

        reg [9*32-1:0] tbuf [0:2**(SIW+1)-1];
        always @(posedge clk)
            if (ts1_v)
                tbuf[{ts1_p, ts1_s}] <= tv1;
        // FP8 按通道:没有块缩放,T = SA + 127 直接由激活缩放表给(mx_shell 在数据拍按块所在的行读它),不经 tbuf;
        //   T_max = 这个 token 的 SA 最大值 + 127,在量化时边写边取(一组的激活全部量化完才开始这一组的权重流)
        wire [8:0] tmax_f8;
        if (HAS_F8)
        begin: g_f8
            wire [9*32-1:0] tv_f8;
            for (gb = 0; gb < 32; gb = gb + 1)
            begin: f8b
                assign tv_f8[9*gb +: 9] = {1'b0, sa[256*gr + 8*gb +: 8]} + 9'd127;
            end
            assign tb_rdata[288*gr +: 288] = is_f8 ? tv_f8 : tbuf[tb_raddr];

            reg [7:0] sa_max;  // 这一行(这个 token)到目前为止的 SA 最大值
            always @(posedge clk)
                if (sa_we & (sa_wslot == gr))
                    sa_max <= ((sa_waddr == {SAW{1'b0}}) || (sa_wdata > sa_max)) ? sa_wdata : sa_max;
            assign tmax_f8 = {1'b0, sa_max} + 9'd127;
        end
        else
        begin: g_no_f8
            assign tb_rdata[288*gr +: 288] = tbuf[tb_raddr];
            assign tmax_f8 = 9'd0;
        end

        // ② ③ ④ 行内取大
        reg [9*8-1:0] m8;    // ②:每 4 块的最大值
        reg [17:0]    m2;    // ③:每 16 块的最大值
        reg [8:0]     rmax;  // 本行到目前为止的 T_max
        integer mi;
        always @(posedge clk)
            for (mi = 0; mi < 8; mi = mi + 1)
                m8[9*mi +: 9] <= max9(max9(tv1[9*(4*mi) +: 9], tv1[9*(4*mi+1) +: 9]), max9(tv1[9*(4*mi+2) +: 9], tv1[9*(4*mi+3) +: 9]));

        always @(posedge clk)
        begin
            m2[8:0]  <= max9(max9(m8[0 +: 9], m8[9 +: 9]), max9(m8[18 +: 9], m8[27 +: 9]));
            m2[17:9] <= max9(max9(m8[36 +: 9], m8[45 +: 9]), max9(m8[54 +: 9], m8[63 +: 9]));
        end

        wire [8:0] m1c = max9(m2[8:0], m2[17:9]);              // 这个缩放拍的最大值
        wire [8:0] rmaxn = ts3_first ? m1c : max9(rmax, m1c);  // 并进本行
        always @(posedge clk or negedge rst_n)
            if (~rst_n)
                rmax <= 9'd0;
            else if (ts3_v)
                rmax <= rmaxn;

        // tmax FIFO 的存储
        reg [8:0] tmq [0:7];
        always @(posedge clk)
            if (tm_push)
                tmq[tm_wp[2:0]] <= is_f8 ? tmax_f8 : rmaxn;
        //   队头 = {FP8 的行缩放(编进时), NVFP4 的 NaN 旗标(编进时), T_max}
        wire [QW-1:0] hd;
        wire [QW-1:0] nx;
        if (HAS_NV && HAS_F8)
        begin: g_q_nv_f8
            assign hd = {rs_head, tn_head, tmq[tm_rp[2:0]]};
            assign nx = {rs_next, tn_next, tmq[tm_rp[2:0] + 3'd1]};
        end
        else if (HAS_F8)
        begin: g_q_f8
            assign hd = {rs_head, tmq[tm_rp[2:0]]};
            assign nx = {rs_next, tmq[tm_rp[2:0] + 3'd1]};
        end
        else if (HAS_NV)
        begin: g_q_nv
            assign hd = {tn_head, tmq[tm_rp[2:0]]};
            assign nx = {tn_next, tmq[tm_rp[2:0] + 3'd1]};
        end
        else
        begin: g_q_mx
            assign hd = tmq[tm_rp[2:0]];
            assign nx = tmq[tm_rp[2:0] + 3'd1];
        end
        assign tm_head[QW*gr +: QW] = hd;
        assign tm_next[QW*gr +: QW] = nx;
    end
endgenerate

endmodule
