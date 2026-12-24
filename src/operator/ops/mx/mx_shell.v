`include "MATRIX_defines.vh"
`include "mx_fmt.vh"

//=================================================================
// mx_shell —— GEMM 的 MX 档(MX 矩阵 × 向量,算子 id mx)的外壳:y[n] = Σ_k W[n,k]·x[k],一次调用可以算 NT 个 token。
//   阵列是 ROWS 行 × 64 路:token 按 ROWS 个一组,一组的激活先读进来,整个权重流每组只读一遍,每拍权重同时和 ROWS 个 token 相乘。
//   ROWS = 1 就是一排 64 路(逐词生成时只有一个 token,多出来的行没用;读提示词时 ROWS 行都在算)。
//   权重的译码(含 MXFP6 的变速箱)、NVFP4 的块缩放和控制只有一份;激活、块指数、乘加、累加、转 FP16 每行一份。
//   权重 MXFP4 / MXINT8(每 32 个一块,共享 E8M0 缩放),构建时可加 NVFP4(每 16 个一块 E4M3 缩放 + 一个 FP32 张量缩放)
//   和 MXFP6 E2M3(6 位元素、E8M0 缩放,4 块放 3 个数据拍);
//   激活 FP16、载入时量化成 MXINT8,整数乘加(块内精确求和;OCP MX 的块缩放是 2 的幂,只做移位,NVFP4 的块缩放真乘),输出 FP16。
//   算术逐位规定见 models/mx/mx_gemv_ref.py(MXFP4 / MXINT8)和 models/mx/mx_mac_ref.py(NVFP4、MXFP6)的文件头。
//   上级:平铺顶层 aivado_acc_flat.v 的 u_mx(窗口 4,定义 ACC_MX_OP 时)。壳本身只有例化和连线。
//   下级(数据从上到下流过):
//     mx_csr        u_csr         寄存器文件(scripts/gen_csr.py 从 scripts/csr/specs/mx.json 生成)
//     mx_fsm        u_fsm         配置锁存、起跑、读响应的 token / 行 / 拍排序,done / err / ierr
//     mx_dma_rd     u_dma_rd      读请求(激活、权重流)与读响应的握手
//     mx_core_quant u_core_quant  激活量化(FP16 → MXINT8)
//     mx_buf_act    u_buf_act     量化后的激活与块缩放
//     mx_core_scale u_core_scale  权重缩放拍:T = SA + SW,行内 T_max
//     mx_core_mac   u_core_mac    权重数据拍:块内点积、对齐、累加
//     mx_post       u_post        转 FP16、输出 FIFO、写回请求
//     mcif_rd_1r    u_rd、mcif_wr_1w u_wr  AXI 主口
//   参数:ROWS(阵列行数,缺省取宏 MX_ROWS,MATRIX_defines.vh 里缺省 1)、KMAX(激活缓存的容量 = 一行权重 K 的上限,
//     2 的幂,缺省取宏 MX_KMAX = 8192;元素缓存每行 KMAX 个 int8,K 超过时起跑检查拒绝)、M_AXI_ID_WIDTH、M_AXI_DATA_WIDTH(写口,只支持 256)、
//     RD_DW(读口一拍几位,缺省取宏 MX_RD_DW = 256;512 时一拍权重 = 两个 256 位半拍,低半进 u_core_mac、高半进 g_hi.u_core_mac_hi,
//     两份各自累加、行末相加 —— 参考模型按块逐块移位累加,所以分到两份再相加是精确的(formal MxLane.lean);
//     激活按半拍拆开送量化器;缩放拍只用低半;MXFP6 按 4 块一组分给两份,见 mx_core_mac)、
//     WT_FMT_SET(编进来的权重格式,默认取宏 MX_WT_FMT_SET,见 MATRIX_defines.vh;
//     只能是 WT_FMT_SUPPORTED 的子集,超出时展开就报错:例化一个不存在的模块 fmt_set_not_supported_by_mx)。
//
//   接口:
//     S_AXI_*  AXI-Lite 控制口,寄存器表见 docs/csr/mx_csr.md。权重格式由 FMT.wt_fmt 选(WT_FMT_SET 里的一种):
//              MXINT8(7)、MXFP4(12)、NVFP4(13,编进时;张量缩放写 mode 组的 OUT_SCALE)、MXFP6 E2M3(11,编进时;K 要是 128 的倍数)。
//              FMT 复位成掩码里最低的格式,即 MXINT8。
//     M_AXI_*  AXI4 主口,数据宽固定 256。AWLEN / ARLEN 对外 8 位,内部 `log2_AXI_BURST_LEN 位,高位补零。
//     done_o   STATUS.done 的电平,给顶层的中断边沿检测。
//   反压:只有读响应的入口一处(mx_dma_rd 的 rd_resp_rdy:激活看量化器,权重看输出 FIFO 的信用);流水内部没有反压。
//
//   文件结构:1. 寄存器  2. 控制  3. 读 DMA  4. 激活量化与缓存  5. 权重乘加  6. 写回  7. AXI 主口
//=================================================================
module mx_shell
#(
    parameter        ROWS             = `MX_ROWS,       // 阵列行数
    parameter        KMAX             = `MX_KMAX,       // 激活缓存的容量 = 一行权重 K 的上限:2 的幂,2048 .. 32768(MATRIX_defines.vh 里缺省 8192,交付的选择)
    parameter        M_AXI_ID_WIDTH   = 4,              // M_AXI 的 ID 位宽;ID 恒 0
    parameter        M_AXI_DATA_WIDTH = 256,            // 写口的数据宽,只支持 256
    parameter        RD_DW            = `MX_RD_DW,      // 读口一拍几位:256(交付),或 512
    parameter [15:0] WT_FMT_SET       = `MX_WT_FMT_SET  // 编进来的权重格式(acc_fmt.vh 位号)
)
(
    input                           clk,            // 时钟
    input                           rst_n,          // 复位,低有效

    // ---- AXI-Lite 控制 ----
    input                           S_AXI_AWVALID,  // 写地址通道:有效
    output                          S_AXI_AWREADY,  // 写地址通道:就绪
    input  [31:0]                   S_AXI_AWADDR,   // 窗口内偏移
    input  [31:0]                   S_AXI_WDATA,    // 写数据通道:数据
    input                           S_AXI_WVALID,   // 写数据通道:有效
    output                          S_AXI_WREADY,   // 写数据通道:就绪
    input  [3:0]                    S_AXI_WSTRB,    // 忽略
    output [1:0]                    S_AXI_BRESP,    // 恒 OKAY
    output                          S_AXI_BVALID,   // 写响应通道:有效
    input                           S_AXI_BREADY,   // 写响应通道:就绪
    input                           S_AXI_ARVALID,  // 读地址通道:有效
    output                          S_AXI_ARREADY,  // 读地址通道:就绪
    input  [31:0]                   S_AXI_ARADDR,   // 窗口内偏移
    output [31:0]                   S_AXI_RDATA,    // 读数据通道:数据
    output [1:0]                    S_AXI_RRESP,    // 恒 OKAY
    output                          S_AXI_RVALID,   // 读数据通道:有效
    input                           S_AXI_RREADY,   // 读数据通道:就绪

    // ---- AXI4 主口 ----
    output [M_AXI_ID_WIDTH-1:0]     M_AXI_AWID,     // 恒 0
    output [31:0]                   M_AXI_AWADDR,   // 写地址通道:首拍地址
    output [7:0]                    M_AXI_AWLEN,    // 恒 0(一拍一笔)
    output [2:0]                    M_AXI_AWSIZE,   // 写地址通道:每拍字节数(log2)
    output [1:0]                    M_AXI_AWBURST,  // 恒 INCR
    output                          M_AXI_AWLOCK,   // 写地址通道:锁定类型
    output [3:0]                    M_AXI_AWCACHE,  // 写地址通道:缓存属性
    output [2:0]                    M_AXI_AWPROT,   // 写地址通道:保护属性
    output [3:0]                    M_AXI_AWQOS,    // 写地址通道:QoS
    output                          M_AXI_AWVALID,  // 写地址通道:有效
    input                           M_AXI_AWREADY,  // 写地址通道:就绪
    output [M_AXI_DATA_WIDTH-1:0]   M_AXI_WDATA,    // 一拍 16 个 FP16 输出
    output [M_AXI_DATA_WIDTH/8-1:0] M_AXI_WSTRB,    // 恒全 1
    output                          M_AXI_WLAST,    // 写数据通道:突发的最后一拍
    output                          M_AXI_WVALID,   // 写数据通道:有效
    input                           M_AXI_WREADY,   // 写数据通道:就绪
    input  [M_AXI_ID_WIDTH-1:0]     M_AXI_BID,      // 不看
    input  [1:0]                    M_AXI_BRESP,    // [1] 为 1 进 bus_err
    input                           M_AXI_BVALID,   // 写响应通道:有效
    output                          M_AXI_BREADY,   // 写响应通道:就绪
    output [M_AXI_ID_WIDTH-1:0]     M_AXI_ARID,     // 恒 0
    output [31:0]                   M_AXI_ARADDR,   // 读地址通道:首拍地址
    output [7:0]                    M_AXI_ARLEN,    // 读地址通道:突发拍数 - 1
    output [2:0]                    M_AXI_ARSIZE,   // 读地址通道:每拍字节数(log2)
    output [1:0]                    M_AXI_ARBURST,  // 恒 INCR
    output                          M_AXI_ARLOCK,   // 读地址通道:锁定类型
    output [3:0]                    M_AXI_ARCACHE,  // 读地址通道:缓存属性
    output [2:0]                    M_AXI_ARPROT,   // 读地址通道:保护属性
    output [3:0]                    M_AXI_ARQOS,    // 读地址通道:QoS
    output                          M_AXI_ARVALID,  // 读地址通道:有效
    input                           M_AXI_ARREADY,  // 读地址通道:就绪
    input  [M_AXI_ID_WIDTH-1:0]     M_AXI_RID,      // 不看
    input  [RD_DW-1:0]              M_AXI_RDATA,    // 激活(16 个 FP16)或权重拍
    input  [1:0]                    M_AXI_RRESP,    // [1] 为 1 进 bus_err
    input                           M_AXI_RLAST,    // 不看,各层自己数拍
    input                           M_AXI_RVALID,   // 读数据通道:有效
    output                          M_AXI_RREADY,   // 读数据通道:就绪

    output                          done_o          // STATUS.done 的电平
);

