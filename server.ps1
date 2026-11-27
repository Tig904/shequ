# MilkStudios 后端服务（PowerShell 版，Windows 自带，无需安装 Python / Node）
# 启动：powershell -ExecutionPolicy Bypass -File server.ps1
# 接口：
#   GET  /                首页 index.html
#   GET  /upload          作品上传页 upload.html
#   GET  /api/health      健康检查
#   GET  /api/works       作品列表
#   GET  /uploads/<f>     下载/预览已上传文件
#   POST /api/register    注册
#   POST /api/login       登录
#   POST /api/upload      上传文件（base64，需登录 Token）

$ErrorActionPreference = "Stop"

# ---------------- 配置 ----------------
$Port        = 8000
$BaseDir     = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$UsersFile   = Join-Path $BaseDir "users.json"
$WorksFile   = Join-Path $BaseDir "works.json"
$UploadDir   = Join-Path $BaseDir "uploads"
$LogFile     = Join-Path $BaseDir "access.log"
$SiteUrl     = "http://172.17.208.1:$Port"
$MaxUploadMB = 20
$MaxBodyBytes = 32MB

if (-not (Test-Path -LiteralPath $UploadDir)) { New-Item -ItemType Directory -Path $UploadDir | Out-Null }

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$script:ClientIP = "unknown"

# ---------------- 基础工具 ----------------
function Write-Log([string]$text) {
    try {
        $line = "[{0}] {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $text
        Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8
    } catch { }
}

function Get-Users {
    if (-not (Test-Path -LiteralPath $UsersFile)) { return @() }
    try {
        $raw = Get-Content -LiteralPath $UsersFile -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) { return @() }
        $parsed = $raw | ConvertFrom-Json
        if ($null -eq $parsed) { return @() }
        return @($parsed)
    } catch { return @() }
}

function Save-Users($users) {
    $json = ConvertTo-Json -InputObject @($users) -Depth 8
    [System.IO.File]::WriteAllText($UsersFile, $json, (New-Object System.Text.UTF8Encoding($false)))
}

function Get-Works {
    if (-not (Test-Path -LiteralPath $WorksFile)) { return @() }
    try {
        $raw = Get-Content -LiteralPath $WorksFile -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) { return @() }
        $parsed = $raw | ConvertFrom-Json
        if ($null -eq $parsed) { return @() }
        return @($parsed)
    } catch { return @() }
}

function Save-Works($works) {
    $json = ConvertTo-Json -InputObject @($works) -Depth 8
    [System.IO.File]::WriteAllText($WorksFile, $json, (New-Object System.Text.UTF8Encoding($false)))
}

function Get-Field($obj, [string]$name) {
    if ($null -eq $obj) { return $null }
    $prop = $obj.PSObject.Properties[$name]
    if ($null -ne $prop) { return $prop.Value }
    return $null
}

function Get-Hash([string]$password, [string]$salt) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $hash = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($salt + $password))
    $sha.Dispose()
    return -join ($hash | ForEach-Object { $_.ToString("x2") })
}

function New-Id([string]$prefix) {
    return $prefix + ([guid]::NewGuid().ToString("N").Substring(0, 12))
}

function Get-Mime([string]$ext) {
    switch ($ext.ToLower()) {
        ".png"  { "image/png" }
        ".jpg"  { "image/jpeg" }
        ".jpeg" { "image/jpeg" }
        ".gif"  { "image/gif" }
        ".webp" { "image/webp" }
        ".bmp"  { "image/bmp" }
        ".svg"  { "image/svg+xml" }
        ".mp4"  { "video/mp4" }
        ".webm" { "video/webm" }
        ".mp3"  { "audio/mpeg" }
        ".wav"  { "audio/wav" }
        ".pdf"  { "application/pdf" }
        ".txt"  { "text/plain; charset=utf-8" }
        ".json" { "application/json; charset=utf-8" }
        ".zip"  { "application/zip" }
        ".psd"  { "application/octet-stream" }
        ".blend" { "application/octet-stream" }
        default { "application/octet-stream" }
    }
}

function Test-Image([string]$mime, [string]$ext) {
    return ($mime -like "image/*") -or ($ext -match "^\..?(png|jpg|jpeg|gif|webp|bmp)")
}

function Find-Html([string]$name) {
    $path = Join-Path $BaseDir $name
    if (Test-Path -LiteralPath $path) { return $path }
    return $null
}

