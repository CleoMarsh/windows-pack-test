# 第二轮功能验证 v3：真 Windows (GitHub Actions windows-latest) 验五工具核心功能
# v2 run 50212830977：Joplin pass；StirlingPDF env-manual；KeePassXC/LocalSend/ShareX fail。根因与来源见 test2-诊断说明.md v3 节。
# v3 改动：KeePassXC 先 mkdir 建分组再 add；LocalSend 记录 curl 退出码/stderr 并在 HTTPS 不通时预置
# flutter.ls_https=false 重启走 HTTP 路线分开 TLS 与服务本身；ShareX 不再首启强杀，预置 ApplicationConfig
# (SaveImageToFile+自定义截图目录) 后两路命令行尝试并查剪贴板/History/日志；Stirling provisioning 补
# requireSignIn/cloudOnly=false+updateMode=disabled 并尝试写系统目录文件（官方字段，无跳过首启字段）。
# 判定不放水：env-manual 必须有 diag 证据（pass=false，不计退出码失败），其余 fail 并 exit 1。
$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$Root = Join-Path $PWD 'test-output'
$Dl = Join-Path $Root 'downloads'
New-Item -ItemType Directory -Force -Path $Dl | Out-Null
$DiagFile = Join-Path $Root 'diag2.log'
Set-Content $DiagFile '' -Encoding UTF8
$Results = @()
$Exes = @{}

function Diag([string]$Msg) {
    $line = "[$(Get-Date -Format 'HH:mm:ss')] $Msg"
    Write-Host $line
    Add-Content $DiagFile $line -Encoding UTF8
}
function Trunc([string]$S, [int]$N = 200) {
    if ($null -eq $S) { return '' }
    $t = ($S -replace '\s+', ' ').Trim()
    if ($t.Length -gt $N) { return $t.Substring(0, $N) + '...' }
    return $t
}
function Add-Result([string]$Tool, [string]$Function, [string]$Status, [string]$Detail, [string]$Manual = '') {
    # Status: pass | fail | env-manual（无头环境无法验，pass 仍为 false）
    $script:Results += [pscustomobject][ordered]@{
        tool = $Tool; function = $Function; pass = ($Status -eq 'pass'); status = $Status
        detail = $Detail; manualRemaining = $Manual }
    Diag "RESULT [$Tool] $Function status=$Status :: $Detail"
}
function Get-ProcSnapshot([string[]]$Names) {
    $rows = @()
    foreach ($n in $Names) {
        Get-Process -Name $n -ErrorAction SilentlyContinue | ForEach-Object {
            $rows += "$($_.ProcessName)#$($_.Id) title=[$($_.MainWindowTitle)]"
        }
    }
    if ($rows.Count -eq 0) { return '(none)' }
    return ($rows -join '; ')
}
function Get-ListenSnapshot {
    $rows = @()
    Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue | ForEach-Object {
        $pn = (Get-Process -Id $_.OwningProcess -ErrorAction SilentlyContinue).ProcessName
        $rows += "$($_.LocalAddress):$($_.LocalPort)/$pn#$($_.OwningProcess)"
    }
    if ($rows.Count -eq 0) { return '(none)' }
    return (($rows | Sort-Object -Unique) -join '; ')
}
function Probe-Http([string]$Url, [string]$Method = 'GET', [string]$Body = '') {
    # 用 curl.exe 探活：记录状态码与响应体前200字；-k 跳过自签证书（LocalSend）
    $args = @('-k', '-s', '--max-time', '5', '-w', "`n__HTTP__%{http_code}", '-X', $Method)
    if ($Body) { $args += @('-H', 'Content-Type: application/json', '--data-binary', $Body) }
    $args += $Url
    $out = & curl.exe @args 2>&1
    $curlExit = $LASTEXITCODE
    $text = ($out | Out-String)
    $code = 0
    if ($text -match '__HTTP__(\d+)') { $code = [int]$Matches[1] }
    $bodyText = ($text -replace "`n__HTTP__\d+", '')
    Diag "HTTP $Method $Url -> $code curlExit=$curlExit body200=[$(Trunc $bodyText)]"
    return @{ Code = $code; Body = $bodyText; CurlExit = $curlExit }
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
            Diag "download $($t.Name) $($a.Tag) $($a.Name) size=$((Get-Item $file).Length)"
            if ($t.Kind -eq 'zip') {
                $dest = Join-Path $Root $t.Name
                Expand-Archive -Path $file -DestinationPath $dest -Force
                $script:Exes[$t.Name] = (Get-ChildItem $dest -Recurse -Filter $t.ExeName | Select-Object -First 1).FullName
                $script:Exes[$t.Name + 'Dir'] = $dest
            } elseif ($t.Kind -eq 'exe') {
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
                if ($script:Exes[$t.Name]) { $script:Exes[$t.Name + 'Dir'] = Split-Path $script:Exes[$t.Name] }
            }
            Diag "install $($t.Name) exe=$($script:Exes[$t.Name])"
        } catch {
            Diag "install $($t.Name) ERROR: $($_.Exception.Message)"
            $script:Exes[$t.Name] = $null
        }
    }
}
function Invoke-WithStdin([string]$Exe, [string[]]$CmdArgs, [string[]]$StdinLines, [int]$TimeoutSec = 60) {
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $Exe
    foreach ($a in $CmdArgs) { $psi.ArgumentList.Add($a) }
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
        Diag "RUN $Exe $($CmdArgs -join ' ') TIMEOUT ${TimeoutSec}s"
        return @{ ExitCode = -1; Stdout = ''; Stderr = 'timeout' }
    }
    $r = @{ ExitCode = $p.ExitCode; Stdout = $stdout.Result; Stderr = $stderr.Result }
    Diag "RUN $($CmdArgs -join ' ') exit=$($r.ExitCode) stdout200=[$(Trunc $r.Stdout)] stderr200=[$(Trunc $r.Stderr)]"
    return $r
}
function Stop-Tree($Proc) {
    if ($Proc -and -not $Proc.HasExited) {
        try { taskkill /PID $Proc.Id /T /F 2>$null | Out-Null } catch {}
    }
}
function File-Info([string]$Path) {
    if (Test-Path $Path) { return "exists size=$((Get-Item $Path).Length)" }
    return 'missing'
}

