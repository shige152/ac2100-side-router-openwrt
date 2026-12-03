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
$MakefilePath = Join-Path $PkgRoot "Makefile"

if (-not (Test-Path $RootDir) -or -not (Test-Path $HtdocsDir)) {
    throw "Package directories not found under: $PkgRoot"
}

foreach ($tool in @("ssh", "scp", "tar")) {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
        throw "Required command '$tool' not found in PATH."
    }
}

$Target = "${User}@${RouterIp}"
Write-Host "==> Deploying luci-app-nikki-ac2100 to ${Target}:${Port} ..."

$Guid = [System.Guid]::NewGuid().ToString("N")
$TempStage = Join-Path ([System.IO.Path]::GetTempPath()) ("ac2100-deploy-" + $Guid)
$TempArchive = Join-Path ([System.IO.Path]::GetTempPath()) ("ac2100-deploy-" + $Guid + ".tar.gz")
New-Item -ItemType Directory -Path $TempStage | Out-Null

try {
    Copy-Item -Path (Join-Path $RootDir "*") -Destination $TempStage -Recurse -Force
    $WwwStage = Join-Path $TempStage "www"
    New-Item -ItemType Directory -Path $WwwStage -Force | Out-Null
    Copy-Item -Path (Join-Path $HtdocsDir "*") -Destination $WwwStage -Recurse -Force

    # Remove uci-defaults from hot-deploy payload (only needed on first boot)
    $UciDefaultsStage = Join-Path $TempStage "etc\uci-defaults"
    if (Test-Path $UciDefaultsStage) {
        Remove-Item -Path $UciDefaultsStage -Recurse -Force
    }

    # Avoid overwriting user's live /etc/config/nikki_ac2100 if it already exists on router
    $LiveCfg = Join-Path $TempStage "etc\config\nikki_ac2100"
    $DefaultCfg = Join-Path $TempStage "etc\config\nikki_ac2100.default"
    if (Test-Path $LiveCfg) {
        Move-Item -Path $LiveCfg -Destination $DefaultCfg -Force
    }

    # Stamp version.json with PKG_VERSION, git short SHA, and UTC timestamp (UTF-8 without BOM)
    $PkgVer = "1.0.0"
    if (Test-Path $MakefilePath) {
        $VerMatch = Select-String -Path $MakefilePath -Pattern '^PKG_VERSION:=(.+)$' | Select-Object -First 1
        if ($VerMatch) {
            $PkgVer = $VerMatch.Matches[0].Groups[1].Value.Trim()
        }
    }
    $CommitSha = "local"
    if (Get-Command "git" -ErrorAction SilentlyContinue) {
        $GitSha = (& git -C $RepoRoot rev-parse --short=7 HEAD 2>$null)
        if ($LASTEXITCODE -eq 0 -and $GitSha) {
            $CommitSha = $GitSha.Trim()
            $Dirty = (& git -C $RepoRoot status --porcelain -- "packages/luci-app-nikki-ac2100" 2>$null)
            if ($LASTEXITCODE -eq 0 -and $Dirty) {
                $CommitSha = "${CommitSha}-dirty"
            }
        }
    }
    $BuiltAt = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
    $VerDir = Join-Path $TempStage "usr\share\nikki-ac2100"
    New-Item -ItemType Directory -Path $VerDir -Force | Out-Null
    $VerJson = "{`"version`":`"$PkgVer`",`"commit`":`"$CommitSha`",`"built_at`":`"$BuiltAt`"}" + "`n"
    [System.IO.File]::WriteAllText((Join-Path $VerDir "version.json"), $VerJson, (New-Object System.Text.UTF8Encoding($false)))

    & tar --format=ustar -czf $TempArchive -C $TempStage .
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to create deployment archive with exit code $LASTEXITCODE"
    }

    & scp -P $Port $TempArchive "${Target}:/tmp/ac2100-deploy.tar.gz"
    if ($LASTEXITCODE -ne 0) {
        throw "SCP upload failed with exit code $LASTEXITCODE"
    }

    $RemoteCmd = @(
        "set -e",
        "tar -xzf /tmp/ac2100-deploy.tar.gz -C /",
        "rm -f /tmp/ac2100-deploy.tar.gz",
        "if [ ! -f /etc/config/nikki_ac2100 ] && [ -f /etc/config/nikki_ac2100.default ]; then mv /etc/config/nikki_ac2100.default /etc/config/nikki_ac2100; else rm -f /etc/config/nikki_ac2100.default; fi",
        "chmod 0755 /usr/libexec/nikki-ac2100/* /etc/init.d/nikki-ac2100-watchdog /usr/share/rpcd/ucode/luci.nikki_ac2100",
        "chmod 0644 /etc/config/nikki_ac2100 /usr/share/luci/menu.d/luci-app-nikki-ac2100.json /usr/share/rpcd/acl.d/luci-app-nikki-ac2100.json /www/luci-static/resources/view/nikki/ac2100.js",
        "if [ -f /usr/share/nikki-ac2100/version.json ]; then chmod 0644 /usr/share/nikki-ac2100/version.json; fi",
        "/usr/libexec/nikki-ac2100/tune-runtime.sh >/dev/null 2>&1 || true",
        "rm -f /tmp/luci-indexcache* && rm -rf /tmp/luci-modulecache",
        "/etc/init.d/rpcd restart",
        "/etc/init.d/nikki-ac2100-watchdog enable || true",
        "/etc/init.d/nikki-ac2100-watchdog restart || true"
    ) -join " && "

    & ssh -p $Port $Target $RemoteCmd
    if ($LASTEXITCODE -ne 0) {
        throw "Remote deployment failed with exit code $LASTEXITCODE"
    }

    Write-Host "==> Hot-deploy completed cleanly!"
} finally {
    if (Test-Path $TempStage) {
        Remove-Item -Path $TempStage -Recurse -Force -ErrorAction SilentlyContinue
    }
    if (Test-Path $TempArchive) {
        Remove-Item -Path $TempArchive -Force -ErrorAction SilentlyContinue
    }
}
