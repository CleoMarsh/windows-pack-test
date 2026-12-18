# 第二轮功能验证：在真 Windows (GitHub Actions windows-latest) 上验五工具宣传的核心功能真的能用
# 前置：无。脚本自带下载/解压/静默安装（复用第一轮 test.ps1 逻辑），单工具失败不中断其余。
# 结果：test-output/results2.json + summary2.md；任一自动功能项失败退出码 1（标红），手动项不计失败。
# 自动化边界见同目录 功能验证说明.md：LocalSend 真传文件需第二台设备接受、ShareX 标注/OCR 需人眼，
# 本脚本只验能自动判读的部分，手动项在结果 note 里标明，不冒充已验。
$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$Root = Join-Path $PWD 'test-output'
$Dl = Join-Path $Root 'downloads'
New-Item -ItemType Directory -Force -Path $Dl | Out-Null
$Results = @()
$Exes = @{}

function Add-Result([string]$Tool, [string]$Function, [bool]$Pass, [string]$Detail, [string]$Manual = '') {
    $script:Results += [pscustomobject][ordered]@{
        tool = $Tool; function = $Function; pass = $Pass; detail = $Detail; manualRemaining = $Manual }
    Write-Host "[$Tool] $Function pass=$Pass :: $Detail"
}

function Get-LatestAsset([string]$Repo, [string]$Pattern) {
    $headers = @{ 'User-Agent' = 'xianyu-pack-test' }
    if ($env:GITHUB_TOKEN) { $headers['Authorization'] = "Bearer $env:GITHUB_TOKEN" }
    $rel = Invoke-RestMethod -Uri "https://api.github.com/repos/$Repo/releases/latest" -Headers $headers
    $asset = $rel.assets | Where-Object { $_.name -like $Pattern } | Select-Object -First 1
    if (-not $asset) { throw "no asset matching $Pattern in $Repo $($rel.tag_name)" }
    return @{ Tag = $rel.tag_name; Name = $asset.name; Url = $asset.browser_download_url; Size = $asset.size }
}

function Install-Tools {
    $tools = @(
        @{ Name = 'LocalSend';   Repo = 'localsend/localsend';          Pattern = 'LocalSend-*-windows-x86-64.zip';   Kind = 'zip'; ExeName = 'localsend_app.exe' }
        @{ Name = 'ShareX';      Repo = 'ShareX/ShareX';                Pattern = 'ShareX-*-portable-x64.zip';        Kind = 'zip'; ExeName = 'ShareX.exe' }
        @{ Name = 'Joplin';      Repo = 'laurent22/joplin';             Pattern = 'JoplinPortable.exe';               Kind = 'exe'; ExeName = 'JoplinPortable.exe' }
        @{ Name = 'KeePassXC';   Repo = 'keepassxreboot/keepassxc';     Pattern = 'KeePassXC-*-x64.zip';              Kind = 'zip'; ExeName = 'KeePassXC.exe' }
        @{ Name = 'StirlingPDF'; Repo = 'Stirling-Tools/Stirling-PDF';  Pattern = 'Stirling-PDF-windows-x86_64.msi';  Kind = 'msi'; ExeName = 'Stirling-PDF.exe' }
    )
    foreach ($t in $tools) {
        try {
            $a = Get-LatestAsset $t.Repo $t.Pattern
            $file = Join-Path $Dl $a.Name
            if (-not ((Test-Path $file) -and ((Get-Item $file).Length -eq $a.Size))) {
                Invoke-WebRequest -Uri $a.Url -OutFile $file -UseBasicParsing
            }
            Write-Host "installed-download $($t.Name) $($a.Tag) $($a.Name)"
            if ($t.Kind -eq 'zip') {
                $dest = Join-Path $Root $t.Name
                Expand-Archive -Path $file -DestinationPath $dest -Force
                $script:Exes[$t.Name] = (Get-ChildItem $dest -Recurse -Filter $t.ExeName | Select-Object -First 1).FullName
                $script:Exes[$t.Name + 'Dir'] = $dest
            } elseif ($t.Kind -eq 'exe') {
                # Joplin 便携版在 exe 同目录生成 profile，单独放一个目录避免污染 downloads
                $dest = Join-Path $Root 'Joplin'
                New-Item -ItemType Directory -Force -Path $dest | Out-Null
                $target = Join-Path $dest 'JoplinPortable.exe'
                Copy-Item $file $target -Force
                $script:Exes[$t.Name] = $target
                $script:Exes[$t.Name + 'Dir'] = $dest
            } elseif ($t.Kind -eq 'msi') {
                $log = Join-Path $Root 'stirling-msi2.log'
                $proc = Start-Process msiexec.exe -ArgumentList "/i `"$file`" /qn /norestart /L*v `"$log`"" -Wait -PassThru
                if ($proc.ExitCode -ne 0) { throw "msiexec exit=$($proc.ExitCode)" }
                $script:Exes[$t.Name] = (Get-ChildItem "$env:ProgramFiles", "${env:ProgramFiles(x86)}" -Recurse -Filter $t.ExeName -ErrorAction SilentlyContinue |
                    Select-Object -First 1).FullName
            }
        } catch {
            Write-Host "install $($t.Name) ERROR: $($_.Exception.Message)"
            $script:Exes[$t.Name] = $null
        }
    }
}

