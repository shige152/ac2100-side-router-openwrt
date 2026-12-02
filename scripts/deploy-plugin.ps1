param(
    [string]$RouterIp = "192.168.1.2",
    [string]$User = "root",
    [int]$Port = 22
)

$ErrorActionPreference = "Stop"

$RepoRoot = Split-Path -Parent $PSScriptRoot
$PkgRoot = Join-Path $RepoRoot "packages\luci-app-nikki-ac2100"
$RootDir = Join-Path $PkgRoot "root"
$HtdocsDir = Join-Path $PkgRoot "htdocs"

if (-not (Test-Path $RootDir) -or -not (Test-Path $HtdocsDir)) {
    throw "Package directories not found under: $PkgRoot"
}

foreach ($tool in @("ssh", "tar")) {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
        throw "Required command '$tool' not found in PATH."
    }
}

$Target = "${User}@${RouterIp}"
Write-Host "==> Deploying luci-app-nikki-ac2100 to ${Target}:${Port} ..."

# Package root/ -> / and htdocs/ -> /www/ in a single tar stream over SSH
$TempStage = Join-Path ([System.IO.Path]::GetTempPath()) ("ac2100-deploy-" + [System.Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $TempStage | Out-Null

try {
    Copy-Item -Path (Join-Path $RootDir "*") -Destination $TempStage -Recurse -Force
    $WwwStage = Join-Path $TempStage "www"
    New-Item -ItemType Directory -Path $WwwStage -Force | Out-Null
    Copy-Item -Path (Join-Path $HtdocsDir "*") -Destination $WwwStage -Recurse -Force

    # Avoid overwriting user's live /etc/config/nikki_ac2100 if it already exists on router
    $LiveCfg = Join-Path $TempStage "etc\config\nikki_ac2100"
    $DefaultCfg = Join-Path $TempStage "etc\config\nikki_ac2100.default"
    if (Test-Path $LiveCfg) {
        Move-Item -Path $LiveCfg -Destination $DefaultCfg -Force
    }

    $RemoteCmd = @(
        "tar -xzf - -C /",
        "if [ ! -f /etc/config/nikki_ac2100 ] && [ -f /etc/config/nikki_ac2100.default ]; then mv /etc/config/nikki_ac2100.default /etc/config/nikki_ac2100; else rm -f /etc/config/nikki_ac2100.default; fi",
        "chmod 0755 /usr/libexec/nikki-ac2100/* /etc/init.d/nikki-ac2100-watchdog /usr/share/rpcd/ucode/luci.nikki_ac2100",
        "chmod 0644 /etc/config/nikki_ac2100 /usr/share/luci/menu.d/luci-app-nikki-ac2100.json /usr/share/rpcd/acl.d/luci-app-nikki-ac2100.json",
        "if [ -f /usr/share/nikki-ac2100/version.json ]; then chmod 0644 /usr/share/nikki-ac2100/version.json; fi",
        "rm -f /tmp/luci-indexcache* && rm -rf /tmp/luci-modulecache",
        "/etc/init.d/rpcd restart",
        "/etc/init.d/nikki-ac2100-watchdog enable || true",
        "/etc/init.d/nikki-ac2100-watchdog restart || true"
    ) -join " && "

    Push-Location $TempStage
    try {
        & tar -czf - . | & ssh -p $Port $Target $RemoteCmd
        if ($LASTEXITCODE -ne 0) {
            throw "Remote deployment failed with exit code $LASTEXITCODE"
        }
    } finally {
        Pop-Location
    }

    Write-Host "==> Hot-deploy completed cleanly!"
} finally {
    if (Test-Path $TempStage) {
        Remove-Item -Path $TempStage -Recurse -Force -ErrorAction SilentlyContinue
    }
}
