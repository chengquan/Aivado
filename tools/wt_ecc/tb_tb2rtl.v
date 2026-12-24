// 用 tb 里那段编码逻辑生成码字,喂给 RTL 解码器,看能否还原
module tb_tb2rtl;
  localparam CI_TIN=16, DBITS=80, RBITS=7;
  reg [127:0] word; wire [127:0] wt_o; wire ed,ec,eu;
  integer i,k,j,err,t; reg signed [7:0] wg [0:15];
  reg [DBITS-1:0] dat; reg [RBITS-1:0] chk; reg par;
  integer pos [0:DBITS-1]; integer p,cnt;
  common_misc_wt_ecc80_dec dut(.word_i(word),.rad_on_i(1'b1),.wt_o(wt_o),
                   .err_detected_o(ed),.err_corrected_o(ec),.err_uncorrectable_o(eu));
  initial begin
    p=1; cnt=0;
    while(cnt<DBITS) begin
      if(p & (p-1)) begin pos[cnt]=p; cnt=cnt+1; end
      p=p+1;
    end
    err=0;
    for(t=0;t<500;t=t+1) begin
      for(i=0;i<16;i=i+1) begin wg[i] = $random; wg[i] = $signed(wg[i][4:0]); end  // -16..15
      for(i=0;i<16;i=i+1) for(k=0;k<5;k=k+1) dat[i*5+k] = wg[i][k];
      chk = 0;
      for(i=0;i<DBITS;i=i+1) for(j=0;j<RBITS;j=j+1)
        if((pos[i]>>j)&1) chk[j] = chk[j] ^ dat[i];
      par = ^dat ^ ^chk;
      word = 0; word[DBITS-1:0]=dat; word[DBITS+RBITS-1:DBITS]=chk; word[DBITS+RBITS]=par;
      #1;
      for(i=0;i<16;i=i+1)
        if($signed(wt_o[i*8 +: 8]) !== wg[i]) begin
          err=err+1;
          if(err<3) $display("MISM t=%0d i=%0d got=%0d exp=%0d", t,i,$signed(wt_o[i*8+:8]),wg[i]);
        end
    end
    if(err==0) $display("tb编码 -> RTL解码: 500x16 权重全部还原正确");
    else $display("FAIL: %0d 个权重不符", err);
    $finish;
  end
endmodule