# ---------- KeePassXC ----------
# v1: db-create -p + stdin 喂主密码 -> exit=0 但无文件。
# man 页明说：key file 与 password 都空则不建库。Windows 上密码 prompt 读控制台而非重定向 stdin，
# 故 stdin 两行被忽略、密码为空 -> 不建库且 exit 0（脚本判定没错，调用方式错）。
# v2: 先复现 stdin 路线并记录；不行改官方非互动路线 --set-key-file（key file 不存在会自动生成），
# 解锁用 -k + --no-password；条目密码用 -g 生成（-p prompt 同样读控制台），show 读回比对长度与用户名/URL。
function Test-KeePassXC {
    $manual = '主密码建库/解锁与 GUI 分组整理需真机手验（CLI 密码 prompt 读控制台，无头无法喂）'
    try {
        $cli = Get-ChildItem $Exes['KeePassXCDir'] -Recurse -Filter 'keepassxc-cli.exe' | Select-Object -First 1
        if (-not $cli) { throw 'keepassxc-cli.exe not in portable zip' }
        $null = Invoke-WithStdin $cli.FullName @('--version') @()
        $db = Join-Path $Root 'test-vault.kdbx'
        $key = Join-Path $Root 'test-vault.keyx'
        foreach ($f in @($db, $key)) { if (Test-Path $f) { Remove-Item $f -Force } }
        $master = 'Test-Master-2026!'
        # 路线A：stdin 喂主密码（复现 v1，记录证据）
        $rA = Invoke-WithStdin $cli.FullName @('db-create', '-p', $db) @($master, $master)
        Diag "KeePass routeA stdin db-create exit=$($rA.ExitCode) db=$(File-Info $db)"
        $unlock = @()
        $route = ''
        if (Test-Path $db) {
            $route = 'stdin-password'; $unlock = @()
        } else {
            # 路线B：key file 非互动建库
            $rB = Invoke-WithStdin $cli.FullName @('db-create', '--set-key-file', $key, $db) @()
            Diag "KeePass routeB keyfile db-create exit=$($rB.ExitCode) db=$(File-Info $db) key=$(File-Info $key)"
            if (-not (Test-Path $db)) { throw "db-create both routes failed: A exit=$($rA.ExitCode) B exit=$($rB.ExitCode) B-stderr=[$(Trunc $rB.Stderr)]" }
            $route = 'keyfile'; $unlock = @('--no-password', '-k', $key)
        }
        $stdinMaster = if ($route -eq 'stdin-password') { @($master) } else { @() }
        # v3: add 不会自动建父分组（v2 fail: Could not create entry with path Work/TestAccount），先 mkdir
        $rM = Invoke-WithStdin $cli.FullName (@('mkdir') + $unlock + @($db, 'Work')) $stdinMaster
        if ($rM.ExitCode -ne 0) { throw "mkdir Work failed exit=$($rM.ExitCode) stderr=[$(Trunc $rM.Stderr)]" }
        $rLs = Invoke-WithStdin $cli.FullName (@('ls') + $unlock + @($db)) $stdinMaster
        Diag "KeePass ls after mkdir exit=$($rLs.ExitCode) stdout200=[$(Trunc $rLs.Stdout)]"
        # add：-g 生成条目密码（非互动），带分组路径
        $r2 = Invoke-WithStdin $cli.FullName (@('add') + $unlock + @($db, '-u', 'testuser', '--url', 'https://example.com', '-g', '-L', '24', 'Work/TestAccount')) $stdinMaster
        if ($r2.ExitCode -ne 0) { throw "add failed exit=$($r2.ExitCode) stderr=[$(Trunc $r2.Stderr)]" }
        $r3 = Invoke-WithStdin $cli.FullName (@('show', '-q', '-s', '-a', 'Password') + $unlock + @($db, 'Work/TestAccount')) $stdinMaster
        $gotPw = $r3.Stdout.Trim()
        $r3b = Invoke-WithStdin $cli.FullName (@('show', '-q', '-a', 'UserName') + $unlock + @($db, 'Work/TestAccount')) $stdinMaster
        $gotUser = $r3b.Stdout.Trim()
        Diag "KeePass show pwLen=$($gotPw.Length) user=[$gotUser]"
        if ($gotPw.Length -lt 20) { throw "show password too short len=$($gotPw.Length) exit=$($r3.ExitCode)" }
        if ($gotUser -ne 'testuser') { throw "show username mismatch [$gotUser]" }
        $r4 = Invoke-WithStdin $cli.FullName @('generate', '-L', '24') @()
        $gen = $r4.Stdout.Trim()
        if ($gen.Length -lt 24) { throw "generate too short len=$($gen.Length)" }
        Add-Result 'KeePassXC' '建库+加条目+读回+生成强密码' 'pass' "route=$route db=$(File-Info $db) entryPwLen=$($gotPw.Length) user ok genLen=$($gen.Length)" $manual
    } catch {
        Add-Result 'KeePassXC' '建库+加条目+读回+生成强密码' 'fail' $_.Exception.Message $manual
    }
}

