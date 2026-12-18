# 真 Windows 干净机安装验证：五工具官方包下载/解压或静默安装/启动存活/截图(best-effort)
# 在 GitHub Actions windows-latest 上由 workflow 调用；也可本机 Windows 手动跑。
# 结果写 results.json + summary.md，截图放 screenshots\。单工具失败不中断其余工具。
$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$Root = Join-Path $PWD 'test-output'
$Dl = Join-Path $Root 'downloads'
$Shots = Join-Path $Root 'screenshots'
New-Item -ItemType Directory -Force -Path $Dl, $Shots | Out-Null
$Results = @()

function Save-Screenshot([string]$Name) {
    # runner 无交互桌面时可能黑屏/失败：best-effort，绝不抛错
    try {
        Add-Type -AssemblyName System.Windows.Forms
        Add-Type -AssemblyName System.Drawing
        $b = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
        $bmp = New-Object System.Drawing.Bitmap $b.Width, $b.Height
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        $g.CopyFromScreen($b.Location, [System.Drawing.Point]::Empty, $b.Size)
        $path = Join-Path $Shots "$Name.png"
        $bmp.Save($path, [System.Drawing.Imaging.ImageFormat]::Png)
        $g.Dispose(); $bmp.Dispose()
        return $path
    } catch {
        Write-Host "screenshot $Name failed (best-effort): $($_.Exception.Message)"
        return $null
    }
}

function Get-LatestAsset([string]$Repo, [string]$Pattern) {
    $headers = @{ 'User-Agent' = 'xianyu-pack-test' }
    if ($env:GITHUB_TOKEN) { $headers['Authorization'] = "Bearer $env:GITHUB_TOKEN" }
    $rel = Invoke-RestMethod -Uri "https://api.github.com/repos/$Repo/releases/latest" -Headers $headers
    $asset = $rel.assets | Where-Object { $_.name -like $Pattern } | Select-Object -First 1
    if (-not $asset) { throw "no asset matching $Pattern in $Repo $($rel.tag_name)" }
    return @{ Tag = $rel.tag_name; Name = $asset.name; Url = $asset.browser_download_url; Size = $asset.size }
}

function Test-Launch([string]$Name, [string]$Exe, [string[]]$Args = @()) {
    if (-not (Test-Path $Exe)) { return @{ Alive = $false; Note = "exe not found: $Exe" } }
    $p = Start-Process -FilePath $Exe -ArgumentList $Args -PassThru
    Start-Sleep -Seconds 12
    $alive = -not $p.HasExited
    $shot = Save-Screenshot $Name
    if ($alive) {
        # 连子进程一起收尾，避免占住后续工具
        try { taskkill /PID $p.Id /T /F 2>$null | Out-Null } catch {}
    }
    return @{ Alive = $alive; ExitCode = $(if ($p.HasExited) { $p.ExitCode } else { $null }); Screenshot = $shot }
}

$Tools = @(
    @{ Name = 'LocalSend';  Repo = 'localsend/localsend';       Pattern = 'LocalSend-*-windows-x86-64.zip'; Kind = 'zip'; ExeName = 'localsend_app.exe' }
    @{ Name = 'ShareX';     Repo = 'ShareX/ShareX';             Pattern = 'ShareX-*-portable-x64.zip';      Kind = 'zip'; ExeName = 'ShareX.exe' }
    @{ Name = 'Joplin';     Repo = 'laurent22/joplin';          Pattern = 'JoplinPortable.exe';             Kind = 'exe'; ExeName = 'JoplinPortable.exe' }
    @{ Name = 'KeePassXC';  Repo = 'keepassxreboot/keepassxc';  Pattern = 'KeePassXC-*-x64.zip';            Kind = 'zip'; ExeName = 'KeePassXC.exe' }
    @{ Name = 'StirlingPDF'; Repo = 'Stirling-Tools/Stirling-PDF'; Pattern = 'Stirling-PDF-windows-x86_64.msi'; Kind = 'msi'; ExeName = 'Stirling-PDF.exe' }
)

