module tb_repair;
  localparam W=256, A=12;
  reg clk=0, rst_n=0, rad=1, corr=0, vld=0, gnt=0;
  reg [W-1:0] fixed; reg [A-1:0] addr;
  wire req; wire [A-1:0] wa; wire [W-1:0] wd; wire [15:0] cnt;
  integer i, reqs;
  common_misc_wt_ecc_repair #(.W(W),.A(A)) dut(.clk(clk),.rst_n(rst_n),.rad_on_i(rad),
     .err_corrected_i(corr),.fixed_word_i(fixed),.rd_addr_i(addr),.rd_vld_i(vld),
     .wb_req_o(req),.wb_addr_o(wa),.wb_data_o(wd),.wb_gnt_i(gnt),.repair_cnt_o(cnt));
  always #5 clk=~clk;
  initial begin
    #12 rst_n=1;
    // ① 一次可纠错误 → 应发起写回请求,地址/数据正确
    fixed=256'hDEAD_BEEF; addr=12'h123; corr=1; vld=1; @(posedge clk); #1; corr=0; vld=0;
    @(posedge clk); #1;
    $display("① 检出后发请求: req=%b addr=%h 数据对=%b %s",
             req, wa, (wd==256'hDEAD_BEEF), (req && wa==12'h123)?"[OK]":"[FAIL]");
    // ② 授权后应撤请求并计数
    gnt=1; @(posedge clk); #1; gnt=0; @(posedge clk); #1;
    $display("② 授权后撤请求: req=%b 计数=%0d %s", req, cnt, (!req && cnt==1)?"[OK]":"[FAIL]");
    // ③ 开关关闭时完全静默
    rad=0; corr=1; vld=1; @(posedge clk); #1; corr=0; vld=0; @(posedge clk); #1;
    $display("③ rad_on=0 时静默: req=%b %s", req, (!req)?"[OK]":"[FAIL]");
    rad=1;
    // ④ busy 期间新请求被丢弃(不覆盖正在进行的)
    fixed=256'h1111; addr=12'h001; corr=1; vld=1; @(posedge clk); #1; corr=0; vld=0; @(posedge clk); #1;
    fixed=256'h2222; addr=12'h002; corr=1; vld=1; @(posedge clk); #1; corr=0; vld=0; @(posedge clk); #1;
    $display("④ busy 期间不被覆盖: addr=%h %s", wa, (wa==12'h001)?"[OK]":"[FAIL]");
    $finish;
  end
endmodule