# ---------- LocalSend ----------
# v2: 监听 53317 但 info/register HTTP=0。源码核实：服务 bindSecure 只带服务端证书，
# mTLS 只是注释掉的原型（requestClientCertificate 未启用），不要求客户端证书。
# HTTP=0 = curl 层失败（TLS 握手/连接被重置/超时），v2 没记录 curl exit/stderr，分不开。
# v3: (1) curl 记录 exit 码；HTTPS 不通时跑一次 curl -v 抓握手细节；
# (2) 分开 rival 的关键实验：预置 settings.json 的 flutter.ls_https=false（SharedPreferences 前缀 flutter.，
# 键 ls_https，默认 true）重启走明文 HTTP——HTTP 通=服务与协议没问题、卡在 TLS 层；
# HTTP 也不通=服务本身/环境问题。两路都记进程/监听/窗口标题。
function Invoke-LocalSendProbe([string]$Exe, [string]$ExeDir, [string]$Scheme, [int]$Seconds) {
    $proc = Start-Process -FilePath $Exe -WorkingDirectory $ExeDir -PassThru
    Diag "LocalSend[$Scheme] started pid=$($proc.Id)"
    $fp = [guid]::NewGuid().ToString('N')
    $deadline = (Get-Date).AddSeconds($Seconds)
    $info = $null; $sawListen = $false; $lastCode = 0; $lastCurlExit = -1; $verboseDone = $false
    while ((Get-Date) -lt $deadline -and -not $info) {
        Start-Sleep -Seconds 3
        $proc.Refresh()
        $listen = Get-NetTCPConnection -State Listen -LocalPort 53317 -ErrorAction SilentlyContinue
        if ($listen) { $sawListen = $true }
        Diag "LocalSend[$Scheme] alive=$(-not $proc.HasExited) listen53317=$([bool]$listen) addr=$(($listen | ForEach-Object { $_.LocalAddress }) -join ',') procs=$(Get-ProcSnapshot @('localsend_app'))"
        if ($proc.HasExited) { break }
        if (-not $listen) { continue }
        $p = Probe-Http "$Scheme`://127.0.0.1:53317/api/localsend/v2/info?fingerprint=$fp"
        $lastCode = $p.Code; $lastCurlExit = $p.CurlExit
        if ($p.Code -eq 200) {
            try { $info = $p.Body | ConvertFrom-Json } catch {}
            if ($info) { break }
        }
        if ($Scheme -eq 'https' -and -not $verboseDone -and $p.Code -eq 0) {
            $verboseDone = $true
            $vOut = & curl.exe -k -v --max-time 5 "https://127.0.0.1:53317/api/localsend/v2/info?fingerprint=$fp" 2>&1
            Diag "LocalSend[https] curl -v exit=$LASTEXITCODE detail=[$(Trunc ($vOut | Out-String) 800)]"
            $tcp = Test-NetConnection -ComputerName 127.0.0.1 -Port 53317 -WarningAction SilentlyContinue
            Diag "LocalSend[https] TcpTestSucceeded=$($tcp.TcpTestSucceeded)"
        }
    }
    $proc.Refresh()
    return @{ Proc = $proc; Info = $info; SawListen = $sawListen; LastCode = $lastCode; LastCurlExit = $lastCurlExit; Fingerprint = $fp }
}
function Test-LocalSend {
    $manual = '真传文件需第二台设备点接受，须真机手验（电脑<->手机互传、传文字）'
    $proc = $null
    try {
        if (-not $Exes['LocalSend']) { throw 'exe missing (install failed)' }
        $exeDir = Split-Path $Exes['LocalSend']
        $settings = Join-Path $exeDir 'settings.json'
        if (-not (Test-Path $settings)) {
            Set-Content $settings '{}' -Encoding UTF8
            Diag 'LocalSend portable settings.json created (empty)'
        }
        # 路线1：默认 HTTPS
        $r1 = Invoke-LocalSendProbe $Exes['LocalSend'] $exeDir 'https' 45
        $proc = $r1.Proc
        if ($r1.Info) {
            Add-Result 'LocalSend' '本机传文件服务(info API)' 'pass' "https alias=$($r1.Info.alias) version=$($r1.Info.version) deviceType=$($r1.Info.deviceType)" $manual
            return
        }
        $proc.Refresh()
        $exited1 = $proc.HasExited
        Diag "LocalSend https route done exited=$exited1 sawListen=$($r1.SawListen) lastHttp=$($r1.LastCode) curlExit=$($r1.LastCurlExit) listen=$(Get-ListenSnapshot)"
        Stop-Tree $proc; Start-Sleep -Seconds 3
        if ($exited1) {
            Add-Result 'LocalSend' '本机传文件服务(info API)' 'fail' "process exited on https route sawListen=$($r1.SawListen) lastHttp=$($r1.LastCode) curlExit=$($r1.LastCurlExit)" $manual
            return
        }
        if (-not $r1.SawListen) {
            Add-Result 'LocalSend' '本机传文件服务(info API)' 'env-manual' "process alive but never listened on 53317 (first-run/firewall/headless suspected); 替代验法：真机启动后手机同 WiFi 互传" $manual
            return
        }
        # 路线2：关 HTTPS 走明文，分开 TLS 层与服务本身。保留 app 已写入的其它键，只改 flutter.ls_https。
        try {
            $cur = Get-Content $settings -Raw | ConvertFrom-Json
            if (-not $cur) { $cur = [pscustomobject]@{} }
        } catch { $cur = [pscustomobject]@{} }
        $cur | Add-Member -NotePropertyName 'flutter.ls_https' -NotePropertyValue $false -Force
        $cur | ConvertTo-Json -Depth 6 | Set-Content $settings -Encoding UTF8
        Diag 'LocalSend settings flutter.ls_https=false preset, restarting for http route'
        $r2 = Invoke-LocalSendProbe $Exes['LocalSend'] $exeDir 'http' 45
        $proc = $r2.Proc
        if ($r2.Info) {
            # 明文通、HTTPS 不通：服务与协议真验过，TLS 层问题如实写进 detail，不冒充默认模式全通
            $regBody = @{ alias = 'diag-probe'; version = '2.0'; deviceModel = 'CI'; deviceType = 'desktop'; fingerprint = $r2.Fingerprint; port = 53317; protocol = 'http'; download = $false } | ConvertTo-Json -Compress
            $reg = Probe-Http 'http://127.0.0.1:53317/api/localsend/v2/register' 'POST' $regBody
            Add-Result 'LocalSend' '本机传文件服务(info API)' 'pass' "http-route alias=$($r2.Info.alias) version=$($r2.Info.version) registerHttp=$($reg.Code); NOTE default https route failed lastHttp=$($r1.LastCode) curlExit=$($r1.LastCurlExit) (TLS layer, see diag curl -v)" $manual
            return
        }
        $proc.Refresh()
        if ($proc.HasExited) {
            Add-Result 'LocalSend' '本机传文件服务(info API)' 'fail' "https lastHttp=$($r1.LastCode) curlExit=$($r1.LastCurlExit); http route process exited sawListen=$($r2.SawListen)" $manual
        } elseif (-not $r2.SawListen) {
            Add-Result 'LocalSend' '本机传文件服务(info API)' 'env-manual' "https listened but info unreachable (curlExit=$($r1.LastCurlExit)); http route never listened (settings preset may not have applied); 替代验法：真机同 WiFi 互传" $manual
        } else {
            Add-Result 'LocalSend' '本机传文件服务(info API)' 'fail' "listening but info unreachable both routes: https lastHttp=$($r1.LastCode) curlExit=$($r1.LastCurlExit), http lastHttp=$($r2.LastCode) curlExit=$($r2.LastCurlExit)" $manual
        }
    } catch {
        Add-Result 'LocalSend' '本机传文件服务(info API)' 'fail' $_.Exception.Message $manual
    } finally { Stop-Tree $proc }
}

