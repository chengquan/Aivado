# runcap.ps1 -- ONE manifest-driven board runner for every model (replaces the per-model
#   runcap_qwen/deit/resnet20/vggpc copies, whose only differences were parameters).
#   Protocol (identical across all boards' resident serial loaders):
#     T[addr,len] DDR self-test -> 'K'   (optional, manifest.selftest)
#     R[addr,len,data,sum32]    -> 'K'   (load a file to an address; chunked, progress for big files)
#     G[addr]                            (jump; then capture UART until manifest.until / cap_sec)
#   usage: powershell -File runcap.ps1 -Manifest models\deploy\<model>.json
#            [-SkipWeights] [-Prog override.bin] [-Port COMx] [-CapSec n] [-LogOut file]
#   -LogOut writes the captured UART text to a file (UTF-8). `aivado deploy` passes it for manifests with a
#   "golden_check" section (MX LLMs, teacher-forced check in models/mx/mx_teacher_force.py, run after this script).
#   Manifest paths are relative to the repo root (this script's ..\..). -SkipWeights skips loads
#   marked "skippable" (weights persisting in DDR across program swaps).
param(
  [Parameter(Mandatory=$true)][string]$Manifest,
  [switch]$SkipWeights,
  [string]$Prog = "",
  [string]$Port = "",
  [int]   $CapSec = 0,
  [string]$LogOut = ""
)
$ErrorActionPreference="Stop"
$ROOT = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
function AbsPath([string]$p){ if([System.IO.Path]::IsPathRooted($p)){ return $p } return (Join-Path $ROOT $p) }
$M = Get-Content (AbsPath $Manifest) -Raw | ConvertFrom-Json
if($Port -eq ""){ $Port = $M.port }
if($CapSec -eq 0){ $CapSec = [int]$M.cap_sec }
if($Prog -eq ""){ $Prog = $M.prog }
$Baud = [int]$M.baud
$GO   = [Convert]::ToInt64($M.go, 16)
$Until= [string]$M.until
function LE32([int64]$v){ return [System.BitConverter]::GetBytes([uint32]($v -band 0xFFFFFFFF)) }

$sp=New-Object System.IO.Ports.SerialPort $Port,$Baud,([System.IO.Ports.Parity]::None),8,([System.IO.Ports.StopBits]::One)
$sp.ReadTimeout=8000; $sp.WriteTimeout=1200000; $sp.ReadBufferSize=8388608; $sp.WriteBufferSize=8388608
#   口打不开时别只抛 .NET 原始异常:把本机真有的口列出来,给出下一步。
#     (板子换个 USB 口、没插、或驱动没装,现象都是这一条;不必再去设备管理器猜。)
try { $sp.Open() } catch {
  $have = @()
  try { $have = [System.IO.Ports.SerialPort]::GetPortNames() | Sort-Object } catch {}
  #   输出一律 ASCII:PS 5.1 的控制台输出编码装不下中文(会打成 "?????")。
  #     仓库里所有 .ps1 的输出本来就都是 ASCII、中文只在注释里 —— 同一个原因,跟着走。
  #     别为这个去改一个正在做二进制串口 IO 的脚本的控制台编码。
  Write-Host ""
  Write-Host ("[deploy] cannot open serial port {0}: {1}" -f $Port, $_.Exception.Message)
  if($have -contains $Port){
    #   the port exists but cannot be opened -> some other program holds it (a serial terminal,
    #     another `aivado deploy`, a demo server). The old text only suggested "try another port", which is
    #     the wrong advice in this case (seen on a shared board: "Access to the port 'COM12' is denied").
    Write-Host ("[deploy] {0} exists on this PC but is IN USE by another program." -f $Port)
    Write-Host  "[deploy] close whatever holds it (serial terminal / another deploy / a demo server), then retry."
    Write-Host  "[deploy] nothing was sent to the board."
  } elseif($have.Count -gt 0){
    Write-Host ("[deploy] ports present on this PC: {0}" -f ($have -join " "))
    Write-Host ("[deploy] retry:  aivado deploy <model> --port <one of the above>   (manifest default: {0})" -f $M.port)
    Write-Host  "[deploy] this board is a CP2108 quad USB-UART: the FIRMWARE uart is the 4th port by COM number"
    Write-Host  "         (Device Manager shows it as 'Interface 2', NOT 'Interface 3') at baud 1000000."
    Write-Host  "         the first three are PS/debug -- attaching there just waits forever for the banner."
  } else {
    Write-Host  "[deploy] no serial ports at all -- board not plugged in / not powered, or CP2108 driver missing."
    Write-Host  "[deploy] to run simulation only (no board):  python aivado.py quickstart"
  }
  exit 1
}
Start-Sleep -Milliseconds 400
$sp.ReadTimeout=300
$b=New-Object System.Text.StringBuilder; $dl=(Get-Date).AddSeconds(2)
while((Get-Date) -lt $dl){ try{ $c=$sp.ReadByte(); [void]$b.Append([char]$c); if($b.ToString().Contains("LDR1")){break} }catch{} }
Write-Host ("[uart] {0}@{1} manifest={2} banner={3}" -f $Port,$Baud,$M.name,($b.ToString().Trim() -replace "[^\x20-\x7E]"," "))
$sp.DiscardInBuffer(); $sp.ReadTimeout=8000

