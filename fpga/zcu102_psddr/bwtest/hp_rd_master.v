// hp_rd_master.v —— PS 的一个 HP 口上的纯读压测主机(带宽实验用,不进交付 bit)。
//   start 上升沿开始一轮:从 BASE 起连续发 2^log2_bursts 笔 INCR 读突发,每笔 arlen+1 拍 × 16 字节,
//   最多 max_out 笔同时在途;rready 恒为 1。读回的数据不用,只数拍数和错误响应。
//   cycles = 从开始到最后一笔的最后一拍回来的周期数;带宽 = beats × 16 B / (cycles / f_clk)。
module hp_rd_master #(
    parameter [48:0] BASE = 49'h0_1000_0000          // PS-DDR 物理地址(HP 口 49 位)
) (
    input  wire        clk,                          // 时钟
    input  wire        start,                        // VIO 给的电平,上升沿开始
    input  wire        en,                           // 这个口参不参加本轮
    input  wire [4:0]  max_out,                      // 最多几笔读同时在途(1..16)
    input  wire [7:0]  len,                          // 每笔的 ARLEN(拍数 - 1)
    input  wire [4:0]  log2_bursts,                  // 本轮总笔数 = 2^log2_bursts
    output reg  [31:0] cycles = 32'd0,
    output reg  [31:0] beats  = 32'd0,
    output reg  [7:0]  errs   = 8'd0,                // RRESP 非 OKAY 的拍数(饱和在 255)
    output reg         done   = 1'b0,
    // ---- AXI4 读通道(写通道在顶层接死)----
    output wire [5:0]  arid,                         // 读地址通道:事务 ID
    output wire [48:0] araddr,                       // 读地址通道:首拍地址
    output wire [7:0]  arlen,                        // 读地址通道:突发拍数 - 1
    output wire [2:0]  arsize,                       // 读地址通道:每拍字节数(log2)
    output wire [1:0]  arburst,                      // 读地址通道:突发类型
    output wire        arlock,                       // 读地址通道:锁定类型
    output wire [3:0]  arcache,                      // 读地址通道:缓存属性
    output wire [2:0]  arprot,                       // 读地址通道:保护属性
    output wire [3:0]  arqos,                        // 读地址通道:QoS
    output reg         arvalid = 1'b0,
    input  wire        arready,                      // 读地址通道:就绪
    input  wire [1:0]  rresp,                        // 读数据通道:响应码
    input  wire        rlast,                        // 读数据通道:突发的最后一拍
    input  wire        rvalid,                       // 读数据通道:有效
    output wire        rready                        // 读数据通道:就绪
);
    reg        start_q   = 1'b0;
    reg        run       = 1'b0;
    reg [31:0] issued    = 32'd0;                     // 已握手的 AR 笔数
    reg [31:0] completed = 32'd0;                     // 已收完最后一拍的笔数
    reg [5:0]  outst     = 6'd0;                      // 在途笔数
    reg [48:0] addr      = 49'd0;

    wire [31:0] total    = 32'd1 << log2_bursts;
    wire [48:0] stride   = {37'd0, len, 4'd0} + 49'd16;  // (len + 1) × 16 字节
    wire        go       = start & ~start_q & en;
    wire        ar_fire  = arvalid & arready;
    wire        r_fire   = rvalid;                      // rready 恒为 1
    wire        rl_fire  = rvalid & rlast;
    wire [31:0] issued_n = issued + {31'd0, ar_fire};
    wire [5:0]  outst_n  = outst + {5'd0, ar_fire} - {5'd0, rl_fire};
    wire [31:0] compl_n  = completed + {31'd0, rl_fire};

    assign arid    = 6'd0;
    assign araddr  = addr;
    assign arlen   = len;
    assign arsize  = 3'b100;                           // 16 字节一拍
    assign arburst = 2'b01;                            // INCR
    assign arlock  = 1'b0;
    assign arcache = 4'b0011;
    assign arprot  = 3'b000;
    assign arqos   = 4'b0000;
    assign rready  = 1'b1;

    always @(posedge clk) begin
        start_q <= start;
        if (go) begin
            run <= 1'b1; done <= 1'b0; arvalid <= 1'b0;
            issued <= 32'd0; completed <= 32'd0; outst <= 6'd0; addr <= BASE;
            cycles <= 32'd0; beats <= 32'd0; errs <= 8'd0;
        end else if (run) begin
            cycles    <= cycles + 32'd1;
            issued    <= issued_n;
            outst     <= outst_n;
            completed <= compl_n;
            if (ar_fire) addr <= addr + stride;
            // arvalid 一旦拉高,只有握手之后才会因为条件变化而落下(AXI 要求 valid 等到 ready)
            arvalid   <= (issued_n < total) && (outst_n < {1'b0, max_out});
            if (r_fire) begin
                beats <= beats + 32'd1;
                if (rresp != 2'b00 && errs != 8'hFF) errs <= errs + 8'd1;
            end
            if (compl_n == total) begin run <= 1'b0; done <= 1'b1; arvalid <= 1'b0; end
        end
    end
endmodule