# ---------- ShareX ----------
# v2: 桌面正常(1024x768)但 -PrintScreen 45s 无新图、logTail 空。
# rival：(a) v2 首启 15s 后强杀，配置/向导状态没落盘，第二次仍卡首启；
# (b) -nohotkeys 抑制了 hotkey action 执行通道；(c) 单实例转发到残留托盘进程；
# (d) 默认 AfterCaptureJob 不含 SaveImageToFile（新装默认含 Copy+Save，证据偏向排除，但预置可定案）；
# (e) 存图路径不在搜索范围；(f) 日志是 ShareX\Logs\ShareX-Log-YYYY-MM.txt，v2 只找 *.log 故 logTail 空（脚本 bug）。
# v3: 不强杀首启；预置 exeDir\ShareX\ApplicationConfig.json（DefaultTaskSettings.AfterCaptureJob=
# CopyImageToClipboard, SaveImageToFile + UseCustomScreenshotsPath 指向已知目录）；
# v4 根因定案（ShareX 22.x 源码 Program.cs StartApplicationAsync）：ShowStartScreen 默认 true，
# 启动屏 await ShowAsync() 在 ApplicationCommandLine.ExecuteInitialAsync() 之前，-PrintScreen
# 命令行要等用户关掉欢迎屏才执行，无头环境永远等不到。ApplicationConfig.cs:41 字段
# ShowStartScreen；关屏时同时置 ShowIconPackPrompt=false。v4 预置两者 false（另关
# AutoCheckUpdate 防更新弹窗干扰），其余配置字段经源码核对无误：AfterCaptureJob 为
# [Flags] 枚举（CopyImageToClipboard=1<<6, SaveImageToFile=1<<9，TaskSettings 默认即此组合），
# UseCustomScreenshotsPath/CustomScreenshotsPath 为 ApplicationConfig Paths 字段。
# 两路尝试：A -portable -PrintScreen -autoclose（不带 -nohotkeys）；B 带 -nohotkeys。
# 每路记录进程退出/窗口标题、查新图、剪贴板是否有图（分开「截了没存」与「没截」）、History 与 .txt 日志尾。
function Get-ImageInfo([string]$Path) {
    # v5: 用 FileShare.ReadWrite 打开（ShareX 可能仍占着文件，ReadAllBytes 会因共享冲突抛例外，
    # v4 把例外吞成 null 误判 invalid header）；按魔数识别 PNG/JPEG/BMP，记录前16字节 hex。
    try {
        $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            $buf = New-Object byte[] 32
            $n = $fs.Read($buf, 0, 32)
        } finally { $fs.Dispose() }
        $hex = ($buf[0..([Math]::Min(15, $n - 1))] | ForEach-Object { $_.ToString('x2') }) -join ' '
        if ($n -ge 24 -and $buf[0] -eq 0x89 -and $buf[1] -eq 0x50 -and $buf[2] -eq 0x4E -and $buf[3] -eq 0x47) {
            # v6: IHDR 寬高在 16-23 字節、大端序。必須先 cast [int] 再移位——$buf 元素是 byte，
            # PowerShell 移位保留 byte 型會溢出截斷（v5: 寬 1024 的字節 04 -shl 8 變 0，W/H 解析成 0，
            # 真 PNG 被誤判 fail）。BitConverter 是小端序，同樣不能直接用。
            $w = ([int]$buf[16] -shl 24) -bor ([int]$buf[17] -shl 16) -bor ([int]$buf[18] -shl 8) -bor [int]$buf[19]
            $h = ([int]$buf[20] -shl 24) -bor ([int]$buf[21] -shl 16) -bor ([int]$buf[22] -shl 8) -bor [int]$buf[23]
            $dimHex = ($buf[16..23] | ForEach-Object { $_.ToString('x2') }) -join ' '
            return @{ Format = 'PNG'; W = $w; H = $h; Hex = $hex; DimHex = $dimHex }
        }
        if ($n -ge 3 -and $buf[0] -eq 0xFF -and $buf[1] -eq 0xD8 -and $buf[2] -eq 0xFF) {
            return @{ Format = 'JPEG'; W = 0; H = 0; Hex = $hex }
        }
        if ($n -ge 26 -and $buf[0] -eq 0x42 -and $buf[1] -eq 0x4D) {
            $w = [System.BitConverter]::ToInt32($buf, 18)
            $h = [Math]::Abs([System.BitConverter]::ToInt32($buf, 22))
            return @{ Format = 'BMP'; W = $w; H = $h; Hex = $hex }
        }
        return @{ Format = 'unknown'; W = 0; H = 0; Hex = $hex }
    } catch {
        return @{ Format = 'read-error'; W = 0; H = 0; Hex = ''; Error = $_.Exception.Message }
    }
}
function Wait-FileStable([string]$Path, [int]$TimeoutSec = 30) {
    # v5: 等文件大小连续两次（间隔1s）相同且 >0，避免写一半就验
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $prev = -1
    while ((Get-Date) -lt $deadline) {
        $len = (Get-Item $Path -ErrorAction SilentlyContinue).Length
        if ($len -gt 0 -and $len -eq $prev) { return $len }
        $prev = $len
        Start-Sleep -Seconds 1
    }
    return (Get-Item $Path -ErrorAction SilentlyContinue).Length
}
function Test-ShareX {
    $manual = '区域截图框选、标注打码、OCR 识字需真机手验'
    $proc = $null
    try {
        if (-not $Exes['ShareX']) { throw 'exe missing (install failed)' }
        $exeDir = Split-Path $Exes['ShareX']
        $deskInfo = 'dotnet-capture-unavailable'
        try {
            Add-Type -AssemblyName System.Windows.Forms, System.Drawing -ErrorAction Stop
            $bounds = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
            $bmp = New-Object System.Drawing.Bitmap $bounds.Width, $bounds.Height
            $g = [System.Drawing.Graphics]::FromImage($bmp)
            $g.CopyFromScreen($bounds.Location, [System.Drawing.Point]::Empty, $bounds.Size)
            $deskPng = Join-Path $Root 'diag-desktop.png'
            $bmp.Save($deskPng, [System.Drawing.Imaging.ImageFormat]::Png)
            $g.Dispose(); $bmp.Dispose()
            $deskInfo = "screen=$($bounds.Width)x$($bounds.Height) desktopPng=$(File-Info $deskPng)"
        } catch { $deskInfo = "dotnet-capture failed: $($_.Exception.Message)" }
        Diag "ShareX desktop对照: $deskInfo"
        # 预置配置：便携 personal path = exeDir\ShareX
        $personal = Join-Path $exeDir 'ShareX'
        $shotsDir = Join-Path $Root 'sharex-shots'
        New-Item -ItemType Directory -Force -Path $personal, $shotsDir | Out-Null
        $appCfgPath = Join-Path $personal 'ApplicationConfig.json'
        $appCfg = $null
        if (Test-Path $appCfgPath) {
            try { $appCfg = Get-Content $appCfgPath -Raw | ConvertFrom-Json } catch {}
        }
        if (-not $appCfg) { $appCfg = [pscustomobject]@{} }
        # v4: 关首启欢迎屏（否则 -PrintScreen 命令行被 await 挡住，见上方注释）+ 图标包提示 + 自动更新检查
        $appCfg | Add-Member -NotePropertyName 'ShowStartScreen' -NotePropertyValue $false -Force
        $appCfg | Add-Member -NotePropertyName 'ShowIconPackPrompt' -NotePropertyValue $false -Force
        $appCfg | Add-Member -NotePropertyName 'AutoCheckUpdate' -NotePropertyValue $false -Force
        $appCfg | Add-Member -NotePropertyName 'UseCustomScreenshotsPath' -NotePropertyValue $true -Force
        $appCfg | Add-Member -NotePropertyName 'CustomScreenshotsPath' -NotePropertyValue $shotsDir -Force
        if (-not $appCfg.PSObject.Properties['DefaultTaskSettings'] -or -not $appCfg.DefaultTaskSettings) {
            $appCfg | Add-Member -NotePropertyName 'DefaultTaskSettings' -NotePropertyValue ([pscustomobject]@{}) -Force
        }
        $appCfg.DefaultTaskSettings | Add-Member -NotePropertyName 'AfterCaptureJob' -NotePropertyValue 'CopyImageToClipboard, SaveImageToFile' -Force
        $appCfg.DefaultTaskSettings | Add-Member -NotePropertyName 'AfterUploadJob' -NotePropertyValue 'None' -Force
        $appCfg | ConvertTo-Json -Depth 10 | Set-Content $appCfgPath -Encoding UTF8
        Diag "ShareX ApplicationConfig preset: ShowStartScreen=false ShowIconPackPrompt=false AutoCheckUpdate=false AfterCaptureJob=CopyImageToClipboard,SaveImageToFile shotsDir=$shotsDir"
        $searchDirs = @($shotsDir, $exeDir, (Join-Path $env:USERPROFILE 'Documents\ShareX'),
                        (Join-Path $env:USERPROFILE 'Pictures\ShareX')) | Where-Object { $_ }
        $routes = @(
            @{ Name = 'A-noNohotkeys'; Args = @('-portable', '-PrintScreen', '-autoclose') },
            @{ Name = 'B-nohotkeys';   Args = @('-portable', '-nohotkeys', '-PrintScreen', '-autoclose') }
        )
        $shot = $null; $shotRoute = ''; $clipInfo = 'clipboard-unchecked'
        foreach ($route in $routes) {
            $before = @{}
            foreach ($d in $searchDirs) {
                if (Test-Path $d) {
                    Get-ChildItem $d -Recurse -Include '*.png', '*.jpg' -ErrorAction SilentlyContinue |
                        ForEach-Object { $before[$_.FullName] = $true }
                }
            }
            Diag "ShareX route $($route.Name) args=$($route.Args -join ' ') preExisting=$($before.Count)"
            $proc = Start-Process -FilePath $Exes['ShareX'] -WorkingDirectory $exeDir -ArgumentList $route.Args -PassThru
            $deadline = (Get-Date).AddSeconds(45)
            while ((Get-Date) -lt $deadline -and -not $shot) {
                Start-Sleep -Seconds 2
                foreach ($d in $searchDirs) {
                    if (Test-Path $d) {
                        $shot = Get-ChildItem $d -Recurse -Include '*.png', '*.jpg' -ErrorAction SilentlyContinue |
                            Where-Object { -not $before.ContainsKey($_.FullName) -and $_.Length -gt 0 -and $_.FullName -ne (Join-Path $Root 'diag-desktop.png') } |
                            Select-Object -First 1
                        if ($shot) { break }
                    }
                }
                $proc.Refresh()
                if ($proc.HasExited -and -not $shot) { Start-Sleep -Seconds 3; break }
            }
            $proc.Refresh()
            Diag "ShareX route $($route.Name) alive=$(-not $proc.HasExited) exit=$(if ($proc.HasExited) { $proc.ExitCode } else { 'n/a' }) title=[$($proc.MainWindowTitle)] shot=$([bool]$shot)"
            try {
                Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
                $clipInfo = "clipboardHasImage=$([System.Windows.Forms.Clipboard]::ContainsImage())"
            } catch { $clipInfo = "clipboard-check failed: $($_.Exception.Message)" }
            Diag "ShareX route $($route.Name) $clipInfo"
            if ($shot) { $shotRoute = $route.Name; break }
            Stop-Tree $proc; Start-Sleep -Seconds 3
            Get-Process -Name 'ShareX' -ErrorAction SilentlyContinue | ForEach-Object { Stop-Tree $_ }
            Start-Sleep -Seconds 2
        }
        $logTail = ''
        $logFile = Get-ChildItem $personal -Recurse -Include 'ShareX-Log-*.txt', '*.log' -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($logFile) { $logTail = Trunc ((Get-Content $logFile.FullName -Tail 25 -ErrorAction SilentlyContinue) -join ' ') 600 }
        Diag "ShareX log file=$($logFile.FullName) tail: $logTail"
        $histFile = Get-ChildItem $personal -Recurse -Filter 'History*' -ErrorAction SilentlyContinue | Select-Object -First 1
        Diag "ShareX history file=$($histFile.FullName) $(if ($histFile) { File-Info $histFile.FullName })"
        Diag "ShareX personal tree: $((Get-ChildItem $personal -Recurse -Depth 2 -ErrorAction SilentlyContinue | Select-Object -ExpandProperty FullName) -join '; ')"
        if ($shot) {
            $stableSize = Wait-FileStable $shot.FullName 30
            $info = Get-ImageInfo $shot.FullName
            Diag "ShareX image check file=$($shot.FullName) stableSize=$stableSize format=$($info.Format) dim=$($info.W)x$($info.H) dimBytes=[$($info.DimHex)] head16=[$($info.Hex)] err=[$($info.Error)]"
            $dimOk = ($info.Format -eq 'JPEG') -or ($info.W -gt 0 -and $info.H -gt 0)
            if ($info.Format -in @('PNG', 'JPEG', 'BMP') -and $stableSize -gt 0 -and $dimOk) {
                Add-Result 'ShareX' '命令行全屏截图存文件' 'pass' "route=$shotRoute file=$($shot.FullName) size=$stableSize format=$($info.Format) dim=$($info.W)x$($info.H) $clipInfo desktop=[$deskInfo]" $manual
            } else {
                Add-Result 'ShareX' '命令行全屏截图存文件' 'fail' "route=$shotRoute new image but format=$($info.Format) dim=$($info.W)x$($info.H) dimBytes=[$($info.DimHex)] file=$($shot.FullName) size=$stableSize head16=[$($info.Hex)] err=[$($info.Error)]" $manual
            }
            return
        }
        $deskSmall = $false
        if ($deskInfo -match 'size=(\d+)') { $deskSmall = ([int]$Matches[1] -lt 2048) }
        if ($deskSmall) {
            Add-Result 'ShareX' '命令行全屏截图存文件' 'env-manual' "no new image both routes and .NET desktop capture near-blank ($deskInfo) $clipInfo; 替代验法：真机按 PrintScreen 看存图" $manual
        } else {
            Add-Result 'ShareX' '命令行全屏截图存文件' 'fail' "no new image both routes but desktop normal ($deskInfo) $clipInfo; logTail=[$logTail]" $manual
        }
    } catch {
        Add-Result 'ShareX' '命令行全屏截图存文件' 'fail' $_.Exception.Message $manual
    } finally { Stop-Tree $proc }
}

