$ErrorActionPreference = 'Stop'

# Builds Concord's Android native library (`libconcord.so`) for all three ABIs
# into app/android/app/src/main/jniLibs/<abi>/libconcord.so.
#
# Uses an `&`-free directory junction and CARGO_TARGET_DIR because the repo path
# contains `&`, which breaks Windows cmd.exe / NDK `.cmd` clang wrappers.

$RepoRoot = Split-Path -Parent $PSScriptRoot
$ConcordSrc = Join-Path $RepoRoot 'core\concord'
$JniDir = Join-Path $RepoRoot 'app\android\app\src\main\jniLibs'

if (-not (Test-Path (Join-Path $ConcordSrc 'Cargo.toml'))) {
    throw "Concord source not found at $ConcordSrc. Initialize the core/concord submodule first."
}

$BuildRoot = 'C:\Temp\fensy_concord_build'
$JunctionDir = Join-Path $BuildRoot 'src'
$TargetDir = Join-Path $BuildRoot 'target'
New-Item -ItemType Directory -Force -Path $TargetDir | Out-Null

# Create or refresh `&`-free junction to core/concord (use New-Item to bypass cmd.exe `&` parsing)
if (Test-Path $JunctionDir) {
    $item = Get-Item $JunctionDir -Force
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        [IO.Directory]::Delete($JunctionDir)
    } else {
        throw "Path $JunctionDir exists and is not a junction."
    }
}
New-Item -ItemType Junction -Path $JunctionDir -Target $ConcordSrc | Out-Null
if (-not (Test-Path (Join-Path $JunctionDir 'Cargo.toml'))) {
    throw "Failed to create directory junction $JunctionDir -> $ConcordSrc"
}

$NdkVersion = '28.2.13676358'
$SdkRoot = if ($env:ANDROID_SDK_ROOT) { $env:ANDROID_SDK_ROOT } elseif ($env:ANDROID_HOME) { $env:ANDROID_HOME } else { Join-Path $env:LOCALAPPDATA 'Android\Sdk' }
$NdkDir = Join-Path $SdkRoot "ndk\$NdkVersion"
if (-not (Test-Path $NdkDir)) {
    throw "Android NDK $NdkVersion not found at $NdkDir"
}

$HostPrebuilt = Join-Path $NdkDir 'toolchains\llvm\prebuilt\windows-x86_64'
if (-not (Test-Path $HostPrebuilt)) {
    throw "NDK prebuilt toolchain not found at $HostPrebuilt"
}

$NdkBin = Join-Path $HostPrebuilt 'bin'
$NdkSysroot = Join-Path $HostPrebuilt 'sysroot'
$AndroidCmake = (Join-Path $NdkDir 'build\cmake\android.toolchain.cmake') -replace '\\', '/'
$ApiLevel = '24'

$LibClangPath = if ($env:LIBCLANG_PATH) { $env:LIBCLANG_PATH } else { 'C:\Program Files\LLVM\bin' }
if (-not (Test-Path $LibClangPath)) {
    throw "LIBCLANG_PATH not found at $LibClangPath"
}

$Targets = @(
    @{ Target = 'aarch64-linux-android'; Clang = 'aarch64-linux-android'; Abi = 'arm64-v8a' },
    @{ Target = 'armv7-linux-androideabi'; Clang = 'armv7a-linux-androideabi'; Abi = 'armeabi-v7a' },
    @{ Target = 'x86_64-linux-android'; Clang = 'x86_64-linux-android'; Abi = 'x86_64' }
)

$env:ANDROID_NDK_HOME = $NdkDir
$env:ANDROID_NDK_ROOT = $NdkDir
$env:LIBCLANG_PATH = $LibClangPath
$env:BORING_BSSL_RUST_CPPLIB = 'c++_static'
$env:CMAKE_GENERATOR = 'Ninja'
$env:CFLAGS = '-DNDEBUG'
$env:CXXFLAGS = '-DNDEBUG'
$env:CARGO_TARGET_DIR = $TargetDir

Push-Location $JunctionDir
try {
    foreach ($entry in $Targets) {
        $target = $entry.Target
        $clangPrefix = $entry.Clang
        $abi = $entry.Abi
        $under = $target -replace '-', '_'
        $upper = $under.ToUpper()

        $clangCmd = Join-Path $NdkBin "${clangPrefix}${ApiLevel}-clang.cmd"
        $clangxxCmd = Join-Path $NdkBin "${clangPrefix}${ApiLevel}-clang++.cmd"
        $arExe = Join-Path $NdkBin 'llvm-ar.exe'
        $toolchainFile = Join-Path $TargetDir "android-${abi}.toolchain.cmake"

        @(
            "set(ANDROID_ABI `"$abi`")",
            "set(ANDROID_PLATFORM `"android-$ApiLevel`")",
            "include(`"$AndroidCmake`")"
        ) | Set-Content -Path $toolchainFile -Encoding Ascii

        Set-Item -Path "Env:CC_$under" -Value $clangCmd
        Set-Item -Path "Env:CXX_$under" -Value $clangxxCmd
        Set-Item -Path "Env:AR_$under" -Value $arExe
        Set-Item -Path "Env:CARGO_TARGET_${upper}_LINKER" -Value $clangCmd
        Set-Item -Path "Env:CMAKE_TOOLCHAIN_FILE_$under" -Value ($toolchainFile -replace '\\', '/')
        Set-Item -Path "Env:BINDGEN_EXTRA_CLANG_ARGS_$under" -Value "--sysroot=$($NdkSysroot -replace '\\', '/') --target=${clangPrefix}${ApiLevel}"

        Write-Host "==> Building libconcord.so for $abi ($target)..."
        cargo build --release --locked --target $target -p concord-android
        if ($LASTEXITCODE -ne 0) {
            throw "cargo build failed for $target (exit $LASTEXITCODE)"
        }

        $builtSo = Join-Path $TargetDir "$target\release\libconcord.so"
        if (-not (Test-Path $builtSo)) {
            throw "Expected output missing: $builtSo"
        }

        $destDir = Join-Path $JniDir $abi
        New-Item -ItemType Directory -Force -Path $destDir | Out-Null
        $destSo = Join-Path $destDir 'libconcord.so'
        Copy-Item -Path $builtSo -Destination $destSo -Force
        $size = (Get-Item $destSo).Length
        Write-Host "    Copied -> $destSo ($size bytes)"
    }
} finally {
    Pop-Location
}

Write-Host "All Android libconcord.so libraries built successfully!"
