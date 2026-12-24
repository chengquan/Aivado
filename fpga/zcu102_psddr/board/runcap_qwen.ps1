# runcap_qwen.ps1 -- program acc_qwen.bin (@0x80000000) over serial, run, capture. Weights
#   (qwen_hw.bin, 1.26GB @ PS-DDR 0x0 / RISC-V window 0xC0000000) are loaded SEPARATELY via
#   load_sd_any.tcl qwen or load_jtag_any.tcl qwen (serial-loading 1.26GB would take hours) -> ALWAYS
#   run this with -SkipWeights. Program ends with return_to_loader (boot ROM @0x8F000000) so the
#   PS-DDR weights persist across program swaps.
#   usage: ...-File runcap_qwen.ps1 -Prog sdk\baremetal\build\acc_qwen.bin -SkipWeights [-CapSec 900]
#   (python aivado.py deploy qwen05b --skip-weights does the same, driven by the manifest)
param(
  [Parameter(Mandatory=$true)][string]$Prog,
  [string]$Weights = "",           # default: models\qwen_hw.bin (resolved below)
  [switch]$SkipWeights,
  [string]$Port    = "COM12",
  [int]   $Baud    = 1000000,
  [string]$Until   = "Qwen done",
  [int]   $CapSec  = 900
)
$ErrorActionPreference="Stop"
# Resolved here, not in param(): Windows PowerShell 5.1 leaves $PSScriptRoot empty inside param()
# defaults of a script that uses [Parameter()] (as -Prog does).
if (-not $Weights) { $Weights = Join-Path $PSScriptRoot "..\..\..\models\qwen_hw.bin" }
$WT_ADDR=3221225472; $PROG_ADDR=2147483648        # 0xC0000000 (PS-DDR window) / 0x80000000 (PL-DDR prog)
function LE32([int64]$v){ return [System.BitConverter]::GetBytes([uint32]($v -band 0xFFFFFFFF)) }

$sp=New-Object System.IO.Ports.SerialPort $Port,$Baud,([System.IO.Ports.Parity]::None),8,([System.IO.Ports.StopBits]::One)
$sp.ReadTimeout=8000; $sp.WriteTimeout=1200000; $sp.ReadBufferSize=8388608; $sp.WriteBufferSize=8388608
$sp.Open(); Start-Sleep -Milliseconds 400
$sp.ReadTimeout=300
$b=New-Object System.Text.StringBuilder; $dl=(Get-Date).AddSeconds(2)
while((Get-Date) -lt $dl){ try{ $c=$sp.ReadByte(); [void]$b.Append([char]$c) }catch{} }
Write-Host ("[uart] {0}@{1} banner={2}" -f $Port,$Baud,($b.ToString().Trim() -replace "[^\x20-\x7E]"," "))
$sp.DiscardInBuffer(); $sp.ReadTimeout=8000

function Send-R([int64]$addr,[byte[]]$data,[string]$tag){
  $n=$data.Length
  $hdr=New-Object byte[] 9; $hdr[0]=0x52
  [Array]::Copy((LE32 $addr),0,$hdr,1,4); [Array]::Copy((LE32 $n),0,$hdr,5,4)
  $sp.Write($hdr,0,9)
  $t0=Get-Date; $chunk=65536; $off=0
  while($off -lt $n){ $len=[Math]::Min($chunk,$n-$off); $sp.Write($data,$off,$len); $off+=$len
    if(($off % 16777216) -lt $chunk){ Write-Host ("`r  ...{0:N0}/{1:N0} MB" -f ($off/1MB),($n/1MB)) -NoNewline } }
  $sum=[uint64]0; foreach($x in $data){ $sum+=$x }
  $sp.Write((LE32 ([int64]($sum % 4294967296))),0,4)
  $sp.ReadTimeout=180000
  $k=$sp.ReadByte()
  $sp.ReadTimeout=8000
  if($k -ne 0x4B){ Write-Host ("`nR ack fail ({0}): {1}" -f $tag,$k) -ForegroundColor Red; $sp.Close(); exit 3 }
  Write-Host ("`n[load] {0}: {1} bytes -> 0x{2:X8} OK ({3:N1}s)" -f $tag,$n,$addr,((Get-Date)-$t0).TotalSeconds)
}

if(-not $SkipWeights){ Send-R $WT_ADDR ([System.IO.File]::ReadAllBytes($Weights)) "weights" }
else { Write-Host "[load] weights SKIPPED (persist in PS-DDR from load_qwen_jtag/sd)" }
Send-R $PROG_ADDR ([System.IO.File]::ReadAllBytes($Prog)) "prog"

$sp.DiscardInBuffer()
$g=New-Object byte[] 5; $g[0]=0x47; [Array]::Copy((LE32 $PROG_ADDR),0,$g,1,4); $sp.Write($g,0,5)
$tgo=Get-Date
Write-Host ("=== go 0x80000000; capture until '{0}' ===" -f $Until)
$sp.ReadTimeout=500
$out=New-Object System.Text.StringBuilder
$line=New-Object System.Text.StringBuilder
$genT=New-Object System.Collections.ArrayList     # per "gen id" line arrival timestamps
$last=Get-Date; $hard=(Get-Date).AddSeconds($CapSec); $done=$false
while((Get-Date) -lt $hard){
  try{ $c=$sp.ReadByte(); $last=Get-Date }
  catch{ if(((Get-Date)-$last).TotalSeconds -gt 60){ Write-Host "`n[stall] 60s silence" -ForegroundColor Yellow; break }; continue }
  if($c -ge 32 -or $c -eq 10 -or $c -eq 13){ [void]$out.Append([char]$c); Write-Host -NoNewline ([char]$c) }
  if($c -eq 10){
    $ls=$line.ToString()
    if($ls.Contains("gen id=")){ [void]$genT.Add([pscustomobject]@{t=(Get-Date); line=$ls.Trim()}) }
    [void]$line.Clear()
  } elseif($c -ge 32){ [void]$line.Append([char]$c) }
  if($out.ToString().Contains($Until)){ $done=$true }
  if($done -and ($c -eq 10)){ break }
}
Write-Host "`n==================== END ===================="
if($genT.Count -ge 2){
  Write-Host "`n[WALL per-token]"
  $prev=$tgo
  for($i=0;$i -lt $genT.Count;$i++){
    $dt=($genT[$i].t - $prev).TotalSeconds
    $tag = if($i -eq 0){"prefill+tok0"}else{"decode"}
    Write-Host ("  tok{0}: +{1:N3}s ({2})  {3}" -f $i,$dt,$tag,$genT[$i].line)
    $prev=$genT[$i].t
  }
  if($genT.Count -ge 3){
    $decWall=($genT[$genT.Count-1].t - $genT[0].t).TotalSeconds
    $ndec=$genT.Count-1
    Write-Host ("`n[DECODE] {0} tokens in {1:N3}s = {2:N3}s/tok = {3:N2} tok/s  (prefill+tok0={4:N3}s)" -f $ndec,$decWall,($decWall/$ndec),($ndec/$decWall),(($genT[0].t-$tgo).TotalSeconds))
  }
}
$sp.Close()
