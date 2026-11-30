# run_sim_xsim.ps1 -- offline RTL self-check for plnet_tx_core using Vivado xsim.
#
# Generates a test JPEG (needs Python 3 + Pillow), compiles the RTL + testbench
# with xvlog/xelab/xsim, captures the GMII stream, then validates the capture
# against the real WJP1 reference model (plnet_ref_check.py -> pl_jpeg_protocol).
# Exit 0 on PASS (the final python step decides).
#
#   powershell -ExecutionPolicy Bypass -File run_sim_xsim.ps1 `
#       -VivadoBin "S:\apps\Xilinx\Vivado\2018.3\bin" `
#       -WorkDir   "S:\work\WCIS\workenv\plnet_tx_xsim"
param(
  [string]$VivadoBin = "S:\apps\Xilinx\Vivado\2018.3\bin",
  [string]$WorkDir   = $null
)
$ErrorActionPreference = "Stop"
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$rtl  = [System.IO.Path]::GetFullPath((Join-Path $here "..\rtl"))
$sim  = $here
if (-not $WorkDir) { $WorkDir = Join-Path $here "_xsim_work" }
$WorkDir = [System.IO.Path]::GetFullPath($WorkDir)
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
Write-Host "== xvlog =="
& cmd.exe /c "`"$VivadoBin\xvlog.bat`" -sv $srcArg 2>&1"
if ($LASTEXITCODE -ne 0) { throw "xvlog failed: $LASTEXITCODE" }
Write-Host "== xelab =="
& cmd.exe /c "`"$VivadoBin\xelab.bat`" -debug typical tb_plnet_tx -s plnet_sim 2>&1"
if ($LASTEXITCODE -ne 0) { throw "xelab failed: $LASTEXITCODE" }
Write-Host "== xsim =="
& cmd.exe /c "`"$VivadoBin\xsim.bat`" plnet_sim -runall 2>&1"
if ($LASTEXITCODE -ne 0) { throw "xsim failed: $LASTEXITCODE" }

Write-Host "== validating against WJP1 reference model =="
# Pass --protocol explicitly: plnet_ref_check.py's default path is relative to
# the repository root, and this script runs from $WorkDir (outside the repo).
$repoRoot = [System.IO.Path]::GetFullPath((Join-Path $here "..\..\..\.."))
$protocol = Join-Path $repoRoot "repos\fmql30tai-sdi-npu-face-recognition\FMQL30TAI-Install\source\lan_stream\pl_jpeg_protocol.py"
if (-not (Test-Path $protocol)) { throw "protocol model not found: $protocol" }
& $py.Source (Join-Path $sim "plnet_ref_check.py") `
    --capture (Join-Path $WorkDir "gmii_capture.hex") `
    --input   (Join-Path $WorkDir "test_frame.hex") `
    --config  (Join-Path $WorkDir "test_config.json") `
    --protocol $protocol
if ($LASTEXITCODE -ne 0) { throw "reference check FAILED" }
Write-Host "PASS"