function Send-Bytes($stream, [int]$status, [string]$reason, $bodyBytes, [string]$contentType, [string]$extraHeaders) {
    if ($null -eq $bodyBytes) { $bodyBytes = New-Object byte[] 0 }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append("HTTP/1.1 $status $reason`r`n")
    [void]$sb.Append("Content-Type: $contentType`r`n")
    [void]$sb.Append("Content-Length: $($bodyBytes.Length)`r`n")
    [void]$sb.Append("Access-Control-Allow-Origin: *`r`n")
    [void]$sb.Append("Access-Control-Allow-Methods: GET, POST, OPTIONS`r`n")
    [void]$sb.Append("Access-Control-Allow-Headers: Content-Type, Authorization`r`n")
    [void]$sb.Append("Cache-Control: no-store`r`n")
    if ($extraHeaders) { [void]$sb.Append($extraHeaders) }
    [void]$sb.Append("Connection: close`r`n`r`n")
    $head = [System.Text.Encoding]::UTF8.GetBytes($sb.ToString())
    $stream.Write($head, 0, $head.Length)
    if ($bodyBytes.Length -gt 0) { $stream.Write($bodyBytes, 0, $bodyBytes.Length) }
    $stream.Flush()
}

function Send-Json($stream, [int]$status, [string]$reason, $obj) {
    $json = ConvertTo-Json -InputObject $obj -Depth 10 -Compress
    Send-Bytes $stream $status $reason ([System.Text.Encoding]::UTF8.GetBytes($json)) "application/json; charset=utf-8" ""
}

# ---------------- 业务逻辑 ----------------
function Get-UserByToken([string]$token) {
    if ([string]::IsNullOrWhiteSpace($token)) { return $null }
    foreach ($u in @(Get-Users)) {
        foreach ($t in @(Get-Field $u 'tokens')) {
            if ("$t" -eq $token) { return $u }
        }
    }
    return $null
}

