`include "CONV_defines.vh"
//=================================================================
// dw_shell -- depthwise 专用算子的顶层壳。
//
// 组成:dw_csr u_csr(生成的寄存器文件)+ dw_engine u_eng(滑窗+MAC+requant)
//       + mcif_rd_1r u_rd / mcif_wr_1w u_wr(common/mcif,AXI 主口)。壳本身只有连线。
// 谁例化它:gen_acc_top.py 生成的 aivado_acc_flat_pc.v、tb/tb_dw_acc.v。
//
// 端口形状与 pool_shell / mx_shell 一致(clk/rst_n + S_AXI 控制口 + M_AXI 主口 + done_o),
//   所以 gen_acc_top 例化它不需要特例。不需要 mem 口:行缓冲在算子内部。
//
// 时钟 / 复位:只有 clk;rst_n 低有效异步复位,直接给各子模块(壳内没有复位同步器)。
// 接口:
//   S_AXI_*  AXI-Lite 控制口,寄存器表见 docs/csr/dw_csr.md。mode.route(fuse_en / dw_solo)只给 convdw_shell 用,这里不接。
//   M_AXI_*  AXI4 主口,数据宽 M_AXI_DATA_WIDTH。读通道来自 u_rd,写通道来自 u_wr;
//            AWLEN/ARLEN 对外 8 位,内部 `log2_AXI_BURST_LEN 位,高位补零。
//   done_o   STATUS.done 的电平,给顶层的中断边沿检测。
//   引擎的流输入口在本壳 tie-off(stream_mode=0),输入行恒从 DRAM 读。
// 参数:DW_LANES = M_AXI_DATA_WIDTH/8(一个像素一拍);DW_K、DW_MAX_W 原样传给 dw_engine 的 K、MAX_W。
//   ⚠ DW_LANES 的默认值三处不同(这里 = 总线宽/8、dw_engine 32、dw_mac_array 64),以这里传下去的为准。
//=================================================================
module dw_shell #
(
    parameter M_AXI_ID_WIDTH   = 4,                     // M_AXI 的 ID 位宽;ID 恒 0
    parameter M_AXI_DATA_WIDTH = `I8_AXI_DAT_WIDTH,     // M_AXI 数据位宽,默认 8*Tout
    parameter DW_LANES         = M_AXI_DATA_WIDTH / 8,  // 一个像素一拍 → lane 数 = 每拍字节数
    parameter DW_K             = 3,                     // 核边长,传给 dw_engine 的 K
    // 支持的最大行宽(必须是 2 的幂):行缓冲 = LB_ROWS(dw_engine 的参数,默认 8)× DW_MAX_W 拍。
    // MobileNetV2 最宽的 depthwise 是 112。Win 超过它就置 err 拒算(见 dw_engine 文件头 ①)。
    parameter DW_MAX_W = 128  // 单位像素,传给 dw_engine 的 MAX_W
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
    input  [3:0]                    S_AXI_WSTRB,    // 忽略,一律整字写
    output [1:0]                    S_AXI_BRESP,    // 恒 OKAY
    output                          S_AXI_BVALID,   // 写响应通道:有效
    input                           S_AXI_BREADY,   // 写响应通道:就绪
    input                           S_AXI_ARVALID,  // 读地址通道:有效
    output                          S_AXI_ARREADY,  // 读地址通道:就绪
    input  [31:0]                   S_AXI_ARADDR,   // 窗口内偏移
    output [31:0]                   S_AXI_RDATA,    // 读数据,映射外读 0
    output [1:0]                    S_AXI_RRESP,    // 恒 OKAY
    output                          S_AXI_RVALID,   // 读数据通道:有效
    input                           S_AXI_RREADY,   // 读数据通道:就绪

    // ---- AXI4 主口 ----
    output [M_AXI_ID_WIDTH-1:0]     M_AXI_AWID,     // 恒 0
    output [31:0]                   M_AXI_AWADDR,   // 写地址通道:首拍地址
    // AWLEN/ARLEN 对外一律 8 位(AXI4 标准),内部再切到 `log2_AXI_BURST_LEN ——
    //   与 conv_shell / pool_shell 的写法一致。直接开 `log2_AXI_BURST_LEN(=7)位的话
    //   和上层 8 位连线对不上,综合报 "width (8) ... does not match port width (7)"。
    output [7:0]                    M_AXI_AWLEN,    // 高位补零,低位来自 u_wr
    output [2:0]                    M_AXI_AWSIZE,   // 恒 log2(每拍字节数)
    output [1:0]                    M_AXI_AWBURST,  // 恒 INCR
    output                          M_AXI_AWLOCK,   // 恒 0
    output [3:0]                    M_AXI_AWCACHE,  // 恒 4'b0010
    output [2:0]                    M_AXI_AWPROT,   // 恒 0
    output [3:0]                    M_AXI_AWQOS,    // 恒 0
    output                          M_AXI_AWVALID,  // 写地址通道:有效
    input                           M_AXI_AWREADY,  // 写地址通道:就绪
    output [M_AXI_DATA_WIDTH-1:0]   M_AXI_WDATA,    // 一个输出像素:DW_LANES 个 INT8
    output [M_AXI_DATA_WIDTH/8-1:0] M_AXI_WSTRB,    // 恒全 1
    output                          M_AXI_WLAST,    // 写数据通道:突发的最后一拍
    output                          M_AXI_WVALID,   // 写数据通道:有效
    input                           M_AXI_WREADY,   // 写数据通道:就绪
    input  [M_AXI_ID_WIDTH-1:0]     M_AXI_BID,      // 不看
    input  [1:0]                    M_AXI_BRESP,    // [1] 为 1 进 bus_err
    input                           M_AXI_BVALID,   // 写响应通道:有效
    output                          M_AXI_BREADY,   // 看到 BVALID 的下一拍拉高一拍
    output [M_AXI_ID_WIDTH-1:0]     M_AXI_ARID,     // 恒 0
    output [31:0]                   M_AXI_ARADDR,   // 读地址通道:首拍地址
    output [7:0]                    M_AXI_ARLEN,    // 高位补零,低位来自 u_rd
    output [2:0]                    M_AXI_ARSIZE,   // 恒 log2(每拍字节数)
    output [1:0]                    M_AXI_ARBURST,  // 恒 INCR
    output                          M_AXI_ARLOCK,   // 恒 0
    output [3:0]                    M_AXI_ARCACHE,  // 恒 4'b0010
    output [2:0]                    M_AXI_ARPROT,   // 恒 0
    output [3:0]                    M_AXI_ARQOS,    // 恒 0
    output                          M_AXI_ARVALID,  // 读地址通道:有效
    input                           M_AXI_ARREADY,  // 读地址通道:就绪
    input  [M_AXI_ID_WIDTH-1:0]     M_AXI_RID,      // 不看
    input  [M_AXI_DATA_WIDTH-1:0]   M_AXI_RDATA,    // 一拍读回:权重 / requant 参数 / 输入像素
    input  [1:0]                    M_AXI_RRESP,    // [1] 为 1 进 bus_err
    input                           M_AXI_RLAST,    // 不看,引擎自己数拍
    input                           M_AXI_RVALID,   // 读数据通道:有效
    output                          M_AXI_RREADY,   // 恒 1

    output                          done_o          // STATUS.done 的电平,接顶层 acc_op_done
);

