//-----------------------------------------------------------------
// axi4_ram_wide.v —— 参数化宽位行为级 AXI4 burst RAM(DATA_WIDTH∈{32,64,128,256})
//-----------------------------------------------------------------
// 与原 axi4_ram.v 等价,但 AXI 数据口宽度 = DATA_WIDTH。内部存储仍是 32-bit 字数组,
//   $readmemh 镜像加载逻辑【完全不变】(make_hex.py 生成的是字寻址镜像)。
//   每个宽 beat = RATIO 个连续 32-bit 字(RATIO = DATA_WIDTH/32)。
//   DATA_WIDTH=32 时 RATIO=1,行为与原 axi4_ram.v 逐字节一致(零回归基线)。
//
// 地址:宽 beat 在地址空间里跨 DATA_WIDTH/8 字节;突发按 INCR/WRAP/FIXED 推进宽 beat。
//   上游(宽 arb / 升宽器)发来的 araddr/awaddr 已对齐到宽 beat 边界。
//-----------------------------------------------------------------
module axi4_ram_wide
#(
     parameter integer DATA_WIDTH = 128
    ,parameter [31:0] MEM_BASE  = 32'h80000000
    ,parameter [31:0] MEM_SIZE  = 32'h04800000
)
(
     input                       clk_i
    ,input                       rst_i
    ,input                       awvalid_i
    ,input  [31:0]               awaddr_i
    ,input  [3:0]                awid_i
    ,input  [7:0]                awlen_i
    ,input  [1:0]                awburst_i
    ,input                       wvalid_i
    ,input  [DATA_WIDTH-1:0]     wdata_i
    ,input  [DATA_WIDTH/8-1:0]   wstrb_i
    ,input                       wlast_i
    ,input                       bready_i
    ,input                       arvalid_i
    ,input  [31:0]               araddr_i
    ,input  [3:0]                arid_i
    ,input  [7:0]                arlen_i
    ,input  [1:0]                arburst_i
    ,input                       rready_i
    ,output                      awready_o
    ,output                      wready_o
    ,output                      bvalid_o
    ,output [1:0]                bresp_o
    ,output [3:0]                bid_o
    ,output                      arready_o
    ,output                      rvalid_o
    ,output [DATA_WIDTH-1:0]     rdata_o
    ,output [1:0]                rresp_o
    ,output [3:0]                rid_o
    ,output                      rlast_o
);

localparam integer RATIO     = DATA_WIDTH/32;     // 每宽 beat 含多少 32-bit 字
localparam integer BEAT_BYTES = DATA_WIDTH/8;     // 宽 beat 字节跨度
localparam MEM_WORDS = MEM_SIZE / 4;
reg [31:0] mem [0:MEM_WORDS-1];