function Handle-Request($stream, [string]$method, [string]$path, $rawBody, [string]$jsonBody, $headers) {
    $path = ($path -split "\?")[0]

    if ($method -eq "OPTIONS") { return Send-Bytes $stream 204 "No Content" $null "text/plain" "" }

    # ---- 静态页面 ----
    $pageMap = @{
        "/"                = "index.html"
        "/index.html"      = "index.html"
        "/MilkStudios.html" = "index.html"
        "/upload"          = "upload.html"
        "/upload.html"     = "upload.html"
    }
    if ($method -eq "GET" -and $pageMap.ContainsKey($path)) {
        $file = Find-Html $pageMap[$path]
        if (-not $file) { return Send-Json $stream 404 "Not Found" @{ ok = $false; message = "缺少页面文件 $($pageMap[$path])" } }
        return Send-Bytes $stream 200 "OK" ([System.IO.File]::ReadAllBytes($file)) "text/html; charset=utf-8" ""
    }

    # ---- 已上传文件 ----
    if ($method -eq "GET" -and $path -like "/uploads/*") {
        $name = [System.Uri]::UnescapeDataString($path.Substring("/uploads/".Length))
        if ($name -match "[/\\]") {
            return Send-Json $stream 400 "Bad Request" @{ ok = $false; message = "文件名不合法" }
        }
        $file = Join-Path $UploadDir $name
        if (-not (Test-Path -LiteralPath $file)) {
            return Send-Json $stream 404 "Not Found" @{ ok = $false; message = "文件不存在" }
        }
        $ext = [System.IO.Path]::GetExtension($file)
        $mime = Get-Mime $ext
        return Send-Bytes $stream 200 "OK" ([System.IO.File]::ReadAllBytes($file)) $mime "X-Content-Type-Options: nosniff`r`nContent-Disposition: inline`r`n"
    }

    # ---- 健康检查 ----
    if ($method -eq "GET" -and $path -eq "/api/health") {
        return Send-Json $stream 200 "OK" @{ ok = $true; service = "MilkStudios"; time = (Get-Date).ToString("o"); maxUploadMB = $MaxUploadMB }
    }

    # ---- 作品列表 ----
    if ($method -eq "GET" -and $path -eq "/api/works") {
        $works = @(Get-Works)
        $list = @()
        foreach ($w in $works) {
            $sizeVal = Get-Field $w 'size'
            if ($null -eq $sizeVal) { $sizeVal = 0 }
            $imgVal = Get-Field $w 'isImage'
            if ($null -eq $imgVal) { $imgVal = $false }
            $storedName = "$(Get-Field $w 'stored')"
            $list += [ordered]@{
                id         = "$(Get-Field $w 'id')"
                name       = "$(Get-Field $w 'name')"
                desc       = "$(Get-Field $w 'desc')"
                filename   = "$(Get-Field $w 'filename')"
                url        = "/uploads/" + [System.Uri]::EscapeDataString($storedName)
                size       = [int64]$sizeVal
                mime       = "$(Get-Field $w 'mime')"
                isImage    = [bool]$imgVal
                owner      = "$(Get-Field $w 'owner')"
                created_at = "$(Get-Field $w 'created_at')"
            }
        }
        return Send-Json $stream 200 "OK" @{ ok = $true; count = $list.Count; works = $list }
    }

    # ---- 注册 / 登录 ----
    if ($method -eq "POST" -and ($path -eq "/api/register" -or $path -eq "/api/login")) {
        $obj = $null
        try { $obj = $jsonBody | ConvertFrom-Json } catch { }
        if ($null -eq $obj) {
            return Send-Json $stream 400 "Bad Request" @{ ok = $false; message = "请求体格式错误，需为 JSON" }
        }

        if ($path -eq "/api/register") {
            $username = "$(Get-Field $obj 'username')".Trim()
            $email    = "$(Get-Field $obj 'email')".Trim().ToLower()
            $password = "$(Get-Field $obj 'password')"

            if ($username.Length -lt 2 -or $username.Length -gt 32) {
                return Send-Json $stream 400 "Bad Request" @{ ok = $false; message = "用户名需 2-32 个字符" }
            }
            if ($email -notmatch "@" -or $email.Length -gt 100) {
                return Send-Json $stream 400 "Bad Request" @{ ok = $false; message = "邮箱格式不正确" }
            }
            if ($password.Length -lt 6) {
                return Send-Json $stream 400 "Bad Request" @{ ok = $false; message = "密码至少 6 位" }
            }

            $users = @(Get-Users)
            foreach ($u in $users) {
                if ("$(Get-Field $u 'username')".ToLower() -eq $username.ToLower()) {
                    return Send-Json $stream 409 "Conflict" @{ ok = $false; message = "该用户名已被注册" }
                }
                if ("$(Get-Field $u 'email')".ToLower() -eq $email) {
                    return Send-Json $stream 409 "Conflict" @{ ok = $false; message = "该邮箱已被注册" }
                }
            }

            $salt = [guid]::NewGuid().ToString("N")
            $user = [ordered]@{
                id            = (New-Id "u_")
                username      = $username
                email         = $email
                salt          = $salt
                password_hash = (Get-Hash $password $salt)
                tokens        = @()
                created_at    = (Get-Date).ToString("o")
            }
            Save-Users (@($users) + @([pscustomobject]$user))
            Write-Log "注册成功 user=$username email=$email ip=$($script:ClientIP)"

            return Send-Json $stream 201 "Created" ([ordered]@{
                ok      = $true
                message = "注册成功，请登录"
                user    = [ordered]@{ id = $user.id; username = $username; email = $email }
            })
        }

        $account  = "$(Get-Field $obj 'account')".Trim()
        if ($account -eq "") { $account = "$(Get-Field $obj 'username')".Trim() }
        $password = "$(Get-Field $obj 'password')"
        if ($account -eq "" -or $password -eq "") {
            return Send-Json $stream 400 "Bad Request" @{ ok = $false; message = "账号和密码不能为空" }
        }

        $users = @(Get-Users)
        $matched = $null
        foreach ($u in $users) {
            if ("$(Get-Field $u 'username')".ToLower() -eq $account.ToLower() -or "$(Get-Field $u 'email')".ToLower() -eq $account.ToLower()) {
                $matched = $u
                break
            }
        }
        if ($null -eq $matched) {
            Write-Log "登录失败（账号不存在） account=$account ip=$($script:ClientIP)"
            return Send-Json $stream 401 "Unauthorized" @{ ok = $false; message = "账号或密码错误" }
        }
        if ((Get-Hash $password "$(Get-Field $matched 'salt')") -ne "$(Get-Field $matched 'password_hash')") {
            Write-Log "登录失败（密码错误） account=$account ip=$($script:ClientIP)"
            return Send-Json $stream 401 "Unauthorized" @{ ok = $false; message = "账号或密码错误" }
        }

        $token = "tk_" + ([guid]::NewGuid().ToString("N"))
        $tokens = @(@(Get-Field $matched 'tokens') | Where-Object { $_ } | Select-Object -Last 4) + @($token)
        $matched | Add-Member -NotePropertyName tokens -NotePropertyValue $tokens -Force
        Save-Users $users
        Write-Log "登录成功 user=$((Get-Field $matched 'username')) ip=$($script:ClientIP)"

        return Send-Json $stream 200 "OK" ([ordered]@{
            ok      = $true
            message = "登录成功"
            token   = $token
            user    = [ordered]@{
                id       = (Get-Field $matched 'id')
                username = (Get-Field $matched 'username')
                email    = (Get-Field $matched 'email')
            }
        })
    }

    # ---- 上传 ----
    if ($method -eq "POST" -and $path -eq "/api/upload") {
        $token = ""
        if ($headers -and $headers.ContainsKey("authorization")) { $token = ($headers["authorization"] -replace "^(?i)bearer\s+", "").Trim() }
        if ($token -eq "" -and $jsonBody -match '"token"\s*:\s*"([^"\\]+)"') { $token = $Matches[1] }

        $user = Get-UserByToken $token
        if ($null -eq $user) {
            return Send-Json $stream 401 "Unauthorized" @{ ok = $false; message = "请先登录后再上传" }
        }

        $name = ""; $desc = ""; $filename = ""; $data = ""
        if ($jsonBody -match '"name"\s*:\s*"((?:[^"\\]|\\.)*)"') { $name = $Matches[1] }
        if ($jsonBody -match '"desc"\s*:\s*"((?:[^"\\]|\\.)*)"') { $desc = $Matches[1] }
        if ($jsonBody -match '"filename"\s*:\s*"((?:[^"\\]|\\.)*)"') { $filename = $Matches[1] }

        $dataMark = $jsonBody.IndexOf('"data"')
        if ($dataMark -lt 0) {
            return Send-Json $stream 400 "Bad Request" @{ ok = $false; message = "缺少文件数据" }
        }
        $colon = $jsonBody.IndexOf(':', $dataMark)
        $start = $jsonBody.IndexOf('"', $colon) + 1
        $end = $jsonBody.IndexOf('"', $start)
        if ($start -le 0 -or $end -lt $start) {
            return Send-Json $stream 400 "Bad Request" @{ ok = $false; message = "文件数据格式错误" }
        }
        $data = $jsonBody.Substring($start, $end - $start) -replace "\s", ""

        try {
            $bytes = [System.Convert]::FromBase64String($data)
        } catch {
            return Send-Json $stream 400 "Bad Request" @{ ok = $false; message = "文件数据不是有效的 Base64" }
        }

        if ($bytes.Length -eq 0) {
            return Send-Json $stream 400 "Bad Request" @{ ok = $false; message = "文件内容为空" }
        }
        if ($bytes.Length -gt ($MaxUploadMB * 1MB)) {
            return Send-Json $stream 413 "Payload Too Large" @{ ok = $false; message = "文件超过 $MaxUploadMB MB 上限" }
        }

        if ($filename -eq "") { $filename = "未命名文件" }
        $filename = [System.Uri]::UnescapeDataString($filename)
        $safeName = ($filename -replace "[\\/:*?`"<>|]", "_")
        if ($safeName.Length -gt 80) {
            $extSuffix = [System.IO.Path]::GetExtension($safeName)
            $safeName = $safeName.Substring(0, 60) + $extSuffix
        }
        if ($safeName.Trim() -eq "" -or $safeName.Trim() -eq ".") { $safeName = "file" }

        $ext = [System.IO.Path]::GetExtension($safeName)
        $stored = (New-Id "f_") + $ext.ToLower()
        $dest = Join-Path $UploadDir $stored
        [System.IO.File]::WriteAllBytes($dest, $bytes)

        if ($name.Trim() -eq "") {
            $name = [System.IO.Path]::GetFileNameWithoutExtension($safeName)
        }

        $mime = Get-Mime $ext
        $work = [ordered]@{
            id         = (New-Id "w_")
            name       = $name.Trim()
            desc       = $desc.Trim()
            filename   = $safeName
            stored     = $stored
            size       = $bytes.Length
            mime       = $mime
            isImage    = (Test-Image $mime $ext)
            owner      = "$(Get-Field $user 'username')"
            created_at = (Get-Date).ToString("o")
        }
        Save-Works (@(Get-Works) + @([pscustomobject]$work))
        Write-Log "上传成功 user=$($work.owner) file=$safeName size=$($bytes.Length) ip=$($script:ClientIP)"

        return Send-Json $stream 201 "Created" ([ordered]@{
            ok      = $true
            message = "上传成功"
            work    = [ordered]@{
                id      = $work.id
                name    = $work.name
                desc    = $work.desc
                url     = "/uploads/$stored"
                size    = $work.size
                isImage = $work.isImage
            }
        })
    }

    return Send-Json $stream 404 "Not Found" @{ ok = $false; message = "接口不存在" }
}