function Invoke-WithStdin([string]$Exe, [string[]]$Args, [string[]]$StdinLines, [int]$TimeoutSec = 60) {
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $Exe
    foreach ($a in $Args) { $psi.ArgumentList.Add($a) }
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    foreach ($line in $StdinLines) { $p.StandardInput.WriteLine($line) }
    $p.StandardInput.Close()
    $stdout = $p.StandardOutput.ReadToEndAsync()
    $stderr = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit($TimeoutSec * 1000)) {
        try { $p.Kill($true) } catch {}
        return @{ ExitCode = -1; Stdout = ''; Stderr = 'timeout' }
    }
    return @{ ExitCode = $p.ExitCode; Stdout = $stdout.Result; Stderr = $stderr.Result }
}

function Stop-Tree($Proc) {
    if ($Proc -and -not $Proc.HasExited) {
        try { taskkill /PID $Proc.Id /T /F 2>$null | Out-Null } catch {}
    }
}

# ---------- KeePassXC：建库 -> 加条目(分组) -> 读回密码 -> 生成强密码 ----------
function Test-KeePassXC {
    $manual = 'GUI 分组整理与搜索需真机手验'
    try {
        $cli = Get-ChildItem $Exes['KeePassXCDir'] -Recurse -Filter 'keepassxc-cli.exe' | Select-Object -First 1
        if (-not $cli) { throw 'keepassxc-cli.exe not in portable zip' }
        $db = Join-Path $Root 'test-vault.kdbx'
        if (Test-Path $db) { Remove-Item $db -Force }
        $master = 'Test-Master-2026!'
        $entryPw = 'Entry-Secret-42!'
        # db-create -p 从 stdin 读主密码两次（设置+确认）
        $r1 = Invoke-WithStdin $cli.FullName @('db-create', '-p', $db) @($master, $master)
        if (-not (Test-Path $db)) { throw "db-create failed exit=$($r1.ExitCode) $($r1.Stderr)" }
        # add：stdin 先主密码、后条目密码；条目路径带分组
        $r2 = Invoke-WithStdin $cli.FullName @('add', $db, '-u', 'testuser', '--url', 'https://example.com', '-p', 'Work/TestAccount') @($master, $entryPw)
        if ($r2.ExitCode -ne 0) { throw "add failed exit=$($r2.ExitCode) $($r2.Stderr)" }
        # show -s -a Password 读回
        $r3 = Invoke-WithStdin $cli.FullName @('show', '-q', '-s', '-a', 'Password', $db, 'Work/TestAccount') @($master)
        $got = $r3.Stdout.Trim()
        if ($got -ne $entryPw) { throw "show mismatch: got [$got]" }
        # generate 强密码
        $r4 = Invoke-WithStdin $cli.FullName @('generate', '-L', '24') @()
        $gen = $r4.Stdout.Trim()
        if ($gen.Length -lt 24) { throw "generate too short: [$gen]" }
        Add-Result 'KeePassXC' '建库+加条目+读回密码+生成强密码' $true "db created, entry Work/TestAccount round-trip ok, generated length=$($gen.Length)" $manual
    } catch {
        Add-Result 'KeePassXC' '建库+加条目+读回密码+生成强密码' $false $_.Exception.Message $manual
    }
}