// 读一个宽 beat:从字地址 (a-MEM_BASE)>>2 起取 RATIO 个字拼成 DATA_WIDTH
function [DATA_WIDTH-1:0] mem_rd_wide;
    input [31:0] a;
    integer k; reg [31:0] widx;
    begin
        mem_rd_wide = {DATA_WIDTH{1'b0}};
        if (a >= MEM_BASE && a < (MEM_BASE + MEM_SIZE)) begin
            widx = (a - MEM_BASE) >> 2;
            for (k = 0; k < RATIO; k = k + 1)
                mem_rd_wide[k*32 +: 32] = mem[widx + k];
        end
    end
endfunction

function [31:0] next_addr;
    input [31:0] addr; input [1:0] burst; input [7:0] len;
    reg [31:0] mask;
    begin
        mask = ((len + 1) * BEAT_BYTES) - 1;
        case (burst)
            2'b10:   next_addr = (addr & ~mask) | ((addr + BEAT_BYTES) & mask); // WRAP
            2'b01:   next_addr = addr + BEAT_BYTES;                             // INCR
            default: next_addr = addr;                                         // FIXED
        endcase
    end
endfunction

//------------- 读通道 -------------
localparam R_IDLE = 1'b0, R_READ = 1'b1;
reg        rstate;
reg [31:0] rd_addr;
reg [7:0]  rd_len, rd_cnt;
reg [3:0]  rd_id;
reg [1:0]  rd_burst;

always @(posedge clk_i or posedge rst_i) begin
    if (rst_i) begin rstate <= R_IDLE; rd_cnt <= 0; end
    else case (rstate)
        R_IDLE: if (arvalid_i) begin
            rd_addr <= araddr_i & ~(BEAT_BYTES-1); rd_len <= arlen_i;
            rd_id <= arid_i; rd_burst <= arburst_i; rd_cnt <= 0; rstate <= R_READ;
        end
        R_READ: if (rready_i) begin
            if (rd_cnt == rd_len) rstate <= R_IDLE;
            else begin rd_addr <= next_addr(rd_addr, rd_burst, rd_len); rd_cnt <= rd_cnt + 1; end
        end
    endcase
end
assign arready_o = (rstate == R_IDLE);
assign rvalid_o  = (rstate == R_READ);
assign rdata_o   = mem_rd_wide(rd_addr);
assign rlast_o   = (rd_cnt == rd_len);
assign rid_o     = rd_id;

//------------- 写通道 -------------
localparam W_IDLE = 2'd0, W_DATA = 2'd1, W_RESP = 2'd2;
reg [1:0]  wstate;
reg [31:0] wr_addr;
reg [7:0]  wr_len;
reg [3:0]  wr_id;
reg [1:0]  wr_burst;
integer    bi;

// 仿真魔术退出:程序写 SIM_EXIT_ADDR(DRAM+64MB;链接脚本 32M 之外、本模型 72M 之内,
//   见 sdk/baremetal/bm.h 的 sim_exit)→ 记下 code,留 ~200k 拍让 UART 尾字符串完再 $finish。
localparam [31:0] SIM_EXIT_ADDR = MEM_BASE + 32'h0400_0000;
// +DUMP=<文件> +DUMP_BASE=<十六进制地址> +DUMP_WORDS=<字数>:捕获退出魔术写、$finish 之前把这片 DRAM 用 $writememh
//   导出(整层仿真拿它检查结果,见 models/mx/mx_layer_check.py)。不给 +DUMP 时什么都不做。
reg [4095:0] dump_path;
reg [31:0]   dump_base, dump_words;
reg          dump_en;
initial begin
    dump_en = $value$plusargs("DUMP=%s", dump_path);
    if (!$value$plusargs("DUMP_BASE=%h", dump_base))  dump_base  = MEM_BASE;
    if (!$value$plusargs("DUMP_WORDS=%d", dump_words)) dump_words = 32'd1024;
end
reg        exit_seen;
reg [31:0] exit_code;
reg [17:0] exit_cnt;
always @(posedge clk_i or posedge rst_i) begin
    if (rst_i) exit_cnt <= 18'd0;
    else if (exit_seen) begin
        exit_cnt <= exit_cnt + 18'd1;
        if (exit_cnt == 18'd0)
            $display("\n[axi4_ram_wide] 捕获仿真退出魔术写 @0x%08x code=0x%08x(低16位=%0d)",
                     SIM_EXIT_ADDR, exit_code, exit_code[15:0]);
        if (exit_cnt == 18'h30000) begin
            if (dump_en) begin
                $writememh(dump_path, mem, (dump_base - MEM_BASE) >> 2, ((dump_base - MEM_BASE) >> 2) + dump_words - 1);
                $display("[axi4_ram_wide] +DUMP:0x%08x 起 %0d 个字 -> %0s", dump_base, dump_words, dump_path);
            end
            $finish;
        end
    end
end

always @(posedge clk_i or posedge rst_i) begin
    if (rst_i) begin wstate <= W_IDLE; exit_seen <= 1'b0; end
    else case (wstate)
        W_IDLE: if (awvalid_i) begin
            wr_addr <= awaddr_i & ~(BEAT_BYTES-1); wr_len <= awlen_i;
            wr_id <= awid_i; wr_burst <= awburst_i; wstate <= W_DATA;
        end
        W_DATA: if (wvalid_i) begin
            if (wr_addr >= MEM_BASE && wr_addr < (MEM_BASE + MEM_SIZE))
                for (bi = 0; bi < BEAT_BYTES; bi = bi + 1)
                    if (wstrb_i[bi])
                        mem[((wr_addr - MEM_BASE) >> 2) + (bi>>2)][(bi%4)*8 +: 8] <= wdata_i[bi*8 +: 8];
            if (!exit_seen && wr_addr <= SIM_EXIT_ADDR && SIM_EXIT_ADDR + 4 <= wr_addr + BEAT_BYTES
                && wstrb_i[SIM_EXIT_ADDR - wr_addr]) begin
                exit_seen <= 1'b1;
                exit_code <= wdata_i[(SIM_EXIT_ADDR - wr_addr)*8 +: 32];
            end
            wr_addr <= next_addr(wr_addr, wr_burst, wr_len);
            if (wlast_i) wstate <= W_RESP;
        end
        W_RESP: if (bready_i) wstate <= W_IDLE;
    endcase
end
assign awready_o = (wstate == W_IDLE);
assign wready_o  = (wstate == W_DATA);
assign bvalid_o  = (wstate == W_RESP);
assign bid_o     = wr_id;

//------------- +AXI_AUDIT:协议严格性审计 -------------
// 本模型宽容(写只认 WLAST 不看 AWLEN;不查 FIXED/4KB)——MIG/CDC 严格。上板挂死
// 而仿真通过时,开 +AXI_AUDIT 重跑,揪出"仿真宽容掩盖"的协议违规。
reg audit_en;
initial audit_en = $test$plusargs("AXI_AUDIT");
reg [8:0] aud_wbeats;
always @(posedge clk_i or posedge rst_i) begin
    if (rst_i) aud_wbeats <= 9'd0;
    else if (audit_en) begin
        if (wstate == W_IDLE && awvalid_i) begin
            aud_wbeats <= 9'd0;
            if (awburst_i == 2'b00 || awburst_i == 2'b11)
                $display("[AXI_AUDIT] 违规:AWBURST=%0d(FIXED/保留) @0x%08x t=%0t", awburst_i, awaddr_i, $time);
            if (awburst_i == 2'b01 && (((awaddr_i & 32'hFFF) + ((awlen_i+9'd1)*BEAT_BYTES)) > 4096))
                $display("[AXI_AUDIT] 违规:写burst跨4KB @0x%08x len=%0d t=%0t", awaddr_i, awlen_i, $time);
        end
        if (wstate == W_DATA && wvalid_i) begin
            aud_wbeats <= aud_wbeats + 9'd1;
            if (wlast_i && (aud_wbeats != {1'b0, wr_len}))
                $display("[AXI_AUDIT] ★违规:WLAST位置错,已收%0d拍后置LAST,AWLEN=%0d(应第%0d拍LAST) @0x%08x t=%0t",
                         aud_wbeats, wr_len, wr_len+9'd1, wr_addr, $time);
            if (!wlast_i && (aud_wbeats == {1'b0, wr_len}))
                $display("[AXI_AUDIT] ★违规:到AWLEN+1拍仍无WLAST,AWLEN=%0d @0x%08x t=%0t", wr_len, wr_addr, $time);
        end
        if (rstate == R_IDLE && arvalid_i) begin
            if (arburst_i == 2'b00 || arburst_i == 2'b11)
                $display("[AXI_AUDIT] 违规:ARBURST=%0d(FIXED/保留) @0x%08x t=%0t", arburst_i, araddr_i, $time);
            if (arburst_i == 2'b01 && (((araddr_i & 32'hFFF) + ((arlen_i+9'd1)*BEAT_BYTES)) > 4096))
                $display("[AXI_AUDIT] 违规:读burst跨4KB @0x%08x len=%0d t=%0t", araddr_i, arlen_i, $time);
        end
    end
end

//------------- 镜像加载(与原 axi4_ram 完全一致)-------------
integer    i;
reg [4095:0] image_path;
reg [4095:0] disk_path;
initial begin
    for (i = 0; i < MEM_WORDS; i = i + 1) mem[i] = 32'h0;
    // +MEMRAND:模拟真板"DDR 非零残留"(上电随机/上轮程序残数据)。仿真默认全零
    //   会掩盖"程序没初始化但硬件会读"的区域(板上 conv28 全零疑此)。
    //   LCG 伪随机,+MEMRAND=<seed> 可换种子;IMAGE/DISK 随后按地址覆盖,程序区不受影响。
    begin : g_memrand
        reg [31:0] memrand_seed;
        if ($value$plusargs("MEMRAND=%d", memrand_seed)) begin
            if (memrand_seed == 0) memrand_seed = 32'hDEADBEEF;
            for (i = 0; i < MEM_WORDS; i = i + 1) begin
                memrand_seed = memrand_seed * 32'd1664525 + 32'd1013904223;
                mem[i] = memrand_seed;
            end
            $display("[axi4_ram_wide] +MEMRAND:DRAM 预填 LCG 伪随机(模拟真板残留)");
        end
    end
    if (!$value$plusargs("IMAGE=%s", image_path)) image_path = "image.hex";
    $readmemh(image_path, mem);
    $display("[axi4_ram_wide] loaded %0s into DRAM @0x%08x (%0d MB) DATA_WIDTH=%0d",
             image_path, MEM_BASE, MEM_SIZE>>20, DATA_WIDTH);
    if ($value$plusargs("DISK=%s", disk_path)) begin
        $readmemh(disk_path, mem);
        $display("[axi4_ram_wide] loaded disk %0s (programs cpio @ top of DRAM)", disk_path);
    end
end


    // 响应出错注入(总线出错位 STATUS.berr 的对拍用;缺省 0 = 从不注入,行为不变):
    //   +rerr_beat=N  第 N 次读数据握手(从 1 数)那一拍 RRESP = SLVERR(2'b10);
    //   +berr_resp=N  第 N 次写响应握手那一拍 BRESP = SLVERR。
    integer inj_rerr_beat, inj_berr_resp, inj_r_n, inj_b_n;
    initial begin
        if (!$value$plusargs("rerr_beat=%d", inj_rerr_beat)) inj_rerr_beat = 0;
        if (!$value$plusargs("berr_resp=%d", inj_berr_resp)) inj_berr_resp = 0;
        inj_r_n = 0; inj_b_n = 0;
    end
    always @(posedge clk_i) begin
        if (rvalid_o && rready_i) inj_r_n = inj_r_n + 1;
        if (bvalid_o && bready_i) inj_b_n = inj_b_n + 1;
    end
    assign rresp_o = (inj_rerr_beat != 0 && inj_r_n + 1 == inj_rerr_beat) ? 2'b10 : 2'b00;
    assign bresp_o = (inj_berr_resp != 0 && inj_b_n + 1 == inj_berr_resp) ? 2'b10 : 2'b00;

endmodule
