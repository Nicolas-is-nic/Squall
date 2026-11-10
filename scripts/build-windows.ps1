# Windows ARM64 本地构建脚本（在 Windows 上运行）
# 用法: pwsh -File scripts/build-windows.ps1
$ErrorActionPreference = "Stop"

$root = Split-Path -Parent $PSScriptRoot
Push-Location (Join-Path $root "app-windows")
try {
    npm install
    if ($LASTEXITCODE -ne 0) { throw "npm install 失败" }
    npm run tauri build -- --target aarch64-pc-windows-msvc --bundles nsis
    if ($LASTEXITCODE -ne 0) { throw "tauri build 失败" }
} finally {
    Pop-Location
}