// 主口的读 / 写响应出错:R 或 B 握手那一拍 RESP[1] = 1(SLVERR / DECERR);busy 期间由 CSR 锁进 STATUS.berr。
wire bus_err = (M_AXI_RVALID & M_AXI_RREADY & M_AXI_RRESP[1]) | (M_AXI_BVALID & M_AXI_BREADY & M_AXI_BRESP[1]);

`include "fmt/acc_fmt.vh"   // 经 +incdir+operator/common 找到

localparam L  = `log2_AXI_BURST_LEN;
localparam DW = M_AXI_DATA_WIDTH;
localparam RW = (ROWS > 1) ? $clog2(ROWS) : 1;  // 组内行号位宽

// 这个算子能编进去的权重格式;WT_FMT_SET 超出它(或是空的)时在展开时报错停下,综合和仿真都一样
localparam [15:0] WT_FMT_SUPPORTED = FMT_SET_I8ELEM | FMT_SET_E2M1 | FMT_SET_E2M3 | FMT_SET_E4M3 | (16'd1 << ACC_FMT_MXFP8_E5M2);  // MXINT8、MXFP4、NVFP4、MXFP6 E2M3、FP8 E4M3 按通道、MXFP8 E4M3 / E5M2
localparam        HAS_NV           = `MX_HAS_NV(WT_FMT_SET);
localparam        HAS_F6           = `MX_HAS_F6(WT_FMT_SET);
localparam        FW               = `MX_FW(WT_FMT_SET);
localparam        FB_NV            = `MX_FB_NV(WT_FMT_SET);
localparam        FB_F6            = `MX_FB_F6(WT_FMT_SET);
localparam        HAS_F8           = `MX_HAS_F8(WT_FMT_SET);
localparam        HAS_M8           = `MX_HAS_M8(WT_FMT_SET);
localparam        FB_F8            = `MX_FB_F8(WT_FMT_SET);
localparam        FB_M8            = `MX_FB_M8(WT_FMT_SET);
localparam        HAS_M5           = `MX_HAS_M5(WT_FMT_SET);
localparam        FB_M5            = `MX_FB_M5(WT_FMT_SET);
localparam        KMAX_LOG2        = $clog2(KMAX);    // 往下传的都是它
localparam        SIW              = `MX_SIW(WT_FMT_SET, KMAX_LOG2);
localparam        BW               = KMAX_LOG2 - 4;   // 块数 / 行内拍号的位数
localparam        AW               = KMAX_LOG2 - 3;   // 一个 token 的激活拍数的位数
localparam        SAW              = KMAX_LOG2 - 5;   // 块号的位数
localparam        ABW              = KMAX_LOG2 - 6;   // 激活缓存行号的位数
localparam        SRW              = KMAX_LOG2 - 10;  // 缩放表行号的位数
localparam        QW               = `MX_QW(WT_FMT_SET);
localparam        ACC_W            = `MX_ACC_W(WT_FMT_SET);
generate
    if ((WT_FMT_SET == 16'd0) || ((WT_FMT_SET & ~WT_FMT_SUPPORTED) != 16'd0))
    begin: g_fmt_set_check
        fmt_set_not_supported_by_mx u_fmt_set_check ();
    end
endgenerate
generate
    //   KMAX 只能是 2048 .. 32768 里的 2 的幂:更小时缩放表行号没有位(一行至少一个缩放拍 = 1024 个元素),
    //   更大时各计数器的位宽和累加器的界没有证过(formal/AivadoFormal/MxKmax.lean 证到 2^15)
    //   编进 MXFP8 E5M2 时 KMAX <= 8192:它的累加器预移位 G = 11、|P| < 2^44,64 位只够 256 块(formal/AivadoFormal/MxF8.lean)
    if ((KMAX < 2048) || (KMAX > 32768) || ((KMAX & (KMAX - 1)) != 0) || (`MX_HAS_M5(WT_FMT_SET) && (KMAX > 8192)))
    begin: g_kmax_check
        kmax_not_supported_by_mx u_kmax_check ();
    end
    //   RD_DW 只能是 256 / 512
    if ((RD_DW != 256) && (RD_DW != 512))
    begin: g_rd_dw_check
        rd_dw_not_supported_by_mx u_rd_dw_check ();
    end
endgenerate

//=== 1. 寄存器 ==============================================================
wire        start;        // 起跑脉冲
wire [3:0]  wt_fmt;       // 权重格式编码:MXINT8 7 / MXFP4 12(编进时另有 NVFP4 13 / MXFP6 E2M3 11)
wire [31:0] act_base;     // 激活首地址
wire [31:0] wt_base;      // 权重流首地址
wire [31:0] out_base;     // 输出首地址
wire [31:0] act_gstride;  // 激活组距
wire [31:0] act_tstride;  // 激活 token 距
wire [31:0] out_gstride;  // 输出组距
wire [31:0] out_tstride;  // 输出 token 距
wire [31:0] K;            // 归约长度
wire [31:0] N;            // 输出个数
wire [15:0] NT;           // token 数
wire [31:0] csr_out_scale;  // CSR 的 OUT_SCALE(NVFP4 的张量缩放;没编进 NVFP4 时 CSR 里没有这个寄存器)
wire        done;         // 引擎 done 脉冲
wire        err;          // 配置不合法
wire        ierr;         // 内部一致性错

mx_csr #
(
    .FMT_SET_WT (WT_FMT_SET)
) u_csr
(
    .clk           (clk),
    .rst_n         (rst_n),
    .S_AXI_AWVALID (S_AXI_AWVALID),
    .S_AXI_AWREADY (S_AXI_AWREADY),
    .S_AXI_AWADDR  (S_AXI_AWADDR),
    .S_AXI_WDATA   (S_AXI_WDATA),
    .S_AXI_WVALID  (S_AXI_WVALID),
    .S_AXI_WREADY  (S_AXI_WREADY),
    .S_AXI_WSTRB   (S_AXI_WSTRB),
    .S_AXI_BRESP   (S_AXI_BRESP),
    .S_AXI_BVALID  (S_AXI_BVALID),
    .S_AXI_BREADY  (S_AXI_BREADY),
    .S_AXI_ARVALID (S_AXI_ARVALID),
    .S_AXI_ARREADY (S_AXI_ARREADY),
    .S_AXI_ARADDR  (S_AXI_ARADDR),
    .S_AXI_RDATA   (S_AXI_RDATA),
    .S_AXI_RRESP   (S_AXI_RRESP),
    .S_AXI_RVALID  (S_AXI_RVALID),
    .S_AXI_RREADY  (S_AXI_RREADY),
    .start         (start),
    .subfunc       (),  // 只有一个子功能
    .act_fmt       (),  // 只支持 FP16
    .wt_fmt        (wt_fmt),
    .out_fmt       (),  // 只支持 FP16
    .done_i        (done),
    .err_i         (err | ierr),
    .berr_i        (bus_err),
    .done_o        (done_o),
    .fmt_err       (err),
    .int_err       (ierr),
    .act_base      (act_base),
    .wt_base       (wt_base),
    .out_base      (out_base),
    .act_gstride   (act_gstride),
    .act_tstride   (act_tstride),
    .out_gstride   (out_gstride),
    .out_tstride   (out_tstride),
    .k             (K),
    .n             (N),
    .nt            (NT),
    .out_scale     (csr_out_scale)
);

//=== 2. 控制 ================================================================
wire           go;               // 本次调用开始
wire [FW-1:0]  cfg_fmt;          // 锁存的格式旗标(见下面的 fmt)
wire [31:0]    cfg_act_base;     // 以下 cfg_*:start 那拍锁存的配置
wire [31:0]    cfg_wt_base;
wire [31:0]    cfg_out_base;
wire [31:0]    cfg_act_gstride;
wire [31:0]    cfg_act_tstride;
wire [31:0]    cfg_out_gstride;
wire [31:0]    cfg_out_tstride;
wire [15:0]    cfg_nt;
wire [BW-1:0]  nblk;             // 一个 token 的块数
wire [AW-1:0]  act_beats;        // 一个 token 的激活拍数
wire [31:0]    wt_beats;         // 整个权重流的拍数
wire [15:0]    out_beats;        // 一个 token 的输出拍数
wire           phase_act;        // 读响应是激活
wire           phase_wt;         // 读响应是权重
wire           act_done;         // 一个 token 的激活量化完
wire           tok_next;         // 下一个 token 的激活要来了
wire [RW-1:0]  act_slot;         // 正在收激活的 token 是组里第几个
wire           scl_take;         // 收下缩放拍
wire           scl_first;        // 行的第一个缩放拍
wire           scl_last;         // 行的最后一个缩放拍
wire [SIW-1:0] scl_idx;          // 缩放拍号
wire           dat_take;         // 收下数据拍
wire           dat_first;        // 行的第一个数据拍
wire [BW-1:0]  dat_idx;          // 数据拍号
wire           row_end;          // 行的最后一拍
wire           row_odd;          // 行号奇偶
wire           tm_err;           // tmax FIFO 空读 / 溢出
wire           shift_neg;        // 移位量为负
wire           act_hs;           // 收下激活拍
wire           wt_hs;            // 收下权重拍
wire           wr_rsp_complete;  // 最后一笔写完成

// 格式旗标(mx_fmt.vh):[0] 权重是 MXINT8;编进 NVFP4 时第 FB_NV 位是 NVFP4,编进 MXFP6 时第 FB_F6 位是 MXFP6;都是 0 = MXFP4。
//   FMT 只放行 WT_FMT_SET 里的格式(mx_csr 起跑检查),所以这几位就分得清;只编一种格式时是常数。
wire [FW-1:0] fmt;  // 格式旗标
assign fmt[0] = fmt_is(WT_FMT_SET, ACC_FMT_MXINT8, wt_fmt);
generate
    if (HAS_NV)
    begin: g_fmt_nv
        assign fmt[FB_NV] = fmt_is(WT_FMT_SET, ACC_FMT_NVFP4, wt_fmt);
    end
    if (HAS_F6)
    begin: g_fmt_f6
        assign fmt[FB_F6] = fmt_is(WT_FMT_SET, ACC_FMT_MXFP6_E2M3, wt_fmt);
    end
    if (HAS_F8)
    begin: g_fmt_f8
        assign fmt[FB_F8] = fmt_is(WT_FMT_SET, ACC_FMT_FP8_E4M3, wt_fmt);
    end
    if (HAS_M8)
    begin: g_fmt_m8
        assign fmt[FB_M8] = fmt_is(WT_FMT_SET, ACC_FMT_MXFP8_E4M3, wt_fmt);
    end
    if (HAS_M5)
    begin: g_fmt_m5
        assign fmt[FB_M5] = fmt_is(WT_FMT_SET, ACC_FMT_MXFP8_E5M2, wt_fmt);
    end
endgenerate

mx_fsm #
(
    .WT_FMT_SET (WT_FMT_SET),
    .ROWS       (ROWS),
    .KMAX_LOG2  (KMAX_LOG2),
    .RD_DW      (RD_DW)
) u_fsm
(
    .clk             (clk),
    .rst_n           (rst_n),
    .start           (start),
    .act_base        (act_base),
    .wt_base         (wt_base),
    .out_base        (out_base),
    .act_gstride     (act_gstride),
    .act_tstride     (act_tstride),
    .out_gstride     (out_gstride),
    .out_tstride     (out_tstride),
    .K               (K),
    .N               (N),
    .fmt             (fmt),
    .NT              (NT),
    .done            (done),
    .err             (err),
    .ierr            (ierr),
    .go              (go),
    .cfg_fmt         (cfg_fmt),
    .cfg_act_base    (cfg_act_base),
    .cfg_wt_base     (cfg_wt_base),
    .cfg_out_base    (cfg_out_base),
    .cfg_act_gstride (cfg_act_gstride),
    .cfg_act_tstride (cfg_act_tstride),
    .cfg_out_gstride (cfg_out_gstride),
    .cfg_out_tstride (cfg_out_tstride),
    .cfg_nt          (cfg_nt),
    .nblk            (nblk),
    .act_beats       (act_beats),
    .wt_beats        (wt_beats),
    .out_beats       (out_beats),
    .phase_act       (phase_act),
    .phase_wt        (phase_wt),
    .act_done        (act_done),
    .wt_hs           (wt_hs),
    .tok_next        (tok_next),
    .act_slot        (act_slot),
    .scl_take        (scl_take),
    .scl_first       (scl_first),
    .scl_last        (scl_last),
    .scl_idx         (scl_idx),
    .dat_take        (dat_take),
    .dat_first       (dat_first),
    .dat_idx         (dat_idx),
    .row_end         (row_end),
    .row_odd         (row_odd),
    .tm_err          (tm_err),
    .shift_neg       (shift_neg),
    .wr_rsp_complete (wr_rsp_complete)
);

//=== 3. 读 DMA ==============================================================
wire            rd_req_vld;   // MCIF 读请求
wire            rd_req_rdy;
wire [L+64-1:0] rd_req_pkt;
wire            rd_resp_vld;  // MCIF 读响应
wire            rd_resp_rdy;
wire [RD_DW-1:0] rd_resp_pkt; // 激活拍或权重拍,直接连到量化器 / 缩放 / 乘加(RD_DW = 512 时先取半拍,见下)
wire            act_half;     // RD_DW = 512:当前激活拍在 64 字节的哪一半(mx_dma_rd)
wire            act_rdy;      // 量化器在收拍
wire            credit_ok;    // 输出 FIFO 有余量

mx_dma_rd #
(
    .ROWS      (ROWS),
    .KMAX_LOG2 (KMAX_LOG2),
    .RD_DW     (RD_DW)
) u_dma_rd
(
    .clk         (clk),
    .rst_n       (rst_n),
    .go          (go),
    .act_base    (cfg_act_base),
    .wt_base     (cfg_wt_base),
    .act_gstride (cfg_act_gstride),
    .act_tstride (cfg_act_tstride),
    .nt          (cfg_nt),
    .act_beats   (act_beats),
    .wt_beats    (wt_beats),
    .rd_req_vld  (rd_req_vld),
    .rd_req_rdy  (rd_req_rdy),
    .rd_req_pkt  (rd_req_pkt),
    .rd_resp_vld (rd_resp_vld),
    .rd_resp_rdy (rd_resp_rdy),
    .phase_act   (phase_act),
    .phase_wt    (phase_wt),
    .act_rdy     (act_rdy),
    .wt_rdy      (credit_ok),
    .act_hs      (act_hs),
    .wt_hs       (wt_hs),
    .act_half    (act_half)
);

//   进量化器的激活拍、进缩放的缩放拍各 256 位:RD_DW = 512 时激活取 act_half 指的那一半,缩放拍取低半
wire [255:0] act_beat256;
wire [255:0] wt_lo256 = rd_resp_pkt[255:0];
generate
    if (RD_DW == 512)
    begin: g_act512
        assign act_beat256 = act_half ? rd_resp_pkt[511:256] : rd_resp_pkt[255:0];
    end
    else
    begin: g_act256
        assign act_beat256 = rd_resp_pkt;
    end
endgenerate

//=== 4. 激活量化与缓存 ======================================================
wire                ab_we;     // 写激活缓存
wire [RW-1:0]       ab_wslot;
wire [ABW-1:0]      ab_waddr;
wire [1:0]          ab_wq;
wire [127:0]        ab_wdata;
wire [ABW-1:0]      ab_raddr;  // 读激活缓存(ROWS 行一起读)
wire [ROWS*512-1:0] ab_rdata;
wire [ABW-1:0]      ab_raddr2; // 第二个读口(RD_DW = 512 时给高半拍那份乘加)
wire [ROWS*512-1:0] ab_rdata2;
wire                sa_we;     // 写缩放表
wire [RW-1:0]       sa_wslot;
wire [SAW-1:0]      sa_waddr;
wire [7:0]          sa_wdata;
wire [ROWS*256-1:0] sa_rdata;  // 每行缩放表的一行(32 块的激活缩放)
wire [SIW:0]        tb_raddr;  // tbuf / nbuf 读口(mx_core_mac 给;FP8 按通道时它的低位也选缩放表的行,见下)
wire [SRW-1:0]      sa_row;    // 读缩放表的哪一行:OCP MX 一个缩放拍 32 块 = 一行;NVFP4 16 块 = 半行(由 mx_core_scale 选半);
                               //   FP8 按通道:数据拍的块所在的行(mx_core_scale 按它直接给 T = SA + 127)
wire [SRW-1:0]      sa_row_s;  // 缩放拍时的行
generate
    if (HAS_NV)
    begin: g_sa_nv
        assign sa_row_s = cfg_fmt[FB_NV] ? scl_idx[SIW-1:1] : scl_idx[SRW-1:0];
    end
    else
    begin: g_sa_mx
        assign sa_row_s = scl_idx;
    end
    if (HAS_F8)
    begin: g_sa_f8
        assign sa_row = cfg_fmt[FB_F8] ? tb_raddr[SRW-1:0] : sa_row_s;
    end
    else
    begin: g_sa
        assign sa_row = sa_row_s;
    end
endgenerate

mx_core_quant #
(
    .RW        (RW),
    .KMAX_LOG2 (KMAX_LOG2)
) u_core_quant
(
    .clk      (clk),
    .rst_n    (rst_n),
    .go       (go),
    .tok_next (tok_next),
    .nblk     (nblk),
    .act_slot (act_slot),
    .act_rdy  (act_rdy),
    .act_hs   (act_hs),
    .act_beat (act_beat256),
    .act_done (act_done),
    .ab_we    (ab_we),
    .ab_wslot (ab_wslot),
    .ab_waddr (ab_waddr),
    .ab_wq    (ab_wq),
    .ab_wdata (ab_wdata),
    .sa_we    (sa_we),
    .sa_wslot (sa_wslot),
    .sa_waddr (sa_waddr),
    .sa_wdata (sa_wdata)
);

mx_buf_act #
(
    .ROWS      (ROWS),
    .NRD       (RD_DW / 256),
    .KMAX_LOG2 (KMAX_LOG2)
) u_buf_act
(
    .clk      (clk),
    .ab_we    (ab_we),
    .ab_wslot (ab_wslot),
    .ab_waddr (ab_waddr),
    .ab_wq    (ab_wq),
    .ab_wdata (ab_wdata),
    .ab_raddr (ab_raddr),
    .ab_rdata (ab_rdata),
    .ab_raddr2(ab_raddr2),
    .ab_rdata2(ab_rdata2),
    .sa_we    (sa_we),
    .sa_wslot (sa_wslot),
    .sa_waddr (sa_waddr),
    .sa_wdata (sa_wdata),
    .sa_raddr (sa_row),
    .sa_rdata (sa_rdata)
);

//=== 5. 权重乘加 ============================================================
wire [ROWS*288-1:0]      tb_rdata;
wire [16*18-1:0]         nb_rdata;
wire [ROWS*QW-1:0]       tm_head;   // tmax FIFO 读口
wire [ROWS*QW-1:0]       tm_next;
wire                     tm_pop;
wire                     row_vld;   // 一行的结果(ROWS 个 token 各一个)
wire [ROWS*ACC_W-1:0]    row_acc;
wire [ROWS*9-1:0]        row_tmax;
wire                     row_nan;   // 这一行有 NaN(NVFP4 的块缩放、E4M3 的元素)
wire [31:0]              row_scale; // FP8 按通道的行缩放
wire [ROWS*3-1:0]        row_flg;   // E5M2 每行的 ±Inf / Inf×0 旗标
wire                     shift_neg_a;
wire [ROWS*ACC_W-1:0]    row_acc_a; // u_core_mac(低半拍那份)的结果;RD_DW = 256 时就是这一行的结果
wire                     row_nan_a;
wire [ROWS*3-1:0]        row_flg_a;
wire [BW-1:0]            dat_idx_a; // 进 u_core_mac 的数据拍号:256 时原样;512 时低半拍是第 2·dat_idx 个 256 位拍

mx_core_scale #
(
    .WT_FMT_SET (WT_FMT_SET),
    .ROWS       (ROWS),
    .KMAX_LOG2  (KMAX_LOG2)
) u_core_scale
(
    .clk       (clk),
    .rst_n     (rst_n),
    .go        (go),
    .fmt       (cfg_fmt),
    .nblk      (nblk),
    .scl_take  (scl_take),
    .scl_first (scl_first),
    .scl_last  (scl_last),
    .scl_idx   (scl_idx),
    .row_odd   (row_odd),
    .wt_beat   (wt_lo256),
    .sa        (sa_rdata),
    .sa_we     (sa_we),
    .sa_wslot  (sa_wslot),
    .sa_waddr  (sa_waddr),
    .sa_wdata  (sa_wdata),
    .tb_raddr  (tb_raddr),
    .tb_rdata  (tb_rdata),
    .nb_rdata  (nb_rdata),
    .tm_pop    (tm_pop),
    .tm_head   (tm_head),
    .tm_next   (tm_next),
    .tm_err    (tm_err)
);

mx_core_mac #
(
    .WT_FMT_SET (WT_FMT_SET),
    .ROWS       (ROWS),
    .NLANE      (RD_DW / 256),
    .LANE       (0),
    .KMAX_LOG2  (KMAX_LOG2)
) u_core_mac
(
    .clk       (clk),
    .rst_n     (rst_n),
    .fmt       (cfg_fmt),
    .dat_take  (dat_take),
    .dat_first (dat_first),
    .row_end   (row_end),
    .row_odd   (row_odd),
    .dat_idx   (dat_idx_a),
    .wt_beat   (wt_lo256),
    .ab_raddr  (ab_raddr),
    .ab_rdata  (ab_rdata),
    .tb_raddr  (tb_raddr),
    .tb_rdata  (tb_rdata),
    .nb_rdata  (nb_rdata),
    .tm_head   (tm_head),
    .tm_next   (tm_next),
    .tm_pop    (tm_pop),
    .row_vld   (row_vld),
    .row_acc   (row_acc_a),
    .row_tmax  (row_tmax),
    .row_nan   (row_nan_a),
    .row_scale (row_scale),
    .row_flg   (row_flg_a),
    .shift_neg (shift_neg_a)
);

//   RD_DW = 512:高半拍那份乘加。权重拍号是 2·dat_idx + 1;缩放(tbuf / nbuf / tmax FIFO)和低半那份共用 ——
//   两份同一拍的块落在同一个 32 块(NVFP4 16 块)的缩放组里,所以 u_core_mac 给的读地址两份都对;tmax FIFO 只由 u_core_mac 弹出。
//   两份流水完全一样、同拍出行结果:累加值相加,NaN / Inf 旗标和移位量为负取或,T_max 和行缩放两份相同,取低半那份的。
generate
    if (RD_DW == 512)
    begin: g_hi
        wire                  row_vld_b;
        wire [ROWS*ACC_W-1:0] row_acc_b;
        wire [ROWS*9-1:0]     row_tmax_b;
        wire                  row_nan_b;
        wire [31:0]           row_scale_b;
        wire [ROWS*3-1:0]     row_flg_b;
        wire                  shift_neg_b;
        wire [SIW:0]          tb_raddr_b;  // 和 u_core_mac 的一样,不用
        wire                  tm_pop_b;    // 不用
        mx_core_mac #
        (
            .WT_FMT_SET (WT_FMT_SET),
            .ROWS       (ROWS),
            .NLANE      (2),
            .LANE       (1),
            .KMAX_LOG2  (KMAX_LOG2)
        ) u_core_mac_hi
        (
            .clk       (clk),
            .rst_n     (rst_n),
            .fmt       (cfg_fmt),
            .dat_take  (dat_take),
            .dat_first (dat_first),
            .row_end   (row_end),
            .row_odd   (row_odd),
            .dat_idx   ({dat_idx[BW-2:0], 1'b1}),
            .wt_beat   (rd_resp_pkt[511:256]),
            .ab_raddr  (ab_raddr2),
            .ab_rdata  (ab_rdata2),
            .tb_raddr  (tb_raddr_b),
            .tb_rdata  (tb_rdata),
            .nb_rdata  (nb_rdata),
            .tm_head   (tm_head),
            .tm_next   (tm_next),
            .tm_pop    (tm_pop_b),
            .row_vld   (row_vld_b),
            .row_acc   (row_acc_b),
            .row_tmax  (row_tmax_b),
            .row_nan   (row_nan_b),
            .row_scale (row_scale_b),
            .row_flg   (row_flg_b),
            .shift_neg (shift_neg_b)
        );
        genvar ga;
        for (ga = 0; ga < ROWS; ga = ga + 1)
        begin: acc
            assign row_acc[ACC_W*ga +: ACC_W] = row_acc_a[ACC_W*ga +: ACC_W] + row_acc_b[ACC_W*ga +: ACC_W];
        end
        assign row_nan   = row_nan_a | row_nan_b;
        assign row_flg   = row_flg_a | row_flg_b;
        assign shift_neg = shift_neg_a | shift_neg_b;
        assign dat_idx_a = {dat_idx[BW-2:0], 1'b0};
    end
    else
    begin: g_lo_only
        assign row_acc   = row_acc_a;
        assign row_nan   = row_nan_a;
        assign row_flg   = row_flg_a;
        assign shift_neg = shift_neg_a;
        assign dat_idx_a = dat_idx;
        assign ab_raddr2 = {ABW{1'b0}};
    end
endgenerate

//=== 6. 写回 ================================================================
wire                 wr_req_vld;  // MCIF 写请求
wire                 wr_req_rdy;
wire [2+L+32+DW-1:0] wr_req_pkt;

// 张量缩放只在编进 NVFP4 时接到出口;没编进时 CSR 的这个口不接任何负载
//   (接上一个恒 0 的负载,逻辑相同,交付的 MX 档在整片里却换了 LUT 映射:docs/rtl-cleanup/2026-12-06-B6-2-NVFP4.md §5)
wire [31:0] out_scale;  // 给 mx_post 的张量缩放
generate
    if (HAS_NV)
    begin: g_osc_nv
        assign out_scale = csr_out_scale;
    end
    else
    begin: g_osc_mx
        assign out_scale = 32'd0;
    end
endgenerate

mx_post #
(
    .WT_FMT_SET (WT_FMT_SET),
    .ROWS       (ROWS),
    .DW         (DW)
) u_post
(
    .clk         (clk),
    .rst_n       (rst_n),
    .go          (go),
    .fmt         (cfg_fmt),
    .out_scale   (out_scale),
    .out_base    (cfg_out_base),
    .out_gstride (cfg_out_gstride),
    .out_tstride (cfg_out_tstride),
    .nt          (cfg_nt),
    .out_beats   (out_beats),
    .row_vld     (row_vld),
    .row_acc     (row_acc),
    .row_tmax    (row_tmax),
    .row_nan     (row_nan),
    .row_scale   (row_scale),
    .row_flg     (row_flg),
    .credit_ok   (credit_ok),
    .wr_req_vld  (wr_req_vld),
    .wr_req_rdy  (wr_req_rdy),
    .wr_req_pkt  (wr_req_pkt)
);

//=== 7. AXI 主口 ============================================================
wire [L-1:0] mcif_awlen;  // MCIF 给的 AWLEN / ARLEN(L 位),对外补成 8 位
wire [L-1:0] mcif_arlen;
assign M_AXI_AWLEN = {{(8-L){1'b0}}, mcif_awlen};
assign M_AXI_ARLEN = {{(8-L){1'b0}}, mcif_arlen};

mcif_rd_1r #
(
    .M_AXI_ID_WIDTH   (M_AXI_ID_WIDTH),
    .M_AXI_DATA_WIDTH (RD_DW)
) u_rd
(
    .clk           (clk),
    .rst_n         (rst_n),
    .rd_req_vld0   (rd_req_vld),
    .rd_req_rdy0   (rd_req_rdy),
    .rd_req_pkt0   (rd_req_pkt),
    .rd_resp_vld0  (rd_resp_vld),
    .rd_resp_rdy0  (rd_resp_rdy),
    .rd_resp_pkt0  (rd_resp_pkt),
    .rd_fifo_pop0  (rd_resp_vld & rd_resp_rdy),
    .M_AXI_ARID    (M_AXI_ARID),
    .M_AXI_ARADDR  (M_AXI_ARADDR),
    .M_AXI_ARLEN   (mcif_arlen),
    .M_AXI_ARSIZE  (M_AXI_ARSIZE),
    .M_AXI_ARBURST (M_AXI_ARBURST),
    .M_AXI_ARLOCK  (M_AXI_ARLOCK),
    .M_AXI_ARCACHE (M_AXI_ARCACHE),
    .M_AXI_ARPROT  (M_AXI_ARPROT),
    .M_AXI_ARQOS   (M_AXI_ARQOS),
    .M_AXI_ARVALID (M_AXI_ARVALID),
    .M_AXI_ARREADY (M_AXI_ARREADY),
    .M_AXI_RID     (M_AXI_RID),
    .M_AXI_RDATA   (M_AXI_RDATA),
    .M_AXI_RRESP   (M_AXI_RRESP),
    .M_AXI_RLAST   (M_AXI_RLAST),
    .M_AXI_RVALID  (M_AXI_RVALID),
    .M_AXI_RREADY  (M_AXI_RREADY)
);

mcif_wr_1w #
(
    .M_AXI_ID_WIDTH   (M_AXI_ID_WIDTH),
    .M_AXI_DATA_WIDTH (M_AXI_DATA_WIDTH)
) u_wr
(
    .clk              (clk),
    .rst_n            (rst_n),
    .wr_req_vld0      (wr_req_vld),
    .wr_req_rdy0      (wr_req_rdy),
    .wr_req_pkt0      (wr_req_pkt),
    .wr_rsp_complete0 (wr_rsp_complete),
    .M_AXI_AWID       (M_AXI_AWID),
    .M_AXI_AWADDR     (M_AXI_AWADDR),
    .M_AXI_AWLEN      (mcif_awlen),
    .M_AXI_AWSIZE     (M_AXI_AWSIZE),
    .M_AXI_AWBURST    (M_AXI_AWBURST),
    .M_AXI_AWLOCK     (M_AXI_AWLOCK),
    .M_AXI_AWCACHE    (M_AXI_AWCACHE),
    .M_AXI_AWPROT     (M_AXI_AWPROT),
    .M_AXI_AWQOS      (M_AXI_AWQOS),
    .M_AXI_AWVALID    (M_AXI_AWVALID),
    .M_AXI_AWREADY    (M_AXI_AWREADY),
    .M_AXI_WDATA      (M_AXI_WDATA),
    .M_AXI_WSTRB      (M_AXI_WSTRB),
    .M_AXI_WLAST      (M_AXI_WLAST),
    .M_AXI_WVALID     (M_AXI_WVALID),
    .M_AXI_WREADY     (M_AXI_WREADY),
    .M_AXI_BID        (M_AXI_BID),
    .M_AXI_BRESP      (M_AXI_BRESP),
    .M_AXI_BVALID     (M_AXI_BVALID),
    .M_AXI_BREADY     (M_AXI_BREADY)
);

endmodule
