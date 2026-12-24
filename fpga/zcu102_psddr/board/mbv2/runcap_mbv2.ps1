# runcap_mbv2.ps1 -- MobileNetV2 INT8 on the Aivado CNN bit: load blob + x0 + program, run, capture.
#   Three regions, unlike the other CNN models which only need blob + program:
#     0x81000000  mobilenetv2_im2col.bin     weights + per-channel requant tables (MBV2 blob)
#     0x83000000  mobilenetv2_x0_im2col.bin  packed 224x224 input images, feature layout
#     0x80000000  mbv2_vpad.bin           firmware (build command: models/deploy/mobilenetv2.json)
#   Loading is over the RISC-V uart_lite at 1 Mbaud, so ~12MB takes roughly two minutes.
param(
  [string]$Port   = "COM12",
  [int]   $Baud   = 1000000,
  [string]$Blob   = "",   # defaults resolved below: models\mobilenetv2_im2col.bin
  [string]$X0     = "",   #                          models\mobilenetv2_x0_im2col.bin
  [string]$Prog   = "",   #                          sdk\baremetal\build\mbv2_vpad.bin
  [int]   $CapSec = 180
)
# Resolved here, not in param(): Windows PowerShell 5.1 leaves $PSScriptRoot empty inside param()
# defaults as soon as a script uses [Parameter()].
$ROOT = Join-Path $PSScriptRoot "..\.."
if (-not $Blob) { $Blob = Join-Path $ROOT "models\mobilenetv2_im2col.bin" }
if (-not $X0)   { $X0   = Join-Path $ROOT "models\mobilenetv2_x0_im2col.bin" }
if (-not $Prog) { $Prog = Join-Path $ROOT "sdk\baremetal\build\mbv2_vpad.bin" }
$BLOB_ADDR = 2164260864   # 0x81000000
$X0_ADDR   = 2197815296   # 0x83000000
$PROG_ADDR = 2147483648   # 0x80000000

# NB: each element needs its own parentheses -- in PowerShell the comma binds tighter than -band,
# so @($v -band 0xFF, ...) hands -band an array and fails with op_BitwiseAnd not found.
function LE32([int64]$v){
  [byte[]]@( ([byte]($v -band 0xFF)), ([byte](($v -shr 8) -band 0xFF)),
             ([byte](($v -shr 16) -band 0xFF)), ([byte](($v -shr 24) -band 0xFF)) )
}

$sp = New-Object System.IO.Ports.SerialPort $Port,$Baud,'None',8,'One'
$sp.ReadTimeout = 8000; $sp.ReadBufferSize=4194304; $sp.WriteBufferSize=4194304; $sp.WriteTimeout = 600000; $sp.Open()
Start-Sleep -Milliseconds 400; $sp.DiscardInBuffer()

# loader protocol (same as fpga/board/runcap.ps1): 'R'(0x52) + addr + len + payload + 32-bit sum,
# acked with 'K'(0x4B). Jump is 'G'(0x47) + addr -- NOT 'J', which silently does nothing.
function Send-R([int64]$addr,[byte[]]$data,[string]$tag){
  $n = $data.Length
  $hdr = New-Object byte[] 9; $hdr[0] = 0x52
  [Array]::Copy((LE32 $addr),0,$hdr,1,4); [Array]::Copy((LE32 $n),0,$hdr,5,4)
  $sp.Write($hdr,0,9); $sp.Write($data,0,$n)
  [int64]$sum = 0; for($i=0; $i -lt $n; $i++){ $sum += $data[$i] }
  $sp.Write((LE32 ($sum -band 0xFFFFFFFF)),0,4)
  $k = $sp.ReadByte()
  if($k -ne 0x4B){ Write-Host ("R ack fail ({0}): {1}" -f $tag,$k) -ForegroundColor Red; $sp.Close(); exit 3 }
  Write-Host ("[load] {0}: {1:N0} bytes -> 0x{2:X8} OK" -f $tag,$n,$addr)
}

Send-R $BLOB_ADDR ([System.IO.File]::ReadAllBytes($Blob)) "blob"
Send-R $X0_ADDR   ([System.IO.File]::ReadAllBytes($X0))   "x0"
Send-R $PROG_ADDR ([System.IO.File]::ReadAllBytes($Prog)) "prog"

$sp.DiscardInBuffer()
$g = New-Object byte[] 5; $g[0] = 0x47
[Array]::Copy((LE32 $PROG_ADDR),0,$g,1,4); $sp.Write($g,0,5)
Write-Host "[run] jump 0x80000000, capturing $CapSec s ..."

$deadline = (Get-Date).AddSeconds($CapSec)
$sb = New-Object System.Text.StringBuilder
while((Get-Date) -lt $deadline){
  try { $c = $sp.ReadByte() } catch { continue }
  if($c -lt 0){ continue }
  $ch = [char]$c
  [void]$sb.Append($ch)
  Write-Host -NoNewline $ch
  if($sb.ToString().Contains("done, pred=")){ Start-Sleep -Milliseconds 300; break }
}
$sp.Close()
Write-Host ""