# ---------- LocalSend：启动后本机 info API 响应（传文件服务起来了） ----------
function Test-LocalSend {
    $manual = '真传文件需第二台设备点接受，须真机手验（电脑<->手机互传、传文字）'
    $proc = $null
    try {
        if (-not $Exes['LocalSend']) { throw 'exe missing (install failed)' }
        $proc = Start-Process -FilePath $Exes['LocalSend'] -PassThru
        $fp = [guid]::NewGuid().ToString('N')
        $deadline = (Get-Date).AddSeconds(45)
        $info = $null; $lastErr = ''
        while ((Get-Date) -lt $deadline -and -not $info) {
            foreach ($scheme in @('https', 'http')) {
                try {
                    $info = Invoke-RestMethod -Uri "$scheme`://127.0.0.1:53317/api/localsend/v2/info?fingerprint=$fp" `
                        -SkipCertificateCheck -TimeoutSec 3
                    if ($info) { break }
                } catch { $lastErr = $_.Exception.Message }
            }
            if (-not $info) { Start-Sleep -Seconds 2 }
        }
        if (-not $info) { throw "info API no response in 45s: $lastErr" }
        Add-Result 'LocalSend' '本机传文件服务(info API)' $true "alias=$($info.alias) version=$($info.version) deviceType=$($info.deviceType)" $manual
    } catch {
        Add-Result 'LocalSend' '本机传文件服务(info API)' $false $_.Exception.Message $manual
    } finally { Stop-Tree $proc }
}

# ---------- ShareX：命令行全屏截图存文件 ----------
function Test-ShareX {
    $manual = '区域截图框选、标注打码、OCR 识字需真机手验'
    $proc = $null
    try {
        if (-not $Exes['ShareX']) { throw 'exe missing (install failed)' }
        $searchDirs = @((Split-Path $Exes['ShareX']), (Join-Path $env:USERPROFILE 'Documents\ShareX'),
                        (Join-Path $env:USERPROFILE 'Pictures\ShareX')) | Where-Object { $_ }
        $before = @{}
        foreach ($d in $searchDirs) {
            if (Test-Path $d) {
                Get-ChildItem $d -Recurse -Filter '*.png' -ErrorAction SilentlyContinue |
                    ForEach-Object { $before[$_.FullName] = $true }
            }
        }
        # 官方命令行：hotkey action 可作参数；-PrintScreen 全屏截图，默认截图后任务=复制+存文件(不上传)
        $proc = Start-Process -FilePath $Exes['ShareX'] -ArgumentList @('-portable', '-PrintScreen', '-autoclose') -PassThru
        $deadline = (Get-Date).AddSeconds(40)
        $shot = $null
        while ((Get-Date) -lt $deadline -and -not $shot) {
            Start-Sleep -Seconds 2
            foreach ($d in $searchDirs) {
                if (Test-Path $d) {
                    $shot = Get-ChildItem $d -Recurse -Filter '*.png' -ErrorAction SilentlyContinue |
                        Where-Object { -not $before.ContainsKey($_.FullName) -and $_.Length -gt 1024 } |
                        Select-Object -First 1
                    if ($shot) { break }
                }
            }
        }
        if (-not $shot) { throw 'no new PNG screenshot file in 40s (first-run wizard or capture task config may differ)' }
        $bytes = [System.IO.File]::ReadAllBytes($shot.FullName)[0..3]
        $isPng = ($bytes[0] -eq 0x89 -and $bytes[1] -eq 0x50 -and $bytes[2] -eq 0x4E -and $bytes[3] -eq 0x47)
        if (-not $isPng) { throw "file is not PNG: $($shot.FullName)" }
        Add-Result 'ShareX' '命令行全屏截图存文件' $true "file=$($shot.Name) sizeKB=$([math]::Round($shot.Length/1KB))" $manual
    } catch {
        Add-Result 'ShareX' '命令行全屏截图存文件' $false $_.Exception.Message $manual
    } finally { Stop-Tree $proc }
}

# ---------- Joplin：预置 clipper 开关后 Data API 建笔记本/笔记/待办/搜索 ----------
function Test-Joplin {
    $manual = 'GUI 笔记本/待办勾选/搜索界面需真机手验；本项经官方 Data API 验数据层'
    $proc = $null
    try {
        if (-not $Exes['Joplin']) { throw 'exe missing (install failed)' }
        # 第一启：生成 profile 与 settings.json
        $proc = Start-Process -FilePath $Exes['Joplin'] -PassThru
        Start-Sleep -Seconds 25
        Stop-Tree $proc; Start-Sleep -Seconds 3
        $candidates = @($Exes['JoplinDir'], (Join-Path $env:APPDATA 'joplin-desktop'),
                        (Join-Path $env:USERPROFILE '.config\joplin-desktop'))
        $settingsFile = $null
        foreach ($c in $candidates) {
            if ($c -and (Test-Path $c)) {
                $settingsFile = Get-ChildItem $c -Recurse -Filter 'settings.json' -ErrorAction SilentlyContinue |
                    Select-Object -First 1
                if ($settingsFile) { break }
            }
        }
        if (-not $settingsFile) { throw 'settings.json not found after first launch; profile location unknown' }
        $settings = Get-Content $settingsFile.FullName -Raw | ConvertFrom-Json
        $token = [guid]::NewGuid().ToString('N')
        $settings | Add-Member -NotePropertyName 'clipperServer.autoStart' -NotePropertyValue $true -Force
        $settings | Add-Member -NotePropertyName 'api.token' -NotePropertyValue $token -Force
        $settings | ConvertTo-Json -Depth 10 | Set-Content $settingsFile.FullName -Encoding UTF8
        # 第二启：clipper 服务应自启在 41184 起
        $proc = Start-Process -FilePath $Exes['Joplin'] -PassThru
        $base = $null
        $deadline = (Get-Date).AddSeconds(60)
        while ((Get-Date) -lt $deadline -and -not $base) {
            foreach ($port in 41184..41194) {
                try {
                    $ping = Invoke-RestMethod -Uri "http://127.0.0.1:$port/ping" -TimeoutSec 2
                    if ($ping -eq 'JoplinClipperServer') { $base = "http://127.0.0.1:$port"; break }
                } catch {}
            }
            if (-not $base) { Start-Sleep -Seconds 2 }
        }
        if (-not $base) { throw 'clipper server did not start in 60s after pre-seeding settings' }
        $folder = Invoke-RestMethod -Method Post -Uri "$base/folders?token=$token" -ContentType 'application/json' `
            -Body (@{ title = 'TestNotebook' } | ConvertTo-Json)
        $note = Invoke-RestMethod -Method Post -Uri "$base/notes?token=$token" -ContentType 'application/json' `
            -Body (@{ title = 'TestNote2026'; body = 'hello joplin function test'; parent_id = $folder.id } | ConvertTo-Json)
        $todo = Invoke-RestMethod -Method Post -Uri "$base/notes?token=$token" -ContentType 'application/json' `
            -Body (@{ title = 'TestTodo2026'; is_todo = 1; parent_id = $folder.id } | ConvertTo-Json)
        $got = Invoke-RestMethod -Uri "$base/notes/$($note.id)?token=$token&fields=id,title,body"
        if ($got.title -ne 'TestNote2026' -or $got.body -notmatch 'hello joplin') { throw 'note read-back mismatch' }
        $search = Invoke-RestMethod -Uri "$base/search?query=TestNote2026&token=$token"
        $found = @($search.items | Where-Object { $_.id -eq $note.id }).Count -ge 1
        if (-not $found) { throw 'search did not find created note' }
        Add-Result 'Joplin' 'Data API 建笔记本/笔记/待办+搜索' $true "folder+note+todo created, read-back ok, search hit, base=$base" $manual
    } catch {
        Add-Result 'Joplin' 'Data API 建笔记本/笔记/待办+搜索' $false $_.Exception.Message $manual
    } finally { Stop-Tree $proc }
}

# ---------- Stirling-PDF：桌面版随机端口后端 -> 健康检查 -> 真合并两个 PDF ----------
function New-TestPdf([string]$Path, [string]$Text) {
    $content = "BT /F1 24 Tf 72 720 Td ($Text) Tj ET"
    $objs = @(
        '<< /Type /Catalog /Pages 2 0 R >>',
        '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
        '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>',
        "<< /Length $($content.Length) >>`nstream`n$content`nendstream",
        '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>'
    )
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.Append("%PDF-1.4`n")
    $offsets = @()
    for ($i = 0; $i -lt $objs.Count; $i++) {
        $offsets += $sb.Length
        [void]$sb.Append("$($i+1) 0 obj`n$($objs[$i])`nendobj`n")
    }
    $xref = $sb.Length
    [void]$sb.Append("xref`n0 $($objs.Count + 1)`n0000000000 65535 f `n")
    foreach ($o in $offsets) { [void]$sb.Append(("{0:d10} 00000 n `n" -f $o)) }
    [void]$sb.Append("trailer`n<< /Size $($objs.Count + 1) /Root 1 0 R >>`nstartxref`n$xref`n%%EOF")
    [System.IO.File]::WriteAllText($Path, $sb.ToString(), [System.Text.Encoding]::ASCII)
}

function Test-Stirling {
    $manual = 'GUI 合并/拆分/压缩拖放操作与中文界面需真机手验；本项经桌面版自带后端 API 验合并引擎'
    $proc = $null
    try {
        if (-not $Exes['StirlingPDF']) { throw 'exe missing (install failed)' }
        $proc = Start-Process -FilePath $Exes['StirlingPDF'] -PassThru
        # 桌面版(Tauri)启动自带 Java 后端在随机本机端口；扫监听端口找健康端点
        $base = $null
        $deadline = (Get-Date).AddSeconds(120)
        while ((Get-Date) -lt $deadline -and -not $base) {
            Start-Sleep -Seconds 3
            $ports = Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue |
                Where-Object { $_.LocalAddress -in @('127.0.0.1', '::1', '0.0.0.0') } |
                Select-Object -ExpandProperty LocalPort -Unique
            foreach ($port in $ports) {
                foreach ($path in @('/api/v1/info/status', '/api/v1/config/app-config')) {
                    try {
                        $resp = Invoke-WebRequest -Uri "http://127.0.0.1:$port$path" -TimeoutSec 2 -UseBasicParsing
                        if ($resp.StatusCode -eq 200) { $base = "http://127.0.0.1:$port"; break }
                    } catch {}
                }
                if ($base) { break }
            }
        }
        if (-not $base) { throw 'bundled backend health endpoint not found on any listening port in 120s' }
        $pdfA = Join-Path $Root 'merge-a.pdf'; $pdfB = Join-Path $Root 'merge-b.pdf'
        $merged = Join-Path $Root 'merged.pdf'
        New-TestPdf $pdfA 'Page Alpha'
        New-TestPdf $pdfB 'Page Beta'
        $curlOut = & curl.exe -s -w "`n%{http_code}" -F "fileInput=@$pdfA" -F "fileInput=@$pdfB" `
            "$base/api/v1/general/merge-pdfs" -o $merged
        $httpCode = ($curlOut | Select-Object -Last 1)
        if ($httpCode -ne '200') {
            $body = if (Test-Path $merged) { (Get-Content $merged -Raw -ErrorAction SilentlyContinue) } else { '' }
            throw "merge-pdfs HTTP $httpCode base=$base body=$($body.Substring(0, [Math]::Min(300, $body.Length)))"
        }
        $head = [System.Text.Encoding]::ASCII.GetString([System.IO.File]::ReadAllBytes($merged)[0..3])
        if ($head -ne '%PDF') { throw 'merged output is not a PDF' }
        $size = (Get-Item $merged).Length
        Add-Result 'StirlingPDF' '桌面后端健康+API 合并两 PDF' $true "base=$base mergedSize=$size" $manual
    } catch {
        Add-Result 'StirlingPDF' '桌面后端健康+API 合并两 PDF' $false $_.Exception.Message $manual
    } finally { Stop-Tree $proc }
}

Install-Tools
Test-KeePassXC
Test-LocalSend
Test-ShareX
Test-Joplin
Test-Stirling

$Results | ConvertTo-Json -Depth 4 | Set-Content (Join-Path $Root 'results2.json') -Encoding UTF8
$lines = @('# 五工具功能验证（第二轮）', '', '| 工具 | 功能 | 通过 | 细节 | 仍需手动 |', '|---|---|---|---|---|')
foreach ($r in $Results) {
    $lines += "| $($r.tool) | $($r.function) | $($r.pass) | $($r.detail) | $($r.manualRemaining) |"
}
$lines -join "`n" | Set-Content (Join-Path $Root 'summary2.md') -Encoding UTF8
Get-Content (Join-Path $Root 'summary2.md')
if ($Results | Where-Object { -not $_.pass }) { exit 1 }
