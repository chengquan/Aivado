module tb_fp16_bypass;
  reg [255:0] w; wire [255:0] o; wire ed,ec,eu; integer i,err;
  common_misc_wt_ecc_fp16_dec dut(.word_i(w),.rad_on_i(1'b0),.wt_o(o),
        .err_detected_o(ed),.err_corrected_o(ec),.err_uncorrectable_o(eu));
  initial begin
    err=0;
    for(i=0;i<20000;i=i+1) begin
      w={$random,$random,$random,$random,$random,$random,$random,$random}; #1;
      if(o!==w || {ed,ec,eu}!==3'b000) err=err+1;
    end
    if(err==0) $display("bypass PASS: rad_on=0 时 20000 例位精确直通,标志恒零");
    else $display("bypass FAIL: %0d",err);
    $finish;
  end
endmodule