// 主口的读 / 写响应出错:R 或 B 握手那一拍 RESP[1] = 1(SLVERR / DECERR);busy 期间由 CSR 锁进 STATUS.berr。
wire bus_err = (M_AXI_RVALID & M_AXI_RREADY & M_AXI_RRESP[1]) | (M_AXI_BVALID & M_AXI_BREADY & M_AXI_BRESP[1]);

    // ---- CSR ----
    wire        eng_start, eng_done, eng_err;
    wire        eng_cfg_ok;  // 引擎的配置检查(组合),接寄存器文件的起跑检查
    wire [31:0] in_base, out_base, wt_base, param_base;
    wire [31:0] Win, Wout, Hout, in_line_stride, out_line_stride;
    wire [3:0]  Sy, Sx, Px, Py;
    wire [31:0] Hin;
    wire        relu;
    wire [15:0] NG;
    wire [31:0] ig_stride, og_stride, wg_stride, pg_stride;

    dw_csr u_csr (
        .clk             (clk),
        .start_ok_i      (eng_cfg_ok),       // 配置不合法:起跑时就拒、置 err、不 busy(见 dw_engine 的 cfg_bad)
        .rst_n           (rst_n),
        .S_AXI_AWVALID   (S_AXI_AWVALID),
        .S_AXI_AWREADY   (S_AXI_AWREADY),
        .S_AXI_AWADDR    (S_AXI_AWADDR),
        .S_AXI_WDATA     (S_AXI_WDATA),
        .S_AXI_WVALID    (S_AXI_WVALID),
        .S_AXI_WREADY    (S_AXI_WREADY),
        .S_AXI_WSTRB     (S_AXI_WSTRB),
        .S_AXI_BRESP     (S_AXI_BRESP),
        .S_AXI_BVALID    (S_AXI_BVALID),
        .S_AXI_BREADY    (S_AXI_BREADY),
        .S_AXI_ARVALID   (S_AXI_ARVALID),
        .S_AXI_ARREADY   (S_AXI_ARREADY),
        .S_AXI_ARADDR    (S_AXI_ARADDR),
        .S_AXI_RDATA     (S_AXI_RDATA),
        .S_AXI_RRESP     (S_AXI_RRESP),
        .S_AXI_RVALID    (S_AXI_RVALID),
        .S_AXI_RREADY    (S_AXI_RREADY),
        .start           (eng_start),
        .subfunc         (),                 // 只有一个子功能
        .act_fmt         (),                 // 只支持 INT8
        .wt_fmt          (),
        .out_fmt         (),
        .done_i          (eng_done),
        .err_i           (eng_err),
        .berr_i          (bus_err),
        .done_o          (done_o),
        .in_base         (in_base),
        .out_base        (out_base),
        .wt_base         (wt_base),
        .param_base      (param_base),
        .in_line_stride  (in_line_stride),
        .out_line_stride (out_line_stride),
        .ig_stride       (ig_stride),
        .og_stride       (og_stride),
        .wg_stride       (wg_stride),
        .pg_stride       (pg_stride),
        .win             (Win),
        .wout            (Wout),
        .hout            (Hout),
        .hin             (Hin),
        .sy              (Sy),
        .sx              (Sx),
        .px              (Px),
        .py              (Py),
        .ng              (NG),
        .relu            (relu),
        .fuse_en         (),                 // 只有 convdw_shell 用
        .dw_solo         ()
    );


    // mcif 内部按 `log2_AXI_BURST_LEN 出 len,对外零扩展到 AXI4 的 8 位。
    // (不切片直连、让高位悬空 —— 那是别处的写法,这里显式补零。)
    wire [`log2_AXI_BURST_LEN-1:0] mcif_awlen, mcif_arlen;
    assign M_AXI_AWLEN = {{(8-`log2_AXI_BURST_LEN){1'b0}}, mcif_awlen};
    assign M_AXI_ARLEN = {{(8-`log2_AXI_BURST_LEN){1'b0}}, mcif_arlen};

    // ---- 引擎 ----
    wire                                 rd_req_vld, rd_req_rdy;
    wire [`log2_AXI_BURST_LEN+32+32-1:0] rd_req_pkt;
    wire                                 rd_resp_vld, rd_resp_rdy;
    wire [M_AXI_DATA_WIDTH-1:0]          rd_resp_pkt;
    wire                                 wr_req_vld, wr_req_rdy;
    wire [2+`log2_AXI_BURST_LEN+32+M_AXI_DATA_WIDTH-1:0] wr_req_pkt;
    wire                                 wr_rsp_complete;

    dw_engine #(.DW_LANES(DW_LANES), .K(DW_K), .MAX_W(DW_MAX_W)) u_eng (
        .clk             (clk),
        .rst_n           (rst_n),
        .start           (eng_start),
        .done            (eng_done),
        .err             (eng_err),
        .cfg_ok          (eng_cfg_ok),
        .in_base         (in_base),
        .out_base        (out_base),
        .wt_base         (wt_base),
        .param_base      (param_base),
        .Win             (Win[`log2_W-1:0]),
        .Wout            (Wout[`log2_W-1:0]),
        .Hout            (Hout[`log2_H-1:0]),
        .Sy              (Sy),
        .Sx              (Sx),
        .Px              (Px),
        .Py              (Py),
        .Hin             (Hin),
        .relu            (relu),
        .in_line_stride  (in_line_stride),
        .out_line_stride (out_line_stride),
        .NG              (NG),
        .ig_stride       (ig_stride),
        .og_stride       (og_stride),
        .wg_stride       (wg_stride),
        .pg_stride       (pg_stride),
        // 算子融合的流输入口:本壳恒 tie-off(激活恒从 DRAM 来)。
        //   stream_mode=0 → dw_engine 里那三根线完全不参与,激活全部走 MCIF 读。
        //   接上游 convint8 输出流的是融合壳 convdw_shell(ops/convdw),不是这个独立算子壳。
        .stream_mode (1'b0),
        .stream_vld  (1'b0),
        .stream_dat  ({M_AXI_DATA_WIDTH{1'b0}}),
        .stream_rdy  (),
        .rd_req_vld  (rd_req_vld),
        .rd_req_rdy  (rd_req_rdy),
        .rd_req_pkt  (rd_req_pkt),
        .rd_resp_vld (rd_resp_vld),
        .rd_resp_rdy (rd_resp_rdy),
        .rd_resp_pkt (rd_resp_pkt),
        .wr_req_vld  (wr_req_vld),
        .wr_req_rdy  (wr_req_rdy),
        .wr_req_pkt  (wr_req_pkt),
        .wr_rsp_complete(wr_rsp_complete));

    // ---- AXI 主口 ----
    mcif_rd_1r #(.M_AXI_ID_WIDTH(M_AXI_ID_WIDTH), .M_AXI_DATA_WIDTH(M_AXI_DATA_WIDTH)) u_rd (
        .clk          (clk),
        .rst_n        (rst_n),
        .rd_req_vld0  (rd_req_vld),
        .rd_req_rdy0  (rd_req_rdy),
        .rd_req_pkt0  (rd_req_pkt),
        .rd_resp_vld0 (rd_resp_vld),
        .rd_resp_rdy0 (rd_resp_rdy),
        .rd_resp_pkt0 (rd_resp_pkt),
        .rd_fifo_pop0 (rd_resp_vld & rd_resp_rdy),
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
        .M_AXI_RREADY  (M_AXI_RREADY));

    mcif_wr_1w #(.M_AXI_ID_WIDTH(M_AXI_ID_WIDTH), .M_AXI_DATA_WIDTH(M_AXI_DATA_WIDTH)) u_wr (
        .clk         (clk),
        .rst_n       (rst_n),
        .wr_req_vld0 (wr_req_vld),
        .wr_req_rdy0 (wr_req_rdy),
        .wr_req_pkt0 (wr_req_pkt),
        .wr_rsp_complete0 (wr_rsp_complete),
        .M_AXI_AWID    (M_AXI_AWID),
        .M_AXI_AWADDR  (M_AXI_AWADDR),
        .M_AXI_AWLEN   (mcif_awlen),
        .M_AXI_AWSIZE  (M_AXI_AWSIZE),
        .M_AXI_AWBURST (M_AXI_AWBURST),
        .M_AXI_AWLOCK  (M_AXI_AWLOCK),
        .M_AXI_AWCACHE (M_AXI_AWCACHE),
        .M_AXI_AWPROT  (M_AXI_AWPROT),
        .M_AXI_AWQOS   (M_AXI_AWQOS),
        .M_AXI_AWVALID (M_AXI_AWVALID),
        .M_AXI_AWREADY (M_AXI_AWREADY),
        .M_AXI_WDATA   (M_AXI_WDATA),
        .M_AXI_WSTRB   (M_AXI_WSTRB),
        .M_AXI_WLAST   (M_AXI_WLAST),
        .M_AXI_WVALID  (M_AXI_WVALID),
        .M_AXI_WREADY  (M_AXI_WREADY),
        .M_AXI_BID     (M_AXI_BID),
        .M_AXI_BRESP   (M_AXI_BRESP),
        .M_AXI_BVALID  (M_AXI_BVALID),
        .M_AXI_BREADY(M_AXI_BREADY));

endmodule