if($M.selftest){
  $t=New-Object byte[] 9; $t[0]=0x54
  [Array]::Copy((LE32 $GO),0,$t,1,4); [Array]::Copy((LE32 1048576),0,$t,5,4)
  $sp.Write($t,0,9)
  try { $k=$sp.ReadByte(); if($k -eq 0x4B){ Write-Host "[test] DDR self-test PASS" } else { Write-Host ("[test] ack={0}" -f $k) } }
  catch { Write-Host "[test] no response - loader dead (reprogram bit + settle 3s)" -ForegroundColor Red; $sp.Close(); exit 4 }
}

function Send-R([int64]$addr,[byte[]]$data,[string]$tag){
  $n=$data.Length
  $hdr=New-Object byte[] 9; $hdr[0]=0x52
  [Array]::Copy((LE32 $addr),0,$hdr,1,4); [Array]::Copy((LE32 $n),0,$hdr,5,4)
  $sp.Write($hdr,0,9)
  $t0=Get-Date; $chunk=65536; $off=0
  while($off -lt $n){ $len=[Math]::Min($chunk,$n-$off); $sp.Write($data,$off,$len); $off+=$len
    if(($off % 16777216) -lt $chunk -and $n -gt 16777216){ Write-Host ("`r  ...{0:N0}/{1:N0} MB" -f ($off/1MB),($n/1MB)) -NoNewline } }
  $sum=[uint64]0; foreach($x in $data){ $sum+=$x }
  $sp.Write((LE32 ([int64]($sum % 4294967296))),0,4)
  $sp.ReadTimeout=180000
  $k=$sp.ReadByte()
  $sp.ReadTimeout=8000
  if($k -ne 0x4B){ Write-Host ("`nR ack fail ({0}): {1}" -f $tag,$k) -ForegroundColor Red; $sp.Close(); exit 3 }
  Write-Host ("`n[load] {0}: {1} bytes -> 0x{2:X8} OK ({3:N1}s)" -f $tag,$n,$addr,((Get-Date)-$t0).TotalSeconds)
}

foreach($L in $M.loads){
  if($SkipWeights -and $L.skippable){ Write-Host ("[load] {0} SKIPPED (persists in DDR)" -f $L.tag); continue }
  $f = AbsPath $L.file
  if(-not (Test-Path $f)){
    if($L.skippable){ Write-Host ("[load] {0} missing ({1}) - skipped" -f $L.tag,$L.file) -ForegroundColor Yellow; continue }
    Write-Host ("[load] {0} MISSING: {1}" -f $L.tag,$f) -ForegroundColor Red; $sp.Close(); exit 2
  }
  Send-R ([Convert]::ToInt64($L.addr,16)) ([System.IO.File]::ReadAllBytes($f)) $L.tag
}
Send-R $GO ([System.IO.File]::ReadAllBytes((AbsPath $Prog))) "prog"