# ---------------- 启动 ----------------
Write-Host ("=" * 52)
Write-Host "  MilkStudios 后端服务（PowerShell 版）"
Write-Host "  网页地址: $SiteUrl"
Write-Host "  上传页面: $SiteUrl/upload.html"
Write-Host "  本机地址: http://127.0.0.1:$Port"
Write-Host "  数据文件: $UsersFile"
Write-Host "  上传目录: $UploadDir"
Write-Host "  Ctrl+C 停止服务"
Write-Host ("=" * 52)

if (-not (Find-Html "index.html")) { Write-Host "  [警告] 同目录下没有 index.html，首页无法显示" }
if (-not (Find-Html "upload.html")) { Write-Host "  [警告] 同目录下没有 upload.html，上传页无法显示" }

$listener = $null
try {
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Any, $Port)
    $listener.Start()
} catch {
    Write-Host ""
    Write-Host "  [错误] 端口 $Port 无法监听（可能已被占用）。"
    Write-Host "         关闭占用该端口的程序，或修改本文件顶部的 `$Port 后重启。"
    Write-Host "         详细信息: $($_.Exception.Message)"
    exit 1
}

Write-Host "  服务已启动，浏览器即将打开…"
Write-Host ""
Start-Process $SiteUrl

while ($true) {
    try {
        $client = $listener.AcceptTcpClient()
    } catch {
        break
    }

    $method = "GET"; $path = "/"; $jsonBody = ""; $headers = $null
    try {
        $client.ReceiveTimeout = 20000
        $script:ClientIP = $client.Client.RemoteEndPoint.ToString()
        $stream = $client.GetStream()
        $stream.ReadTimeout = 20000

        $ms = New-Object System.IO.MemoryStream
        $buf = New-Object byte[] 8192
        $headerEnd = -1
        $contentLength = 0
        $total = 0
        $scanFrom = 0

        while ($true) {
            $n = $stream.Read($buf, 0, $buf.Length)
            if ($n -le 0) { break }
            $ms.Write($buf, 0, $n)
            $total += $n

            if ($headerEnd -lt 0) {
                $data = $ms.ToArray()
                $limit = $data.Length - 3
                for ($i = $scanFrom; $i -lt $limit; $i++) {
                    if ($data[$i] -eq 13 -and $data[$i+1] -eq 10 -and $data[$i+2] -eq 13 -and $data[$i+3] -eq 10) {
                        $headerEnd = $i + 4
                        $headerText = [System.Text.Encoding]::ASCII.GetString($data, 0, $i)
                        $lines = $headerText -split "`r`n"
                        $reqLine = $lines[0] -split " "
                        if ($reqLine.Length -ge 2) {
                            $method = $reqLine[0].ToUpper()
                            $path = $reqLine[1]
                        }
                        $headers = @{}
                        foreach ($ln in $lines) {
                            if ($ln -match "^([A-Za-z0-9-]+):\s*(.*)$") {
                                $headers[$Matches[1].ToLower()] = $Matches[2]
                            }
                        }
                        foreach ($k in $headers.Keys) {
                            if ($k -eq "content-length") { $contentLength = [int]$headers[$k] }
                        }
                        break
                    }
                }
                if ($headerEnd -lt 0) { $scanFrom = [Math]::Max(0, $data.Length - 3) }
            }

            if ($total -gt $MaxBodyBytes) { break }
            if ($headerEnd -ge 0 -and $total -ge ($headerEnd + $contentLength)) { break }
            if ($headerEnd -lt 0 -and $total -gt 65536) { break }
        }

        $all = $ms.ToArray()
        $ms.Dispose()

        $rawBody = $null
        if ($contentLength -gt 0 -and $headerEnd -ge 0) {
            $len = [Math]::Min($contentLength, [Math]::Max(0, $all.Length - $headerEnd))
            if ($len -gt 0) {
                $rawBody = New-Object byte[] $len
                [System.Array]::Copy($all, $headerEnd, $rawBody, 0, $len)
                $jsonBody = [System.Text.Encoding]::UTF8.GetString($rawBody)
            }
        }

        if ($total -gt $MaxBodyBytes) {
            Send-Json $stream 413 "Payload Too Large" @{ ok = $false; message = "请求体过大" }
        } else {
            Handle-Request $stream $method $path $rawBody $jsonBody $headers
        }
    } catch {
        $msg = "$($_.Exception.GetType().Name): $($_.Exception.Message)"
        try { Write-Log "请求处理异常 $method $path -> $msg" } catch { }
        try { Send-Json $stream 500 "Internal Server Error" @{ ok = $false; message = "服务器内部错误" } } catch { }
    } finally {
        try { $client.Close() } catch { }
    }
}