foreach ($t in $Tools) {
    Write-Host "===== $($t.Name) ====="
    $r = [ordered]@{ tool = $t.Name; repo = $t.Repo; version = $null; asset = $null; sizeMB = $null;
                     sha256 = $null; signature = $null; downloadOk = $false; installOk = $null;
                     launchAlive = $false; exitCode = $null; screenshot = $null; note = '' }
    try {
        $a = Get-LatestAsset $t.Repo $t.Pattern
        $r.version = $a.Tag; $r.asset = $a.Name; $r.sizeMB = [math]::Round($a.Size / 1MB, 1)
        $file = Join-Path $Dl $a.Name
        Invoke-WebRequest -Uri $a.Url -OutFile $file -UseBasicParsing
        $r.downloadOk = (Test-Path $file) -and ((Get-Item $file).Length -eq $a.Size)
        $r.sha256 = (Get-FileHash $file -Algorithm SHA256).Hash
        $sig = Get-AuthenticodeSignature $file
        $r.signature = "$($sig.Status) / $($sig.SignerCertificate.Subject)"

        $exe = $null
        if ($t.Kind -eq 'zip') {
            $dest = Join-Path $Root $t.Name
            Expand-Archive -Path $file -DestinationPath $dest -Force
            $exe = (Get-ChildItem $dest -Recurse -Filter $t.ExeName | Select-Object -First 1).FullName
            $r.installOk = [bool]$exe
        } elseif ($t.Kind -eq 'exe') {
            $exe = $file; $r.installOk = $true
        } elseif ($t.Kind -eq 'msi') {
            # Stirling 官方 Windows 包为 MSI，静默安装；装不上则只验下载+签名
            $log = Join-Path $Root 'stirling-msi.log'
            $proc = Start-Process msiexec.exe -ArgumentList "/i `"$file`" /qn /norestart /L*v `"$log`"" -Wait -PassThru
            $r.installOk = ($proc.ExitCode -eq 0)
            $r.note = "msiexec exit=$($proc.ExitCode); log=$log"
            # WebView2 前提核对（手册写了缺它打不开）
            $wv = Get-ItemProperty 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}' -ErrorAction SilentlyContinue
            $r.note += "; WebView2=" + $(if ($wv) { $wv.pv } else { 'NOT FOUND' })
            $exe = (Get-ChildItem "$env:ProgramFiles", "${env:ProgramFiles(x86)}" -Recurse -Filter $t.ExeName -ErrorAction SilentlyContinue |
                    Select-Object -First 1).FullName
            if (-not $exe) { $r.note += '; installed exe not found under Program Files' }
        }

        if ($exe) {
            $launch = Test-Launch $t.Name $exe
            $r.launchAlive = $launch.Alive; $r.exitCode = $launch.ExitCode; $r.screenshot = $launch.Screenshot
            if ($launch.Note) { $r.note += "; $($launch.Note)" }
        }
    } catch {
        $r.note += "ERROR: $($_.Exception.Message)"
    }
    Write-Host ($r | ConvertTo-Json -Compress)
    $Results += [pscustomobject]$r
}

$Results | ConvertTo-Json -Depth 4 | Set-Content (Join-Path $Root 'results.json') -Encoding UTF8
$lines = @('# 五工具真 Windows 安装验证', '', "| 工具 | 版本 | 大小MB | 下载 | 安装/解压 | 启动存活 | 签名 | 备注 |", '|---|---|---|---|---|---|---|---|')
foreach ($r in $Results) {
    $lines += "| $($r.tool) | $($r.version) | $($r.sizeMB) | $($r.downloadOk) | $($r.installOk) | $($r.launchAlive) | $($r.signature) | $($r.note) |"
}
$lines -join "`n" | Set-Content (Join-Path $Root 'summary.md') -Encoding UTF8
Get-Content (Join-Path $Root 'summary.md')
# 有工具下载或启动失败时 job 标红，方便一眼看出；截图失败不算
if ($Results | Where-Object { -not $_.downloadOk -or -not $_.launchAlive }) { exit 1 }