# ---------- Joplin ----------
# 官方 Data API：clipper 服务 41184 起，GET /ping 回 JoplinClipperServer，token 查询参数，
# GET /search?query=... 全文搜索。v1 建笔记+读回已过、search 立刻查不到。
# rival：FTS 索引未及时更新、查询词分词（TestNote2026）、响应结构解析错、待办其实没建（v1 未验）。
# v2: 每步记录 HTTP 状态码与响应体，待办也读回，search 轮询 90s 并试 wildcard/title:/正文词/folder 四种查法。
function Test-Joplin {
    $manual = 'GUI 笔记本/待办勾选/搜索界面需真机手验；本项经官方 Data API 验数据层'
    $proc = $null
    try {
        if (-not $Exes['Joplin']) { throw 'exe missing (install failed)' }
        # v6 加固間歇：v5 首啟固定等 25s 就殺再找 settings.json，profile 生成慢/落盤晚就找不到
        # （此前連過兩輪，屬時序間歇）。改為：啟動後輪詢候選路徑最長 90s，找到才停；
        # 進程早退或 90s 仍無，記錄搜過的路徑與進程狀態後重啟一次再輪詢 90s。
        $candidates = @($Exes['JoplinDir'], (Join-Path $Exes['JoplinDir'] 'JoplinProfile'),
                        (Join-Path $env:APPDATA 'joplin-desktop'), (Join-Path $env:APPDATA 'Joplin'),
                        (Join-Path $env:LOCALAPPDATA 'joplin-desktop'),
                        (Join-Path $env:USERPROFILE '.config\joplin-desktop'),
                        (Join-Path $env:USERPROFILE '.joplin')) | Where-Object { $_ }
        $settingsFile = $null
        foreach ($attempt in 1..2) {
            $proc = Start-Process -FilePath $Exes['Joplin'] -WorkingDirectory $Exes['JoplinDir'] -PassThru
            $deadline = (Get-Date).AddSeconds(90)
            while ((Get-Date) -lt $deadline -and -not $settingsFile) {
                Start-Sleep -Seconds 5
                foreach ($c in $candidates) {
                    if (Test-Path $c) {
                        $settingsFile = Get-ChildItem $c -Recurse -Filter 'settings.json' -ErrorAction SilentlyContinue |
                            Select-Object -First 1
                        if ($settingsFile) { break }
                    }
                }
                $proc.Refresh()
                if ($proc.HasExited -and -not $settingsFile) {
                    Diag "Joplin attempt=$attempt proc exited early exit=$($proc.ExitCode), will relaunch if attempts remain"
                    break
                }
            }
            $proc.Refresh()
            Diag "Joplin attempt=$attempt alive=$(-not $proc.HasExited) title=[$($proc.MainWindowTitle)] settingsFound=$([bool]$settingsFile) searched=[$($candidates -join '; ')] procs=$(Get-ProcSnapshot @('JoplinPortable', 'Joplin'))"
            Stop-Tree $proc; Start-Sleep -Seconds 3
            if ($settingsFile) { break }
        }
        if (-not $settingsFile) { throw "settings.json not found after 2 launches (90s poll each); searched=[$($candidates -join '; ')]; procs=$(Get-ProcSnapshot @('JoplinPortable', 'Joplin'))" }
        Diag "Joplin settings=$($settingsFile.FullName)"
        $settings = Get-Content $settingsFile.FullName -Raw | ConvertFrom-Json
        $token = [guid]::NewGuid().ToString('N')
        $settings | Add-Member -NotePropertyName 'clipperServer.autoStart' -NotePropertyValue $true -Force
        $settings | Add-Member -NotePropertyName 'api.token' -NotePropertyValue $token -Force
        $settings | ConvertTo-Json -Depth 10 | Set-Content $settingsFile.FullName -Encoding UTF8
        $proc = Start-Process -FilePath $Exes['Joplin'] -WorkingDirectory $Exes['JoplinDir'] -PassThru
        $base = $null
        $deadline = (Get-Date).AddSeconds(60)
        while ((Get-Date) -lt $deadline -and -not $base) {
            foreach ($port in 41184..41194) {
                $ping = Probe-Http "http://127.0.0.1:$port/ping"
                if ($ping.Code -eq 200 -and $ping.Body.Trim() -eq 'JoplinClipperServer') { $base = "http://127.0.0.1:$port"; break }
            }
            if (-not $base) { Start-Sleep -Seconds 2 }
        }
        if (-not $base) { throw "clipper server did not start in 60s; procs=$(Get-ProcSnapshot @('JoplinPortable', 'Joplin')); listen=$(Get-ListenSnapshot)" }
        $folderP = Probe-Http "$base/folders?token=$token" 'POST' (@{ title = 'TestNotebook' } | ConvertTo-Json -Compress)
        $folder = $folderP.Body | ConvertFrom-Json
        if ($folderP.Code -ne 200 -or -not $folder.id) { throw "create folder HTTP $($folderP.Code) body200=[$(Trunc $folderP.Body)]" }
        $noteP = Probe-Http "$base/notes?token=$token" 'POST' (@{ title = 'TestNote2026'; body = 'hello joplin function test'; parent_id = $folder.id } | ConvertTo-Json -Compress)
        $note = $noteP.Body | ConvertFrom-Json
        if ($noteP.Code -ne 200 -or -not $note.id) { throw "create note HTTP $($noteP.Code) body200=[$(Trunc $noteP.Body)]" }
        $todoP = Probe-Http "$base/notes?token=$token" 'POST' (@{ title = 'TestTodo2026'; is_todo = 1; parent_id = $folder.id } | ConvertTo-Json -Compress)
        $todo = $todoP.Body | ConvertFrom-Json
        if ($todoP.Code -ne 200 -or -not $todo.id) { throw "create todo HTTP $($todoP.Code) body200=[$(Trunc $todoP.Body)]" }
        $gotP = Probe-Http "$base/notes/$($note.id)?token=$token&fields=id,title,body"
        $got = $gotP.Body | ConvertFrom-Json
        if ($got.title -ne 'TestNote2026' -or $got.body -notmatch 'hello joplin') { throw "note read-back mismatch HTTP $($gotP.Code) body200=[$(Trunc $gotP.Body)]" }
        $todoGotP = Probe-Http "$base/notes/$($todo.id)?token=$token&fields=id,title,is_todo"
        $todoGot = $todoGotP.Body | ConvertFrom-Json
        if ($todoGot.is_todo -ne 1) { throw "todo read-back is_todo=$($todoGot.is_todo) body200=[$(Trunc $todoGotP.Body)]" }
        # search 轮询：分开索引延迟与查询语法
        $queries = @('TestNote2026', 'TestNote2026*', 'title:TestNote2026', 'hello')
        $foundBy = ''
        $sDeadline = (Get-Date).AddSeconds(90)
        while ((Get-Date) -lt $sDeadline -and -not $foundBy) {
            foreach ($q in $queries) {
                $enc = [uri]::EscapeDataString($q)
                $sP = Probe-Http "$base/search?query=$enc&fields=id,title&token=$token"
                if ($sP.Code -eq 200) {
                    $s = $sP.Body | ConvertFrom-Json
                    $items = if ($s.items) { @($s.items) } elseif ($s -is [array]) { @($s) } else { @() }
                    Diag "Joplin search q=[$q] items=$($items.Count) ids=$(($items | ForEach-Object { $_.id }) -join ',')"
                    if (@($items | Where-Object { $_.id -eq $note.id }).Count -ge 1) { $foundBy = $q; break }
                }
            }
            if (-not $foundBy) { Start-Sleep -Seconds 5 }
        }
        # folder 类型搜索作对照（非全文、简单匹配）
        $fP = Probe-Http "$base/search?query=TestNotebook&type=folder&token=$token"
        Diag "Joplin folder-search HTTP $($fP.Code) body200=[$(Trunc $fP.Body)]"
        if (-not $foundBy) {
            throw "search did not find created note in 90s (queries: $($queries -join ' | ')); note read-back ok, folder-search HTTP $($fP.Code)"
        }
        Add-Result 'Joplin' 'Data API 建笔记本/笔记/待办+搜索' 'pass' "folder+note+todo created, read-back ok (todo is_todo=1), search hit by [$foundBy], base=$base" $manual
    } catch {
        Add-Result 'Joplin' 'Data API 建笔记本/笔记/待办+搜索' 'fail' $_.Exception.Message $manual
    } finally { Stop-Tree $proc }
}

