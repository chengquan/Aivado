# serve_test.ps1 -- load acc_qwen_serve.bin, then drive TWO A5 5A requests back-to-back.
#   Validates: serve protocol + golden ids + per-request statelessness (KV rewritten each prefill).
#   Golden: prompt [785,6722,315,9625,374] n_gen=8 -> [12095,13,1084,374,279,7772,3283,304]
param(
  [string]$Prog = (Join-Path $PSScriptRoot "..\..\..\sdk\baremetal\build\acc_qwen_serve.bin"),
  [string]$Port = "COM12",
  [int]   $Baud = 1000000
)
$ErrorActionPreference="Stop"
$PROG_ADDR=2147483648   # 0x80000000
function LE32([int64]$v){ [System.BitConverter]::GetBytes([uint32]($v -band 0xFFFFFFFF)) }

$sp=New-Object System.IO.Ports.SerialPort $Port,$Baud,([System.IO.Ports.Parity]::None),8,([System.IO.Ports.StopBits]::One)
$sp.ReadTimeout=8000; $sp.WriteTimeout=1200000; $sp.ReadBufferSize=8388608; $sp.WriteBufferSize=8388608
$sp.Open(); Start-Sleep -Milliseconds 400; $sp.DiscardInBuffer()

# ---- load program via loader R + jump G (same as runcap) ----
$data=[System.IO.File]::ReadAllBytes($Prog)
$hdr=New-Object byte[] 9; $hdr[0]=0x52
[Array]::Copy((LE32 $PROG_ADDR),0,$hdr,1,4); [Array]::Copy((LE32 $data.Length),0,$hdr,5,4)
$sp.Write($hdr,0,9); $sp.Write($data,0,$data.Length)
$sum=[uint64]0; foreach($x in $data){ $sum+=$x }
$sp.Write((LE32 ([int64]($sum % 4294967296))),0,4)
$k=$sp.ReadByte(); if($k -ne 0x4B){ Write-Host "R ack fail: $k" -ForegroundColor Red; $sp.Close(); exit 3 }
Write-Host "[load] $($data.Length) bytes OK"
$sp.DiscardInBuffer()
$g=New-Object byte[] 5; $g[0]=0x47; [Array]::Copy((LE32 $PROG_ADDR),0,$g,1,4); $sp.Write($g,0,5)

function Read-Until([string]$marker,[int]$sec){
  $b=New-Object System.Text.StringBuilder; $dl=(Get-Date).AddSeconds($sec); $sp.ReadTimeout=300
  while((Get-Date) -lt $dl){
    try{ $c=$sp.ReadByte() }catch{ continue }
    [void]$b.Append([char]$c)
    if($b.ToString().Contains($marker)){ return $b.ToString() }
  }
  return $b.ToString()  # timeout; caller checks
}

# ---- wait for banner + first READY ----
$boot = Read-Until "<<READY>>" 60
Write-Host ("[boot] " + (($boot -split "`n" | Select-Object -First 6) -join " | "))
if(-not $boot.Contains("<<READY>>")){ Write-Host "NO READY" -ForegroundColor Red; $sp.Close(); exit 4 }

# ---- drive request: A5 5A + <HH>(np,ng) + i32 ids ----
function Send-Req([int[]]$ids,[int]$ngen){
  $pkt = New-Object System.Collections.Generic.List[byte]
  $pkt.Add(0xA5); $pkt.Add(0x5A)
  $pkt.AddRange([System.BitConverter]::GetBytes([uint16]$ids.Length))
  $pkt.AddRange([System.BitConverter]::GetBytes([uint16]$ngen))
  foreach($i in $ids){ $pkt.AddRange([System.BitConverter]::GetBytes([int32]$i)) }
  $sp.Write($pkt.ToArray(),0,$pkt.Count)
}
$prompt = @(785,6722,315,9625,374)
$golden = @(12095,13,1084,374,279,7772,3283,304)

for($r=1; $r -le 2; $r++){
  $sw=[Diagnostics.Stopwatch]::StartNew()
  Send-Req $prompt 8
  $resp = Read-Until "<<DONE>>" 60
  $sw.Stop()
  $seg = $resp
  $gi = $seg.IndexOf("<<GEN>>"); if($gi -ge 0){ $seg = $seg.Substring($gi+7) }
  $di = $seg.IndexOf("<<DONE>>"); if($di -ge 0){ $seg = $seg.Substring(0,$di) }
  $ids = @($seg -split "[^\d]+" | Where-Object { $_ -ne "" } | ForEach-Object { [int]$_ })
  $ok = (($ids -join ",") -eq ($golden -join ","))
  Write-Host ("[req$r] {0:N1}s ids=[{1}]  {2}" -f $sw.Elapsed.TotalSeconds, ($ids -join ","), $(if($ok){"GOLDEN-OK"}else{"MISMATCH"})) -ForegroundColor $(if($ok){"Green"}else{"Red"})
  # wait for next READY before req2
  $rd = Read-Until "<<READY>>" 20
  if(-not $rd.Contains("<<READY>>") -and $r -lt 2){ Write-Host "no READY after req$r" -ForegroundColor Red }
}
$sp.Close()
Write-Host "==== serve_test end ===="
