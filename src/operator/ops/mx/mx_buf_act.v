//=================================================================
// mx_buf_act —— 一组 token(最多 ROWS 个)量化后的激活:每行一份元素缓存(4 个 1/4 行宽的 BRAM)和块缩放表(32 路分布式 RAM)。
//   上级:mx_shell(实例 u_buf_act)。下级:无。参数:ROWS(阵列行数 = 一组的 token 数上限,>= 1)。
//   写:mx_core_quant(量化完一块写一次,写哪一行由 ab_wslot / sa_wslot 给)。
//   读:ROWS 行同一个地址一起读 —— 元素给 mx_core_mac(数据拍),缩放给 mx_core_scale(缩放拍)。
//
//   元素缓存(每行一份):4 个 1/4 行,每个 2^ABW 行(缺省 128)× 16 个 int8;第 k 个激活在行 k/64、第 (k/16)%4 个 1/4 行的第 k%16 个。
//     一个数据拍要 64 个(MXFP4)或 32 个(MXINT8)激活,即同一行的 4 个或 2 个 1/4 行,所以 4 个分开放、同一个读地址。
//     读是同步的:ab_raddr 那拍给地址,下一拍 ab_rdata 出来(BRAM 的输出寄存器)。
//   缩放表(每行一份):32 路,每路 2^SRW 行(缺省 8);第 b 块的缩放在第 b%32 路的第 b/32 行。一个缩放拍覆盖 32 块,
//     读是组合的:sa_raddr = 缩放拍号,sa_rdata 同拍给出 32 个(第 j 路 = 第 32·sa_raddr + j 块)。
//   输出的摆法:第 r 行的元素在 ab_rdata[512r+511:512r],缩放在 sa_rdata[256r+255:256r]。
//   NRD = 2(一拍权重 512 位,mx_shell 的 RD_DW = 512):元素缓存多一个读口 ab_raddr2 / ab_rdata2,给读高半拍的那一份 mx_core_mac;
//     做法是每行再放一份同样写入的 4 个 1/4 行(BRAM 的另一个口留给写)。NRD = 1 时不生成这一份。
//
//   文件结构:1. 元素缓存  2. 缩放表(都在每行一份的 generate 里)
//=================================================================
module mx_buf_act
#(
    parameter ROWS      = 1,                             // 阵列行数
    parameter NRD       = 1,                             // 元素缓存的读口数:1,或 2(一拍权重 512 位时)
    parameter KMAX_LOG2 = 13,                            // K 的上限 2^KMAX_LOG2:元素缓存 2^KMAX_LOG2/64 行、缩放表 2^KMAX_LOG2/1024 行
    parameter RW        = (ROWS > 1) ? $clog2(ROWS) : 1, // 行号位宽
    parameter ABW       = KMAX_LOG2 - 6,                 // 元素缓存的行号位数(派生;K = 8192 时 7 = 128 行)
    parameter SAW       = KMAX_LOG2 - 5,                 // 块号的位数(派生)
    parameter SRW       = KMAX_LOG2 - 10                 // 缩放表的行号位数(派生;K = 8192 时 3 = 8 行)
)
(
    input                 clk,       // 算子时钟

    // ---- 元素缓存 ----
    input                 ab_we,     // 写一个 1/4 行
    input  [RW-1:0]       ab_wslot,  // 写哪一行(组内第几个 token)
    input  [ABW-1:0]      ab_waddr,  // 写的行号
    input  [1:0]          ab_wq,     // 写第几个 1/4 行
    input  [127:0]        ab_wdata,  // 16 个 MXINT8
    input  [ABW-1:0]      ab_raddr,  // 读的行号
    output [ROWS*512-1:0] ab_rdata,  // 每行读出的一整行(4 个 1/4 行,第 q 个在 [128q+127:128q]),比 ab_raddr 晚一拍
    input  [ABW-1:0]      ab_raddr2, // 第二个读口的行号(NRD = 2 时用;NRD = 1 时不看)
    output [ROWS*512-1:0] ab_rdata2, // 第二个读口读出的一整行(NRD = 1 时恒 0)

    // ---- 缩放表 ----
    input                 sa_we,     // 写一块的缩放
    input  [RW-1:0]       sa_wslot,  // 写哪一行
    input  [SAW-1:0]      sa_waddr,  // 块号
    input  [7:0]          sa_wdata,  // E8M0 缩放
    input  [SRW-1:0]      sa_raddr,  // 缩放表的行号
    output [ROWS*256-1:0] sa_rdata   // 每行 32 块的缩放,第 j 个在 [8j+7:8j](组合读)
);

genvar gr, gq, gl;
generate
    for (gr = 0; gr < ROWS; gr = gr + 1)
    begin: row
        //=== 1. 元素缓存 ====================================================
        for (gq = 0; gq < 4; gq = gq + 1)
        begin: abq
            (* ram_style = "block" *) reg [127:0] mem [0:2**ABW-1];
            reg [127:0] dout_q;
            always @(posedge clk)
            begin
                if (ab_we & (ab_wslot == gr) & (ab_wq == gq))
                    mem[ab_waddr] <= ab_wdata;
                dout_q <= mem[ab_raddr];
            end
            assign ab_rdata[512*gr + 128*gq +: 128] = dout_q;
        end

        //   第二个读口:同样写入的一份(NRD = 2)
        for (gq = 0; gq < 4; gq = gq + 1)
        begin: abq2
            if (NRD == 2)
            begin: g_rd2
                (* ram_style = "block" *) reg [127:0] mem [0:2**ABW-1];
                reg [127:0] dout_q;
                always @(posedge clk)
                begin
                    if (ab_we & (ab_wslot == gr) & (ab_wq == gq))
                        mem[ab_waddr] <= ab_wdata;
                    dout_q <= mem[ab_raddr2];
                end
                assign ab_rdata2[512*gr + 128*gq +: 128] = dout_q;
            end
            else
            begin: g_rd1
                assign ab_rdata2[512*gr + 128*gq +: 128] = 128'd0;
            end
        end

        //=== 2. 缩放表 ======================================================
        for (gl = 0; gl < 32; gl = gl + 1)
        begin: sal
            reg [7:0] mem [0:2**SRW-1];
            always @(posedge clk)
                if (sa_we & (sa_wslot == gr) & (sa_waddr[4:0] == gl))
                    mem[sa_waddr[SAW-1:5]] <= sa_wdata;
            assign sa_rdata[256*gr + 8*gl +: 8] = mem[sa_raddr];
        end
    end
endgenerate

endmodule
