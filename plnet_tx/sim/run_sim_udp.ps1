# run_sim_udp.ps1 -- verify plnet_tx_core's USE_UDP=1 (IPv4/UDP) datapath with xsim.
param(
  [string]$VivadoBin = "S:\apps\Xilinx\Vivado\2018.3\bin",
  [string]$WorkDir   = "S:\work\WCIS\workenv\plnet_tx_udp"
)
$ErrorActionPreference = "Stop"
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$rtl  = [System.IO.Path]::GetFullPath((Join-Path $here "..\rtl"))
$sim  = $here
New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null
$py = Get-Command python -ErrorAction Stop

Write-Host "== generating test frame =="
& $py.Source (Join-Path $sim "gen_test_jpeg.py") $WorkDir
if ($LASTEXITCODE -ne 0) { throw "gen_test_jpeg failed" }

$srcs = @(
  "plnet_crc32.v","plnet_sync_fifo.v","plnet_mdio_master.v",
  "plnet_frame_frag.v","plnet_mac_tx.v","plnet_reg_bank.v","plnet_tx_core.v"
) | ForEach-Object { Join-Path $rtl $_ }
$srcs += Join-Path $sim "tb_plnet_tx.v"
$srcArg = ($srcs | ForEach-Object { '"' + $_ + '"' }) -join ' '

Set-Location $WorkDir
Write-Host "== xvlog (TB_USE_UDP defined) =="
# The PowerShell -> cmd.exe quoting layer splits "TB_USE_UDP=1" into two argv
# tokens, so define the macro without a value (`ifdef just tests presence).
& cmd.exe /c "`"$VivadoBin\xvlog.bat`" -sv -d TB_USE_UDP $srcArg 2>&1"
if ($LASTEXITCODE -ne 0) { throw "xvlog failed: $LASTEXITCODE" }
Write-Host "== xelab =="
& cmd.exe /c "`"$VivadoBin\xelab.bat`" -debug typical tb_plnet_tx -s plnet_udp_sim 2>&1"
if ($LASTEXITCODE -ne 0) { throw "xelab failed: $LASTEXITCODE" }
Write-Host "== xsim =="
& cmd.exe /c "`"$VivadoBin\xsim.bat`" plnet_udp_sim -runall 2>&1"
if ($LASTEXITCODE -ne 0) { throw "xsim failed: $LASTEXITCODE" }

Write-Host "== validating UDP framing against WJP1 reference model =="
$repoRoot = [System.IO.Path]::GetFullPath((Join-Path $here "..\..\..\.."))
$protocol = Join-Path $repoRoot "repos\fmql30tai-sdi-npu-face-recognition\FMQL30TAI-Install\source\lan_stream\pl_jpeg_protocol.py"
if (-not (Test-Path $protocol)) { throw "protocol model not found: $protocol" }
& $py.Source (Join-Path $sim "plnet_ref_check.py") `
    --capture (Join-Path $WorkDir "gmii_capture.hex") `
    --input   (Join-Path $WorkDir "test_frame.hex") `
    --config  (Join-Path $WorkDir "test_config.json") `
    --protocol $protocol --udp
if ($LASTEXITCODE -ne 0) { throw "UDP reference check FAILED" }
Write-Host "PASS (USE_UDP=1)"