$sp.DiscardInBuffer()
$g=New-Object byte[] 5; $g[0]=0x47; [Array]::Copy((LE32 $GO),0,$g,1,4); $sp.Write($g,0,5)
$tgo=Get-Date
Write-Host ("=== go 0x{0:X8}; capture until '{1}' (cap {2}s) ===" -f $GO,$Until,$CapSec)
$sp.ReadTimeout=500
$out=New-Object System.Text.StringBuilder
$line=New-Object System.Text.StringBuilder
$genT=New-Object System.Collections.ArrayList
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
  if($Until -ne "" -and $out.ToString().Contains($Until)){ $done=$true }
  if($done -and ($c -eq 10)){ break }
}
Write-Host "`n==================== END ===================="
if($genT.Count -ge 2){
  $decWall=($genT[$genT.Count-1].t - $genT[0].t).TotalSeconds
  $ndec=$genT.Count-1
  Write-Host ("[DECODE] {0} tokens in {1:N3}s = {2:N3}s/tok = {3:N2} tok/s  (prefill+tok0={4:N3}s)" -f $ndec,$decWall,($decWall/$ndec),($ndec/$decWall),(($genT[0].t-$tgo).TotalSeconds))
}
# First-token time measured ON the chip. prefill+tok0 above is host wall clock (from sending G to the
#   first "gen id=" line arriving over USB-UART): identical runs (same bit, firmware, on-chip cycle count
#   within 0.01%) differ there by up to 30 ms (lc64: 0.233 / 0.263 s), so it cannot compare
#   builds. Firmware that prints [TTFT_RAW cycles=N] (raw mcycle around the prefill forward pass) gets an
#   on-chip number here; manifest field cpu_mhz = CPU clock (default 100, the SOC_100MHZ bits).
$mRaw = [regex]::Match($out.ToString(), "\[TTFT_RAW cycles=(\d+)\]")
if($mRaw.Success){
  $mhz = if($M.PSObject.Properties.Name -contains "cpu_mhz"){ [double]$M.cpu_mhz } else { 100.0 }
  $cyc = [double]$mRaw.Groups[1].Value
  Write-Host ("[TTFT] chip {0:N0} cycles = {1:N1} ms @ {2} MHz (prefill forward on chip; prefill+tok0 above is host wall clock incl. UART)" -f $cyc,($cyc/$mhz/1000.0),$mhz)
}
$sp.Close()
# Verdict. Before this script always exited 0 once the capture ended, so a run on the wrong bit
#   (ResNet-20 firmware on a bit without POOL_AVG_FLOOR printed "hw==golden: 6/20") looked like a success to
#   `aivado deploy`. Now: exit 6 if the manifest's "until" line never came (the run did not finish);
#   exit 5 if any line of the manifest's optional "expect" list is missing from the output (wrong result).
#   Manifests without "expect" are not judged automatically -- the script says so.
$txt = $out.ToString()
if($LogOut -ne ""){ [System.IO.File]::WriteAllText($LogOut, $txt, (New-Object System.Text.UTF8Encoding $false)) }
if($Until -ne "" -and -not $txt.Contains($Until)){
  Write-Host ("[verdict] FAIL: the run did not finish -- '{0}' never appeared within {1}s" -f $Until,$CapSec) -ForegroundColor Red
  exit 6
}
if($M.PSObject.Properties.Name -contains "expect"){
  $exp = @($M.expect | ForEach-Object { [string]$_ })
  $miss = @($exp | Where-Object { -not $txt.Contains($_) })
  if($miss.Count -gt 0){
    Write-Host ("[verdict] FAIL: {0} of {1} expected line(s) missing from the output:" -f $miss.Count,$exp.Count) -ForegroundColor Red
    foreach($e in $miss){ Write-Host ("  missing: {0}" -f $e) -ForegroundColor Red }
    exit 5
  }
  Write-Host ("[verdict] PASS: all {0} expected line(s) present" -f $exp.Count) -ForegroundColor Green
} elseif($M.PSObject.Properties.Name -contains "golden_check"){
  #   MX LLMs (2026-12-15): the tokens are judged by the teacher-forced check, which needs the host MX reference
  #   (Python), so `aivado deploy` runs it on the -LogOut file right after this script.
  Write-Host "[verdict] finished; the tokens are judged next by the teacher-forced check (manifest golden_check)"
} else {
  Write-Host "[verdict] not judged: the manifest has no 'expect' list; compare with its 'golden' field"
}
exit 0