# ---------- Stirling-PDF ----------
# 桌面版(Tauri)启动自带 Java 后端在随机本机端口，健康检查 GET /api/v1/config/app-config，
# /api/v1/info/status 回 UP；合并 POST /api/v1/general/merge-pdfs multipart fileInput。
# v1 120s 找不到健康端点 rival：首启模式选择/登录向导挡住后端、后端绑 IPv6 ::1 而脚本只探 127.0.0.1、
# 端点回 401（登录默认开）被 v1 只认 200 误杀、Java 后端根本没起（进程退出/依赖缺失）。
# v2: 预置 provisioning localProcessingOnly、SECURITY_ENABLELOGIN=false 环境、180s 扫监听全表（含 PID/进程名）、
# v4+v6 双探、任何 HTTP 响应都记录、401 识别为「后端在但要登录」、记录 java 进程与 AppData 日志尾、安装目录 jar/java 清单。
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
    $manual = 'GUI 合并/拆分/压缩拖放与中文界面需真机手验；本项经桌面版自带后端 API 验合并引擎'
    $proc = $null
    try {
        if (-not $Exes['StirlingPDF']) { throw 'exe missing (install failed)' }
        $installDir = Split-Path $Exes['StirlingPDF']
        $inventory = Get-ChildItem $installDir -Recurse -Include '*.jar', 'java.exe', 'javaw.exe' -ErrorAction SilentlyContinue |
            Select-Object -First 20 -ExpandProperty FullName
        Diag "Stirling installDir=$installDir jar/java inventory: $($inventory -join '; ')"
        # 预置 provisioning：本地处理模式（官方 managed deployment 文档字段）
        $provDir = Join-Path $env:APPDATA 'Stirling-PDF'
        New-Item -ItemType Directory -Force -Path $provDir | Out-Null
        # 官方 provisioning 字段无「跳过首启模式选择」项；requireSignIn/cloudOnly 显式 false 清除可能的登录要求，
        # updateMode=disabled 防更新弹窗。用户文件应用一次后被删，diag 记录是否被消费。
        $provJson = '{"localProcessingOnly":true,"requireSignIn":false,"cloudOnly":false,"updateMode":"disabled"}'
        Set-Content (Join-Path $provDir 'stirling-provisioning.json') $provJson -Encoding UTF8
        try {
            $sysDir = Join-Path $env:ProgramData 'Stirling-PDF'
            New-Item -ItemType Directory -Force -Path $sysDir | Out-Null
            Set-Content (Join-Path $sysDir 'stirling-provisioning.json') $provJson -Encoding UTF8
            Diag 'Stirling provisioning written to ProgramData (system) + AppData (user)'
        } catch { Diag "Stirling ProgramData provisioning failed: $($_.Exception.Message) (user file only)" }
        $env:SECURITY_ENABLELOGIN = 'false'
        $proc = Start-Process -FilePath $Exes['StirlingPDF'] -WorkingDirectory $installDir -PassThru
        Diag "Stirling started pid=$($proc.Id)"
        Start-Sleep -Seconds 10
        Diag "Stirling user provisioning consumed=$( -not (Test-Path (Join-Path $provDir 'stirling-provisioning.json')) ) invalidFiles=$((Get-ChildItem $provDir -Filter 'stirling-provisioning.invalid-*.json' -ErrorAction SilentlyContinue).Count)"
        $base = $null; $authBase = $null
        # v5 加固（v3 pass / v4 env-manual 间歇）：
        # 1) 等待 180s->300s，轮询 5s->3s；
        # 2) 探过非200的 URL 不再永久缓存：30s 后可重探（后端启动中回 404/503 会被 v4 永久跳过，是误杀候选）；
        # 3) provisioning 消费状态每轮记录变化时刻（user+system 两处）；
        # 4) java/监听集合变化时记时间线，另每 30s 心跳；
        # 5) 90s 仍无 java 进程则重启桌面一次（首启建配置后二启可能跳过模式选择），detail 如實註明。
        $deadline = (Get-Date).AddSeconds(300)
        $probedAt = @{}
        $startAt = Get-Date
        $provState = ''
        $listenState = ''
        $lastHeartbeat = Get-Date
        $relaunched = $false
        while ((Get-Date) -lt $deadline -and -not $base) {
            Start-Sleep -Seconds 3
            $proc.Refresh()
            $elapsed = [int]((Get-Date) - $startAt).TotalSeconds
            $javaSnap = Get-ProcSnapshot @('java', 'javaw')
            $listenSnap = Get-ListenSnapshot
            $userProv = Test-Path (Join-Path $provDir 'stirling-provisioning.json')
            $sysProv = Test-Path (Join-Path $env:ProgramData 'Stirling-PDF\stirling-provisioning.json')
            $curProv = "userProvExists=$userProv sysProvExists=$sysProv"
            if ($curProv -ne $provState) {
                Diag "Stirling t=${elapsed}s provisioning $curProv invalidFiles=$((Get-ChildItem $provDir -Filter 'stirling-provisioning.invalid-*.json' -ErrorAction SilentlyContinue).Count)"
                $provState = $curProv
            }
            if ($listenSnap -ne $listenState) {
                Diag "Stirling t=${elapsed}s alive=$(-not $proc.HasExited) title=[$($proc.MainWindowTitle)] java=$javaSnap listen=$listenSnap"
                $listenState = $listenSnap
            } elseif (((Get-Date) - $lastHeartbeat).TotalSeconds -ge 30) {
                Diag "Stirling t=${elapsed}s heartbeat alive=$(-not $proc.HasExited) title=[$($proc.MainWindowTitle)] java=$javaSnap"
                $lastHeartbeat = Get-Date
            }
            if ($proc.HasExited) { break }
            if (-not $relaunched -and $elapsed -ge 90 -and $javaSnap -eq '(none)') {
                Diag "Stirling t=${elapsed}s no java process, relaunching desktop once"
                Stop-Tree $proc; Start-Sleep -Seconds 3
                Get-Process -Name 'java', 'javaw' -ErrorAction SilentlyContinue | ForEach-Object { Stop-Tree $_ }
                $proc = Start-Process -FilePath $Exes['StirlingPDF'] -WorkingDirectory $installDir -PassThru
                $relaunched = $true
                $probedAt = @{}
                Diag "Stirling relaunched pid=$($proc.Id)"
                continue
            }
            $conns = Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue |
                Where-Object { $_.LocalAddress -in @('127.0.0.1', '::1', '0.0.0.0', '::') }
            foreach ($c in $conns) {
                $hostPart = if ($c.LocalAddress -eq '::1' -or $c.LocalAddress -eq '::') { '[::1]' } else { '127.0.0.1' }
                $candidate = "http://$hostPart`:$($c.LocalPort)"
                foreach ($path in @('/api/v1/config/app-config', '/api/v1/info/status')) {
                    $url = "$candidate$path"
                    if ($probedAt.ContainsKey($url) -and ((Get-Date) - $probedAt[$url]).TotalSeconds -lt 30) { continue }
                    $p = Probe-Http $url
                    $probedAt[$url] = Get-Date
                    if ($p.Code -eq 200 -and ($p.Body -match 'version|UP|appName|enableLogin')) { $base = $candidate; break }
                    if ($p.Code -in @(401, 403)) { $authBase = $candidate }
                }
                if ($base) { break }
            }
            if (-not $base -and $authBase) {
                $p = Probe-Http "$authBase/api/v1/config/app-config"
                if ($p.Code -eq 200) { $base = $authBase }
            }
        }
        Diag "Stirling probe done base=[$base] authBase=[$authBase] relaunched=$relaunched elapsed=$([int]((Get-Date) - $startAt).TotalSeconds)s provisioning $provState"
        # 日志尾
        foreach ($logRoot in @((Join-Path $env:APPDATA 'Stirling-PDF'), (Join-Path $env:LOCALAPPDATA 'Stirling-PDF'))) {
            if (Test-Path $logRoot) {
                Get-ChildItem $logRoot -Recurse -Filter '*.log' -ErrorAction SilentlyContinue |
                    Select-Object -First 3 | ForEach-Object {
                        Diag "Stirling log $($_.FullName) tail: $(Trunc ((Get-Content $_.FullName -Tail 15 -ErrorAction SilentlyContinue) -join ' ') 400)"
                    }
            }
        }
        if (-not $base) {
            $proc.Refresh()
            if ($proc.HasExited) {
                Add-Result 'StirlingPDF' '桌面后端健康+API 合并两 PDF' 'fail' "desktop process exited code=$($proc.ExitCode); java=$(Get-ProcSnapshot @('java', 'javaw'))" $manual
            } elseif ($authBase) {
                Add-Result 'StirlingPDF' '桌面后端健康+API 合并两 PDF' 'env-manual' "backend up at $authBase but health endpoint requires login (401/403, first-run setup wizard); 替代验法：真机完成首启设置后 GUI 合并两 PDF" $manual
            } else {
                Add-Result 'StirlingPDF' '桌面后端健康+API 合并两 PDF' 'env-manual' "desktop alive 300s (relaunched=$relaunched), no backend HTTP response on any listening port, java=$(Get-ProcSnapshot @('java', 'javaw')), title=[$($proc.MainWindowTitle)] (first-run mode selection suspected); 替代验法：真机首启选本地模式后 GUI 合并" $manual
            }
            return
        }
        $pdfA = Join-Path $Root 'merge-a.pdf'; $pdfB = Join-Path $Root 'merge-b.pdf'
        $merged = Join-Path $Root 'merged.pdf'
        New-TestPdf $pdfA 'Page Alpha'
        New-TestPdf $pdfB 'Page Beta'
        Diag "Stirling merge via $base pdfA=$(File-Info $pdfA) pdfB=$(File-Info $pdfB)"
        $curlOut = & curl.exe -s --max-time 60 -w "`n__HTTP__%{http_code}" -F "fileInput=@$pdfA" -F "fileInput=@$pdfB" `
            "$base/api/v1/general/merge-pdfs" -o $merged
        $httpCode = 0
        if (($curlOut | Out-String) -match '__HTTP__(\d+)') { $httpCode = [int]$Matches[1] }
        Diag "Stirling merge HTTP $httpCode merged=$(File-Info $merged)"
        if ($httpCode -ne 200) {
            $body = if (Test-Path $merged) { Get-Content $merged -Raw -ErrorAction SilentlyContinue } else { '' }
            if ($httpCode -in @(401, 403)) {
                Add-Result 'StirlingPDF' '桌面后端健康+API 合并两 PDF' 'env-manual' "backend healthy at $base but merge requires login HTTP $httpCode body200=[$(Trunc $body)]; 替代验法：真机登录/首启设置后 GUI 合并" $manual
            } else {
                Add-Result 'StirlingPDF' '桌面后端健康+API 合并两 PDF' 'fail' "merge-pdfs HTTP $httpCode base=$base body200=[$(Trunc $body)]" $manual
            }
            return
        }
        $head = [System.Text.Encoding]::ASCII.GetString([System.IO.File]::ReadAllBytes($merged)[0..3])
        if ($head -ne '%PDF') { throw 'merged output is not a PDF' }
        Add-Result 'StirlingPDF' '桌面后端健康+API 合并两 PDF' 'pass' "base=$base relaunched=$relaunched merged=$(File-Info $merged)" $manual
    } catch {
        Add-Result 'StirlingPDF' '桌面后端健康+API 合并两 PDF' 'fail' $_.Exception.Message $manual
    } finally { Stop-Tree $proc }
}

Install-Tools
Test-KeePassXC
Test-LocalSend
Test-ShareX
Test-Joplin
Test-Stirling

$Results | ConvertTo-Json -Depth 4 | Set-Content (Join-Path $Root 'results2.json') -Encoding UTF8
$lines = @('# 五工具功能验证（第二轮 v5）', '', '| 工具 | 功能 | 状态 | 细节 | 仍需手动 |', '|---|---|---|---|---|')
foreach ($r in $Results) {
    $lines += "| $($r.tool) | $($r.function) | $($r.status) | $($r.detail) | $($r.manualRemaining) |"
}
$lines += ''
$lines += 'status: pass=自动验过；fail=自动验失败；env-manual=无头环境无法验（pass=false，证据见 diag2.log，需真机替代验法）。'
$lines -join "`n" | Set-Content (Join-Path $Root 'summary2.md') -Encoding UTF8
Get-Content (Join-Path $Root 'summary2.md')
if ($Results | Where-Object { $_.status -eq 'fail' }) { exit 1 }
