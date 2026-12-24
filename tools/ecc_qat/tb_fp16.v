module tb_fp16;
  reg [255:0] raw [0:4095]; reg [255:0] exp [0:4095]; reg [2:0] flg [0:4095];
  reg [255:0] w; wire [255:0] o; wire ed,ec,eu;
  integer i,err;
  common_misc_wt_ecc_fp16_dec dut(.word_i(w),.rad_on_i(1'b1),.wt_o(o),
        .err_detected_o(ed),.err_corrected_o(ec),.err_uncorrectable_o(eu));
  initial begin
    $readmemh("fp16_raw.hex",raw); $readmemh("fp16_exp.hex",exp); $readmemb("fp16_flg.hex",flg);
    err=0;
    for(i=0;i<3000;i=i+1) begin
      w=raw[i]; #1;
      if(o!==exp[i] || {ed,ec,eu}!==flg[i]) begin
        err=err+1;
        if(err<4) $display("MISM i=%0d flag got=%b exp=%b", i, {ed,ec,eu}, flg[i]);
      end
    end
    if(err==0) $display("tb_fp16 PASS: 3000 向量与 Python 模型逐位一致");
    else       $display("tb_fp16 FAIL: %0d 例不一致", err);
    $finish;
  end
endmodule
