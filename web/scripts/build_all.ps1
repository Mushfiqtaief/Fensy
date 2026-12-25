$ErrorActionPreference = 'Stop'

$WebDir = Split-Path -Parent $PSScriptRoot
$RepoRoot = Split-Path -Parent $WebDir
$DistDir = Join-Path $WebDir 'dist'
$WinBinDir = Join-Path $RepoRoot 'app\assets\bin'
$JniDir = Join-Path $RepoRoot 'app\android\app\src\main\jniLibs'

New-Item -ItemType Directory -Force -Path $DistDir | Out-Null
New-Item -ItemType Directory -Force -Path $WinBinDir | Out-Null

Push-Location $WebDir
try {
  $env:CGO_ENABLED = '0'

  Write-Host 'Building fensy-server-linux-amd64...'
  $env:GOOS = 'linux'; $env:GOARCH = 'amd64'; Remove-Item Env:GOARM -ErrorAction SilentlyContinue
  go build -ldflags='-s -w' -o (Join-Path $DistDir 'fensy-server-linux-amd64') ./cmd/fensy-server
  if ($LASTEXITCODE -ne 0) { throw 'build server failed' }

  Write-Host 'Building app/assets/bin/fensyQuic.exe (windows/amd64)...'
  $env:GOOS = 'windows'; $env:GOARCH = 'amd64'
  go build -ldflags='-s -w' -o (Join-Path $WinBinDir 'fensyQuic.exe') ./cmd/fensy-quic-client
  if ($LASTEXITCODE -ne 0) { throw 'build windows quic client failed' }

  Write-Host 'Building Android arm64-v8a/libfensy_quic.so...'
  New-Item -ItemType Directory -Force -Path (Join-Path $JniDir 'arm64-v8a') | Out-Null
  $env:GOOS = 'linux'; $env:GOARCH = 'arm64'
  go build -ldflags='-s -w' -o (Join-Path $JniDir 'arm64-v8a\libfensy_quic.so') ./cmd/fensy-quic-client
  if ($LASTEXITCODE -ne 0) { throw 'build android arm64 quic client failed' }

  Write-Host 'Building Android armeabi-v7a/libfensy_quic.so...'
  New-Item -ItemType Directory -Force -Path (Join-Path $JniDir 'armeabi-v7a') | Out-Null
  $env:GOOS = 'linux'; $env:GOARCH = 'arm'; $env:GOARM = '7'
  go build -ldflags='-s -w' -o (Join-Path $JniDir 'armeabi-v7a\libfensy_quic.so') ./cmd/fensy-quic-client
  if ($LASTEXITCODE -ne 0) { throw 'build android armv7 quic client failed' }

  Write-Host 'Building Android x86_64/libfensy_quic.so...'
  New-Item -ItemType Directory -Force -Path (Join-Path $JniDir 'x86_64') | Out-Null
  $env:GOOS = 'linux'; $env:GOARCH = 'amd64'; Remove-Item Env:GOARM -ErrorAction SilentlyContinue
  go build -ldflags='-s -w' -o (Join-Path $JniDir 'x86_64\libfensy_quic.so') ./cmd/fensy-quic-client
  if ($LASTEXITCODE -ne 0) { throw 'build android x86_64 quic client failed' }

  Write-Host 'All Go binaries built successfully!'
} finally {
  Pop-Location
}
