param(
    [int]$Port = 18888
)

$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$baseDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$accountsFile = Join-Path $baseDir "accounts.json"
$configFile = Join-Path $baseDir "config.json"
$htmlFile = Join-Path $baseDir "console.html"

function Extract-RefCode([string]$inputVal) {
    if ([string]::IsNullOrWhiteSpace($inputVal)) { return "" }
    $v = $inputVal.Trim()
    $m = [regex]::Match($v, "[?&]ref=([A-Za-z0-9_\-]+)")
    if ($m.Success) { return $m.Groups[1].Value }
    return $v
}

function Invoke-CurlHttp {
    param(
        [string]$Url,
        [string]$Method = "GET",
        [hashtable]$Headers = @{},
        [string]$Body = $null,
        [string]$Proxy = "",
        [string]$CookieFile = "",
        [int]$TimeoutSec = 25
    )

    $tmpOut = [System.IO.Path]::GetTempFileName()
    $tmpErr = [System.IO.Path]::GetTempFileName()
    $tmpBody = $null

    try {
        $argsList = New-Object System.Collections.Generic.List[string]
        $argsList.Add("-sS")
        $argsList.Add("-L")
        $argsList.Add("--connect-timeout")
        $argsList.Add("15")
        $argsList.Add("--max-time")
        $argsList.Add("$TimeoutSec")
        $argsList.Add("-X")
        $argsList.Add($Method.ToUpper())
        $argsList.Add("-o")
        $argsList.Add($tmpOut)
        $argsList.Add("-w")
        $argsList.Add("%{http_code}")

        if (-not [string]::IsNullOrWhiteSpace($Proxy)) {
            $argsList.Add("-x")
            $argsList.Add($Proxy.Trim())
        }
        if (-not [string]::IsNullOrWhiteSpace($CookieFile)) {
            $argsList.Add("-b")
            $argsList.Add($CookieFile)
            $argsList.Add("-c")
            $argsList.Add($CookieFile)
        }
        foreach ($k in $Headers.Keys) {
            $argsList.Add("-H")
            $argsList.Add("${k}: $($Headers[$k])")
        }
        if ($null -ne $Body -and $Body.Length -gt 0) {
            $tmpBody = [System.IO.Path]::GetTempFileName()
            [System.IO.File]::WriteAllText($tmpBody, $Body, (New-Object System.Text.UTF8Encoding($false)))
            $argsList.Add("--data-binary")
            $argsList.Add("@$tmpBody")
        }
        $argsList.Add($Url)

        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = "curl.exe"
        $escaped = foreach ($a in $argsList) {
            if ($a -match '[\s"]') { '"' + ($a -replace '"', '\"') + '"' } else { $a }
        }
        $psi.Arguments = ($escaped -join " ")
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true

        $proc = [System.Diagnostics.Process]::Start($psi)
        $statusText = $proc.StandardOutput.ReadToEnd().Trim()
        $errText = $proc.StandardError.ReadToEnd().Trim()
        $proc.WaitForExit()

        $content = ""
        if (Test-Path $tmpOut) {
            $content = [System.IO.File]::ReadAllText($tmpOut, [System.Text.Encoding]::UTF8)
        }

        if ($proc.ExitCode -ne 0) {
            throw "curl 请求失败 (exit=$($proc.ExitCode)): $errText"
        }

        $statusCode = 0
        [void][int]::TryParse($statusText, [ref]$statusCode)
        return [ordered]@{
            status = $statusCode
            content = $content
            error = $errText
        }
    } finally {
        if (Test-Path $tmpOut) { Remove-Item $tmpOut -Force -ErrorAction SilentlyContinue }
        if (Test-Path $tmpErr) { Remove-Item $tmpErr -Force -ErrorAction SilentlyContinue }
        if ($tmpBody -and (Test-Path $tmpBody)) { Remove-Item $tmpBody -Force -ErrorAction SilentlyContinue }
    }
}

# Load or create persistent config.json
$defaultConfig = [ordered]@{
    referral_codes = @("J2AnFvdVonEOGOlX")
    max_per_referral = 10
    auto_use_own_referral = $true
    api_key_name = "app"
    api_key_expiry_days = 90
    poll_timeout_sec = 90
    poll_interval_sec = 4
    icloud_base_url = "https://icloud.22y.uk"
    icloud_token = ""
    global_proxy = ""
}

if (-not (Test-Path $configFile)) {
    $defaultConfig | ConvertTo-Json -Depth 5 | Set-Content -Path $configFile -Encoding UTF8
}
$loadedCfg = Get-Content -Raw $configFile -Encoding UTF8 | ConvertFrom-Json

# Shared thread-safe state
$state = [hashtable]::Synchronized(@{
    running = $false
    stop_requested = $false
    current_id = $null
    referral_codes = @($loadedCfg.referral_codes)
    max_per_referral = if ($loadedCfg.max_per_referral) { [int]$loadedCfg.max_per_referral } else { 10 }
    auto_use_own_referral = if ($null -ne $loadedCfg.auto_use_own_referral) { [bool]$loadedCfg.auto_use_own_referral } else { $true }
    api_key_name = if ($loadedCfg.api_key_name) { [string]$loadedCfg.api_key_name } else { "app" }
    api_key_expiry_days = if ($loadedCfg.api_key_expiry_days) { [int]$loadedCfg.api_key_expiry_days } else { 90 }
    poll_timeout_sec = if ($loadedCfg.poll_timeout_sec) { [int]$loadedCfg.poll_timeout_sec } else { 90 }
    poll_interval_sec = if ($loadedCfg.poll_interval_sec) { [int]$loadedCfg.poll_interval_sec } else { 4 }
    icloud_base_url = if ($loadedCfg.icloud_base_url) { [string]$loadedCfg.icloud_base_url } else { "https://icloud.22y.uk" }
    icloud_token = if ($loadedCfg.icloud_token) { [string]$loadedCfg.icloud_token } else { "" }
    global_proxy = if ($loadedCfg.PSObject.Properties["global_proxy"] -and $loadedCfg.global_proxy) { [string]$loadedCfg.global_proxy } else { "" }
    logs = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
    lock = New-Object object
})

if (-not (Test-Path $accountsFile)) {
    "[]" | Set-Content -Path $accountsFile -Encoding UTF8
}

function Save-Config {
    [System.Threading.Monitor]::Enter($state.lock)
    try {
        $cfgObj = [ordered]@{
            referral_codes = @($state.referral_codes)
            max_per_referral = [int]$state.max_per_referral
            auto_use_own_referral = [bool]$state.auto_use_own_referral
            api_key_name = [string]$state.api_key_name
            api_key_expiry_days = [int]$state.api_key_expiry_days
            poll_timeout_sec = [int]$state.poll_timeout_sec
            poll_interval_sec = [int]$state.poll_interval_sec
            icloud_base_url = [string]$state.icloud_base_url
            icloud_token = [string]$state.icloud_token
            global_proxy = [string]$state.global_proxy
        }
        $cfgObj | ConvertTo-Json -Depth 5 | Set-Content -Path $configFile -Encoding UTF8
    } finally {
        [System.Threading.Monitor]::Exit($state.lock)
    }
}

function Add-Log([string]$msg, [string]$level = "info") {
    $entry = [ordered]@{
        time = (Get-Date).ToString("HH:mm:ss")
        level = $level
        message = $msg
    }
    [void]$state.logs.Add($entry)
    while ($state.logs.Count -gt 400) {
        $state.logs.RemoveAt(0)
    }
}

function To-JsonArray($items) {
    $arr = @($items)
    if ($arr.Count -eq 0) { return "[]" }
    if ($arr.Count -eq 1) { return "[" + ($arr[0] | ConvertTo-Json -Depth 6) + "]" }
    return ($arr | ConvertTo-Json -Depth 6)
}

function Load-Accounts {
    [System.Threading.Monitor]::Enter($state.lock)
    try {
        if (-not (Test-Path $accountsFile)) { return @() }
        $raw = Get-Content -Raw $accountsFile -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) { return @() }
        $parsed = $raw | ConvertFrom-Json
        if ($null -eq $parsed) { return @() }
        if ($parsed -is [System.Array]) { return @($parsed) }
        return @($parsed)
    } finally {
        [System.Threading.Monitor]::Exit($state.lock)
    }
}

function Save-Accounts($list) {
    [System.Threading.Monitor]::Enter($state.lock)
    try {
        To-JsonArray $list | Set-Content -Path $accountsFile -Encoding UTF8
    } finally {
        [System.Threading.Monitor]::Exit($state.lock)
    }
}

function Get-ReferralStats($accounts) {
    $maxPer = [int]$state.max_per_referral
    $counts = @{}
    foreach ($a in $accounts) {
        if ($a.status -eq "done" -and -not [string]::IsNullOrWhiteSpace($a.referral_code)) {
            $rc = [string]$a.referral_code
            if (-not $counts.ContainsKey($rc)) { $counts[$rc] = 0 }
            $counts[$rc]++
        }
    }

    $pool = New-Object System.Collections.ArrayList
    $seen = @{}
    foreach ($c in @($state.referral_codes)) {
        $code = Extract-RefCode $c
        if (-not [string]::IsNullOrWhiteSpace($code) -and -not $seen.ContainsKey($code)) {
            $seen[$code] = $true
            $used = if ($counts.ContainsKey($code)) { [int]$counts[$code] } else { 0 }
            [void]$pool.Add([ordered]@{
                code = $code
                source = "configured"
                used = $used
                max = $maxPer
                remaining = [Math]::Max(0, $maxPer - $used)
            })
        }
    }

    if ($state.auto_use_own_referral) {
        foreach ($a in $accounts) {
            if ($a.status -eq "done" -and $a.PSObject.Properties["own_referral_code"] -and -not [string]::IsNullOrWhiteSpace($a.own_referral_code)) {
                $code = [string]$a.own_referral_code
                if (-not $seen.ContainsKey($code)) {
                    $seen[$code] = $true
                    $used = if ($counts.ContainsKey($code)) { [int]$counts[$code] } else { 0 }
                    [void]$pool.Add([ordered]@{
                        code = $code
                        source = "auto:" + $a.email
                        used = $used
                        max = $maxPer
                        remaining = [Math]::Max(0, $maxPer - $used)
                    })
                }
            }
        }
    }
    return @($pool)
}

function Parse-ImportText([string]$text) {
    $results = @()
    if ([string]::IsNullOrWhiteSpace($text)) { return $results }
    $trimmed = $text.Trim()
    if ($trimmed.StartsWith("[") -or $trimmed.StartsWith("{")) {
        try {
            $obj = $trimmed | ConvertFrom-Json
            $items = if ($obj -is [System.Array]) { $obj } else { @($obj) }
            foreach ($it in $items) {
                $em = if ($it.email) { "$($it.email)".Trim() } else { "" }
                $pu = if ($it.pickup_url) { "$($it.pickup_url)".Trim() } elseif ($it.pickup) { "$($it.pickup)".Trim() } elseif ($it.url) { "$($it.url)".Trim() } else { "" }
                if ($em -match "^[^@\s]+@[^@\s]+\.[^@\s]+$" -and $pu -match "^https?://") {
                    $results += [ordered]@{ email = $em; pickup_url = $pu }
                }
            }
            if ($results.Count -gt 0) { return $results }
        } catch {}
    }

    $lines = $text -split "`r?`n"
    foreach ($line in $lines) {
        $l = $line.Trim()
        if ([string]::IsNullOrWhiteSpace($l) -or $l.StartsWith("#")) { continue }
        $emMatch = [regex]::Match($l, "[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}")
        $urlMatch = [regex]::Match($l, "https?://[^\s,|`"'<>]+")
        if ($emMatch.Success -and $urlMatch.Success) {
            $results += [ordered]@{
                email = $emMatch.Value.Trim()
                pickup_url = $urlMatch.Value.Trim()
            }
        }
    }
    return $results
}

function Import-AccountRows($rows, [string]$sourceLabel = "导入") {
    $existing = Load-Accounts
    $emailSet = @{}
    foreach ($e in $existing) { $emailSet[$e.email.ToLower()] = $true }

    $added = 0
    $skipped = 0
    $newList = [System.Collections.ArrayList]@($existing)
    foreach ($row in $rows) {
        $key = $row.email.ToLower()
        if ($emailSet.ContainsKey($key)) {
            $skipped++
            continue
        }
        $emailSet[$key] = $true
        [void]$newList.Add([ordered]@{
            id = [guid]::NewGuid().ToString("N").Substring(0, 12)
            email = $row.email
            pickup_url = $row.pickup_url
            password = ""
            referral_code = ""
            own_referral_code = ""
            api_key = ""
            api_key_name = ""
            api_key_expires_at = ""
            firebase_uid = ""
            org_id = ""
            balance_micro_usd = $null
            balance_usd = $null
            balance_updated_at = ""
            status = "pending"
            message = "待注册"
            created_at = ""
            verified_at = ""
        })
        $added++
    }
    Save-Accounts $newList
    Add-Log "${sourceLabel}完成：新增 $added 条，重复跳过 $skipped 条" "info"
    return [ordered]@{ ok = $true; added = $added; skipped = $skipped }
}

# Background worker scriptblock (uses curl.exe for native socks5h/socks5/http proxy support)
$workerScript = {
    param($state, $accountsFile, $targetIds, $limitCount)

    $apiKey = "AIzaSyC8VPCQ94cqTlHbo3_u2ZXYgegwOTAnSwA"

    function W-Log([string]$msg, [string]$level = "info") {
        $entry = [ordered]@{
            time = (Get-Date).ToString("HH:mm:ss")
            level = $level
            message = $msg
        }
        [void]$state.logs.Add($entry)
        while ($state.logs.Count -gt 400) { $state.logs.RemoveAt(0) }
    }

    function W-Curl {
        param(
            [string]$Url,
            [string]$Method = "GET",
            [hashtable]$Headers = @{},
            [string]$Body = $null,
            [string]$Proxy = "",
            [string]$CookieFile = "",
            [int]$TimeoutSec = 25
        )
        $tmpOut = [System.IO.Path]::GetTempFileName()
        $tmpBody = $null
        try {
            $argsList = New-Object System.Collections.Generic.List[string]
            $argsList.Add("-sS")
            $argsList.Add("-L")
            $argsList.Add("--connect-timeout")
            $argsList.Add("15")
            $argsList.Add("--max-time")
            $argsList.Add("$TimeoutSec")
            $argsList.Add("-X")
            $argsList.Add($Method.ToUpper())
            $argsList.Add("-o")
            $argsList.Add($tmpOut)
            $argsList.Add("-w")
            $argsList.Add("%{http_code}")

            if (-not [string]::IsNullOrWhiteSpace($Proxy)) {
                $argsList.Add("-x")
                $argsList.Add($Proxy.Trim())
            }
            if (-not [string]::IsNullOrWhiteSpace($CookieFile)) {
                $argsList.Add("-b")
                $argsList.Add($CookieFile)
                $argsList.Add("-c")
                $argsList.Add($CookieFile)
            }
            foreach ($k in $Headers.Keys) {
                $argsList.Add("-H")
                $argsList.Add("${k}: $($Headers[$k])")
            }
            if ($null -ne $Body -and $Body.Length -gt 0) {
                $tmpBody = [System.IO.Path]::GetTempFileName()
                [System.IO.File]::WriteAllText($tmpBody, $Body, (New-Object System.Text.UTF8Encoding($false)))
                $argsList.Add("--data-binary")
                $argsList.Add("@$tmpBody")
            }
            $argsList.Add($Url)

            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = "curl.exe"
            $escaped = foreach ($a in $argsList) {
                if ($a -match '[\s"]') { '"' + ($a -replace '"', '\"') + '"' } else { $a }
            }
            $psi.Arguments = ($escaped -join " ")
            $psi.UseShellExecute = $false
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.CreateNoWindow = $true

            $proc = [System.Diagnostics.Process]::Start($psi)
            $statusText = $proc.StandardOutput.ReadToEnd().Trim()
            $errText = $proc.StandardError.ReadToEnd().Trim()
            $proc.WaitForExit()

            $content = if (Test-Path $tmpOut) { [System.IO.File]::ReadAllText($tmpOut, [System.Text.Encoding]::UTF8) } else { "" }
            if ($proc.ExitCode -ne 0) {
                throw "curl 请求失败 (exit=$($proc.ExitCode)): $errText"
            }
            $code = 0
            [void][int]::TryParse($statusText, [ref]$code)
            return [ordered]@{ status = $code; content = $content }
        } finally {
            if (Test-Path $tmpOut) { Remove-Item $tmpOut -Force -ErrorAction SilentlyContinue }
            if ($tmpBody -and (Test-Path $tmpBody)) { Remove-Item $tmpBody -Force -ErrorAction SilentlyContinue }
        }
    }

    function W-Load {
        [System.Threading.Monitor]::Enter($state.lock)
        try {
            $raw = Get-Content -Raw $accountsFile -Encoding UTF8
            if ([string]::IsNullOrWhiteSpace($raw)) { return @() }
            $p = $raw | ConvertFrom-Json
            if ($p -is [System.Array]) { return @($p) }
            return @($p)
        } finally {
            [System.Threading.Monitor]::Exit($state.lock)
        }
    }

    function W-Save($list) {
        [System.Threading.Monitor]::Enter($state.lock)
        try {
            $arr = @($list)
            $json = if ($arr.Count -eq 0) { "[]" } elseif ($arr.Count -eq 1) { "[" + ($arr[0] | ConvertTo-Json -Depth 6) + "]" } else { ($arr | ConvertTo-Json -Depth 6) }
            $json | Set-Content -Path $accountsFile -Encoding UTF8
        } finally {
            [System.Threading.Monitor]::Exit($state.lock)
        }
    }

    function W-UpdateItem([string]$id, [hashtable]$patch) {
        $all = W-Load
        foreach ($item in $all) {
            if ($item.id -eq $id) {
                foreach ($k in $patch.Keys) {
                    if ($item.PSObject.Properties[$k]) {
                        $item.$k = $patch[$k]
                    } else {
                        $item | Add-Member -NotePropertyName $k -NotePropertyValue $patch[$k] -Force
                    }
                }
                break
            }
        }
        W-Save $all
    }

    function W-PickReferralCode {
        $all = W-Load
        $maxPer = [int]$state.max_per_referral
        if ($maxPer -lt 1) { $maxPer = 10 }

        $counts = @{}
        foreach ($a in $all) {
            if ($a.status -eq "done" -and -not [string]::IsNullOrWhiteSpace($a.referral_code)) {
                $rc = [string]$a.referral_code
                if (-not $counts.ContainsKey($rc)) { $counts[$rc] = 0 }
                $counts[$rc]++
            }
        }

        $candidates = New-Object System.Collections.ArrayList
        $seen = @{}
        foreach ($c in @($state.referral_codes)) {
            $v = "$c".Trim()
            $m = [regex]::Match($v, "[?&]ref=([A-Za-z0-9_\-]+)")
            $code = if ($m.Success) { $m.Groups[1].Value } else { $v }
            if (-not [string]::IsNullOrWhiteSpace($code) -and -not $seen.ContainsKey($code)) {
                $seen[$code] = $true
                [void]$candidates.Add($code)
            }
        }
        if ($state.auto_use_own_referral) {
            foreach ($a in $all) {
                if ($a.status -eq "done" -and $a.PSObject.Properties["own_referral_code"] -and -not [string]::IsNullOrWhiteSpace($a.own_referral_code)) {
                    $code = [string]$a.own_referral_code
                    if (-not $seen.ContainsKey($code)) {
                        $seen[$code] = $true
                        [void]$candidates.Add($code)
                    }
                }
            }
        }

        foreach ($code in $candidates) {
            $used = if ($counts.ContainsKey($code)) { [int]$counts[$code] } else { 0 }
            if ($used -lt $maxPer) {
                return [ordered]@{ code = $code; used = $used; max = $maxPer }
            }
        }
        return $null
    }

    function W-GenPassword {
        $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
        $upper = "ABCDEFGHJKLMNPQRSTUVWXYZ"
        $lower = "abcdefghijkmnopqrstuvwxyz"
        $digits = "23456789"
        $symbols = "!@#%^*_+-="
        $all = $upper + $lower + $digits + $symbols
        $pick = {
            param([string]$cs)
            $b = New-Object byte[] 4
            $rng.GetBytes($b)
            return $cs[[BitConverter]::ToUInt32($b, 0) % $cs.Length]
        }
        $chars = @(
            (& $pick $upper), (& $pick $upper),
            (& $pick $lower), (& $pick $lower),
            (& $pick $digits), (& $pick $digits),
            (& $pick $symbols), (& $pick $symbols)
        )
        for ($i = 0; $i -lt 8; $i++) { $chars += (& $pick $all) }
        for ($i = $chars.Count - 1; $i -gt 0; $i--) {
            $b = New-Object byte[] 4
            $rng.GetBytes($b)
            $j = [BitConverter]::ToUInt32($b, 0) % ($i + 1)
            $tmp = $chars[$i]; $chars[$i] = $chars[$j]; $chars[$j] = $tmp
        }
        return (-join $chars)
    }

    try {
        $pollTimeout = [int]$state.poll_timeout_sec
        $pollInterval = [int]$state.poll_interval_sec
        $keyName = if ($state.api_key_name) { [string]$state.api_key_name } else { "app" }
        $keyDays = if ($state.api_key_expiry_days) { [int]$state.api_key_expiry_days } else { 90 }
        $proxy = if ($state.global_proxy) { [string]$state.global_proxy } else { "" }
        if ($pollTimeout -lt 15) { $pollTimeout = 90 }
        if ($pollInterval -lt 2) { $pollInterval = 4 }

        $list = W-Load
        $queue = @()
        if ($targetIds -and $targetIds.Count -gt 0) {
            $queue = @($list | Where-Object { $targetIds -contains $_.id -and $_.status -ne "done" })
        } else {
            $queue = @($list | Where-Object { $_.status -eq "pending" -or $_.status -eq "failed" })
            if ($limitCount -gt 0 -and $queue.Count -gt $limitCount) {
                $queue = @($queue | Select-Object -First $limitCount)
            }
        }

        if ($queue.Count -eq 0) {
            W-Log "没有待处理的账号。" "warn"
            return
        }

        $proxyLabel = if ([string]::IsNullOrWhiteSpace($proxy)) { "直连（未设置代理）" } else { $proxy }
        $limitLabel = if ($limitCount -gt 0) { "（数量限制: $limitCount）" } else { "" }
        W-Log "开始批量注册任务，本次计划 $($queue.Count) 个账号$limitLabel | 代理: $proxyLabel | Key名称: $keyName" "info"

        foreach ($acc in $queue) {
            if ($state.stop_requested) {
                W-Log "收到停止指令，已终止后续任务。" "warn"
                break
            }

            $pickedRef = W-PickReferralCode
            if ($null -eq $pickedRef) {
                W-Log "所有可用邀请码均已达到上限（每个最多 $($state.max_per_referral) 个），已自动停止，请补充新邀请码。" "error"
                break
            }
            $refCode = $pickedRef.code
            $state.current_id = $acc.id
            $email = $acc.email
            $pickupUrl = $acc.pickup_url
            $password = if ($acc.password) { $acc.password } else { W-GenPassword }
            $cookieFile = [System.IO.Path]::GetTempFileName()

            try {
                W-UpdateItem $acc.id @{
                    status = "registering"
                    password = $password
                    referral_code = $refCode
                    message = "使用邀请码 $refCode ($($pickedRef.used + 1)/$($pickedRef.max)) 注册中..."
                }
                W-Log "[$email] Step 1: 绑定邀请码 $refCode (当前配额 $($pickedRef.used)/$($pickedRef.max))" "info"

                $refHeaders = @{
                    "Content-Type" = "application/json"
                    "Origin" = "https://platform.asari.ai"
                    "Referer" = "https://platform.asari.ai/signup?ref=$refCode"
                    "User-Agent" = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
                }
                $refResp = W-Curl -Url "https://platform.asari.ai/api/auth/referral" -Method "POST" -Headers $refHeaders -Body (@{ code = $refCode } | ConvertTo-Json -Compress) -Proxy $proxy -CookieFile $cookieFile
                if ($refResp.status -lt 200 -or $refResp.status -ge 300) {
                    throw "绑定邀请码失败 (HTTP $($refResp.status)): $($refResp.content)"
                }
                W-Log "[$email] 邀请码绑定完成 (HTTP $($refResp.status))" "info"

                $fbHeaders = @{
                    "Content-Type" = "application/json"
                    "Origin" = "https://platform.asari.ai"
                    "Referer" = "https://platform.asari.ai/"
                }

                # Step 2: SignUp (if already registered on retry, sign in instead and resend verification)
                W-Log "[$email] Step 2: Firebase 创建账号..." "info"
                $signUpBody = @{ email = $email; password = $password; returnSecureToken = $true } | ConvertTo-Json -Compress
                $signUpRaw = W-Curl -Url "https://identitytoolkit.googleapis.com/v1/accounts:signUp?key=$apiKey" -Method "POST" -Headers $fbHeaders -Body $signUpBody -Proxy $proxy
                if ($signUpRaw.status -lt 200 -or $signUpRaw.status -ge 300) {
                    if ($signUpRaw.content -match "EMAIL_EXISTS") {
                        W-Log "[$email] 邮箱已在 Firebase 存在，尝试直接登录继续验证..." "warn"
                        $signUpRaw = W-Curl -Url "https://identitytoolkit.googleapis.com/v1/accounts:signInWithPassword?key=$apiKey" -Method "POST" -Headers $fbHeaders -Body $signUpBody -Proxy $proxy
                        if ($signUpRaw.status -lt 200 -or $signUpRaw.status -ge 300) {
                            throw "Firebase 登录失败 (HTTP $($signUpRaw.status)): $($signUpRaw.content)"
                        }
                    } else {
                        throw "Firebase 注册失败 (HTTP $($signUpRaw.status)): $($signUpRaw.content)"
                    }
                }
                $signUpResp = $signUpRaw.content | ConvertFrom-Json
                $uid = $signUpResp.localId
                $idToken = $signUpResp.idToken
                $refreshToken = $signUpResp.refreshToken

                W-UpdateItem $acc.id @{
                    firebase_uid = $uid
                    created_at = (Get-Date).ToString("o")
                    message = "已创建 Firebase 账号，发送验证邮件..."
                }
                W-Log "[$email] Firebase 账号创建成功 (UID=$uid)" "success"

                # Step 3: Send verification email
                W-Log "[$email] Step 3: 发送邮箱验证邮件..." "info"
                $oobBody = @{ requestType = "VERIFY_EMAIL"; idToken = $idToken } | ConvertTo-Json -Compress
                $oobRaw = W-Curl -Url "https://identitytoolkit.googleapis.com/v1/accounts:sendOobCode?key=$apiKey" -Method "POST" -Headers $fbHeaders -Body $oobBody -Proxy $proxy
                if ($oobRaw.status -lt 200 -or $oobRaw.status -ge 300) {
                    throw "发送验证邮件失败 (HTTP $($oobRaw.status)): $($oobRaw.content)"
                }

                W-UpdateItem $acc.id @{
                    status = "verifying"
                    message = "等待验证邮件到达..."
                }

                # Step 4: Poll pickup URL with ?body=1 and verify oobCode (skipping stale/invalidated codes)
                $pollUrl = if ($pickupUrl.Contains("?")) { "${pickupUrl}&body=1" } else { "${pickupUrl}?body=1" }
                $triedCodes = @{}
                $verifiedOk = $false
                $deadline = (Get-Date).AddSeconds($pollTimeout)
                $attempt = 0

                while ((Get-Date) -lt $deadline) {
                    if ($state.stop_requested) { break }
                    $attempt++
                    $candidateCodes = New-Object System.Collections.ArrayList
                    try {
                        $mailResp = W-Curl -Url $pollUrl -Method "GET" -Proxy "" -TimeoutSec 20
                        try {
                            $mObj = $mailResp.content | ConvertFrom-Json
                            $msgs = if ($mObj.data -and $mObj.data.messages) { @($mObj.data.messages) } else { @() }
                            if ($msgs.Count -gt 0) {
                                $sorted = $msgs | Sort-Object -Property date -Descending
                                foreach ($msg in $sorted) {
                                    $prev = ("$($msg.preview)" -replace "\\u0026", "&")
                                    $mm = [regex]::Match($prev, "oobCode=([A-Za-z0-9_\-%]+)")
                                    if ($mm.Success) {
                                        $c = [Uri]::UnescapeDataString($mm.Groups[1].Value)
                                        if (-not $triedCodes.ContainsKey($c) -and -not $candidateCodes.Contains($c)) {
                                            [void]$candidateCodes.Add($c)
                                        }
                                    }
                                }
                            }
                        } catch {}
                        if ($candidateCodes.Count -eq 0) {
                            $decoded = $mailResp.content -replace "\\u0026", "&"
                            foreach ($mm in [regex]::Matches($decoded, "oobCode=([A-Za-z0-9_\-%]+)")) {
                                $c = [Uri]::UnescapeDataString($mm.Groups[1].Value)
                                if (-not $triedCodes.ContainsKey($c) -and -not $candidateCodes.Contains($c)) {
                                    [void]$candidateCodes.Add($c)
                                }
                            }
                        }
                    } catch {
                        W-Log "[$email] 第 $attempt 次取件异常: $($_.Exception.Message)" "warn"
                    }

                    foreach ($oobCode in $candidateCodes) {
                        $triedCodes[$oobCode] = $true
                        W-Log "[$email] 第 $attempt 次取件提取到 oobCode，正在核销..." "info"
                        $verifyRaw = W-Curl -Url "https://identitytoolkit.googleapis.com/v1/accounts:update?key=$apiKey" -Method "POST" -Headers $fbHeaders -Body (@{ oobCode = $oobCode } | ConvertTo-Json -Compress) -Proxy $proxy
                        if ($verifyRaw.status -ge 200 -and $verifyRaw.status -lt 300) {
                            $verifyResp = $verifyRaw.content | ConvertFrom-Json
                            if ($verifyResp.emailVerified) {
                                W-Log "[$email] 邮箱验证成功！" "success"
                                $verifiedOk = $true
                                break
                            }
                        } elseif ($verifyRaw.content -match "INVALID_OOB_CODE|EXPIRED_OOB_CODE") {
                            W-Log "[$email] 跳过已失效旧验证码，继续等待最新邮件..." "warn"
                        } else {
                            throw "核销验证链接失败 (HTTP $($verifyRaw.status)): $($verifyRaw.content)"
                        }
                    }

                    if ($verifiedOk) { break }
                    Start-Sleep -Seconds $pollInterval
                }

                if (-not $verifiedOk) {
                    throw "取件超时（${pollTimeout}秒内未收到有效的验证邮件）"
                }

                # Step 5: Refresh ID token
                W-Log "[$email] Step 5: 刷新 Firebase ID Token..." "info"
                $tokenRaw = W-Curl -Url "https://securetoken.googleapis.com/v1/token?key=$apiKey" -Method "POST" -Headers @{ "Content-Type" = "application/x-www-form-urlencoded" } -Body "grant_type=refresh_token&refresh_token=$refreshToken" -Proxy $proxy
                if ($tokenRaw.status -lt 200 -or $tokenRaw.status -ge 300) {
                    throw "刷新 Token 失败 (HTTP $($tokenRaw.status)): $($tokenRaw.content)"
                }
                $newIdToken = ($tokenRaw.content | ConvertFrom-Json).id_token

                # Step 6: Establish platform session with referral cookie
                W-Log "[$email] Step 6: 建立 Asari 平台会话（携带邀请码 Cookie）..." "info"
                $sessResp = W-Curl -Url "https://platform.asari.ai/api/auth/session" -Method "POST" -Headers $refHeaders -Body (@{ idToken = $newIdToken } | ConvertTo-Json -Compress) -Proxy $proxy -CookieFile $cookieFile
                if ($sessResp.status -lt 200 -or $sessResp.status -ge 300) {
                    throw "建立平台会话失败 (HTTP $($sessResp.status)): $($sessResp.content)"
                }

                # Step 7: Fetch own referral code from dashboard /
                W-Log "[$email] Step 7: 获取本账号专属邀请码..." "info"
                $ownRef = ""
                try {
                    $homeResp = W-Curl -Url "https://platform.asari.ai/" -Method "GET" -Headers @{ "User-Agent" = $refHeaders["User-Agent"] } -Proxy $proxy -CookieFile $cookieFile
                    $rm = [regex]::Match($homeResp.content, 'referralCode\\?":\\?"([A-Za-z0-9_\-]+)\\?"')
                    if ($rm.Success) {
                        $ownRef = $rm.Groups[1].Value
                        W-Log "[$email] 获取到本账号邀请码: $ownRef" "success"
                    } else {
                        W-Log "[$email] 未在首页提取到本账号邀请码" "warn"
                    }
                } catch {
                    W-Log "[$email] 获取本账号邀请码失败: $($_.Exception.Message)" "warn"
                }

                # Step 8: Create API Key named 'app'
                W-Log "[$email] Step 8: 创建 API Key (名称: $keyName)..." "info"
                $createdKey = ""
                $createdExpires = ""
                try {
                    $keysInfoRaw = W-Curl -Url "https://platform.asari.ai/api/api-keys" -Method "GET" -Headers @{ "User-Agent" = $refHeaders["User-Agent"] } -Proxy $proxy -CookieFile $cookieFile
                    $keysInfo = $keysInfoRaw.content | ConvertFrom-Json
                    $orgId = $keysInfo.current_org_id
                    $keyHeaders = @{
                        "Content-Type" = "application/json"
                        "Origin" = "https://platform.asari.ai"
                        "Referer" = "https://platform.asari.ai/api-keys"
                        "User-Agent" = $refHeaders["User-Agent"]
                    }
                    $createBody = @{
                        key_name = $keyName
                        expires_in_days = $keyDays
                        roles = @("inference_only")
                        org_id = $orgId
                    } | ConvertTo-Json -Compress
                    $keyRaw = W-Curl -Url "https://platform.asari.ai/api/api-keys" -Method "POST" -Headers $keyHeaders -Body $createBody -Proxy $proxy -CookieFile $cookieFile
                    if ($keyRaw.status -ge 200 -and $keyRaw.status -lt 300) {
                        $keyResp = $keyRaw.content | ConvertFrom-Json
                        $createdKey = $keyResp.api_key
                        $createdExpires = $keyResp.expires_at
                        W-Log "[$email] API Key ($keyName) 创建成功!" "success"
                    } else {
                        W-Log "[$email] 创建 API Key 返回 HTTP $($keyRaw.status): $($keyRaw.content)" "warn"
                    }
                } catch {
                    W-Log "[$email] 创建 API Key 失败: $($_.Exception.Message)" "warn"
                }

                # Step 9: Query account balance
                $balMicro = $null
                $balUsd = $null
                $balTime = ""
                if (-not [string]::IsNullOrWhiteSpace($orgId)) {
                    try {
                        $balRaw = W-Curl -Url "https://platform.asari.ai/api/billing/balance?org_id=$([Uri]::EscapeDataString($orgId))" -Method "GET" -Headers @{ "User-Agent" = $refHeaders["User-Agent"] } -Proxy $proxy -CookieFile $cookieFile
                        if ($balRaw.status -ge 200 -and $balRaw.status -lt 300) {
                            $balObj = $balRaw.content | ConvertFrom-Json
                            $balMicro = [long]$balObj.balance_micro_usd
                            $balUsd = [Math]::Round($balMicro / 1000000.0, 4)
                            $balTime = (Get-Date).ToString("o")
                            W-Log "[$email] 账号余额: `$$([string]::Format('{0:F2}', $balUsd))" "info"
                        }
                    } catch {
                        W-Log "[$email] 查询余额失败: $($_.Exception.Message)" "warn"
                    }
                }

                W-UpdateItem $acc.id @{
                    status = "done"
                    own_referral_code = $ownRef
                    api_key = $createdKey
                    api_key_name = $keyName
                    api_key_expires_at = $createdExpires
                    org_id = $orgId
                    balance_micro_usd = $balMicro
                    balance_usd = $balUsd
                    balance_updated_at = $balTime
                    message = "注册完成 | 自身邀请码: $ownRef"
                    verified_at = (Get-Date).ToString("o")
                }
                W-Log "[$email] 全流程完成！(UID=$uid, 自身邀请码=$ownRef)" "success"
            } catch {
                $errMsg = $_.Exception.Message
                W-UpdateItem $acc.id @{
                    status = "failed"
                    message = $errMsg
                }
                W-Log "[$email] 失败: $errMsg" "error"
            } finally {
                if (Test-Path $cookieFile) { Remove-Item $cookieFile -Force -ErrorAction SilentlyContinue }
            }

            if (-not $state.stop_requested) {
                Start-Sleep -Seconds 2
            }
        }
    } finally {
        $state.running = $false
        $state.current_id = $null
        $state.stop_requested = $false
    }
}

function Start-Worker($targetIds, [int]$limitCount = 0) {
    if ($state.running) { return $false }
    $state.running = $true
    $state.stop_requested = $false

    $rs = [runspacefactory]::CreateRunspace()
    $rs.Open()
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript($workerScript).AddArgument($state).AddArgument($accountsFile).AddArgument($targetIds).AddArgument($limitCount)
    $script:activePs = $ps
    $script:activeHandle = $ps.BeginInvoke()
    return $true
}

function Send-Response($ctx, [int]$code, [string]$contentType, [string]$body, [hashtable]$extraHeaders = @{}) {
    $res = $ctx.Response
    $res.StatusCode = $code
    $res.ContentType = $contentType
    foreach ($k in $extraHeaders.Keys) {
        $res.Headers.Add($k, $extraHeaders[$k])
    }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($body)
    $res.ContentLength64 = $bytes.Length
    $res.OutputStream.Write($bytes, 0, $bytes.Length)
    $res.OutputStream.Close()
}

function Read-RequestBody($req) {
    $sr = New-Object System.IO.StreamReader($req.InputStream, [System.Text.Encoding]::UTF8)
    try { return $sr.ReadToEnd() } finally { $sr.Close() }
}

$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add("http://127.0.0.1:$Port/")
$listener.Start()

Add-Log "Asari AI 注册控制台已启动: http://127.0.0.1:$Port/" "success"
Write-Output "Asari AI Console listening at http://127.0.0.1:$Port/"

try {
    while ($listener.IsListening) {
        $ctx = $listener.GetContext()
        $req = $ctx.Request
        $path = $req.Url.AbsolutePath
        $method = $req.HttpMethod

        try {
            if ($method -eq "GET" -and ($path -eq "/" -or $path -eq "/index.html")) {
                $html = Get-Content -Raw $htmlFile -Encoding UTF8
                Send-Response $ctx 200 "text/html; charset=utf-8" $html
            }
            elseif ($method -eq "GET" -and $path -eq "/api/state") {
                $accounts = Load-Accounts
                $refStats = Get-ReferralStats $accounts
                $payload = [ordered]@{
                    running = $state.running
                    stop_requested = $state.stop_requested
                    current_id = $state.current_id
                    referral_codes = @($state.referral_codes)
                    max_per_referral = [int]$state.max_per_referral
                    auto_use_own_referral = [bool]$state.auto_use_own_referral
                    api_key_name = [string]$state.api_key_name
                    poll_timeout_sec = [int]$state.poll_timeout_sec
                    poll_interval_sec = [int]$state.poll_interval_sec
                    icloud_base_url = [string]$state.icloud_base_url
                    has_icloud_token = -not [string]::IsNullOrWhiteSpace($state.icloud_token)
                    global_proxy = [string]$state.global_proxy
                    referral_stats = @($refStats)
                    accounts = @($accounts)
                    logs = @($state.logs)
                }
                Send-Response $ctx 200 "application/json; charset=utf-8" ($payload | ConvertTo-Json -Depth 6)
            }
            elseif ($method -eq "POST" -and $path -eq "/api/import") {
                $body = Read-RequestBody $req | ConvertFrom-Json
                $parsed = Parse-ImportText $body.text
                $res = Import-AccountRows $parsed "手动导入"
                Send-Response $ctx 200 "application/json; charset=utf-8" ($res | ConvertTo-Json)
            }
            elseif ($method -eq "POST" -and $path -eq "/api/proxy/test") {
                $raw = Read-RequestBody $req
                $body = if (-not [string]::IsNullOrWhiteSpace($raw)) { $raw | ConvertFrom-Json } else { $null }
                $testProxy = if ($body -and $null -ne $body.global_proxy) { "$($body.global_proxy)".Trim() } else { [string]$state.global_proxy }
                $sw = [System.Diagnostics.Stopwatch]::StartNew()
                try {
                    $r = Invoke-CurlHttp -Url "https://api.ipify.org?format=json" -Method "GET" -Proxy $testProxy -TimeoutSec 15
                    $sw.Stop()
                    if ($r.status -ge 200 -and $r.status -lt 300) {
                        $ip = ($r.content | ConvertFrom-Json).ip
                        $label = if ([string]::IsNullOrWhiteSpace($testProxy)) { "直连" } else { $testProxy }
                        Add-Log "代理测试成功 ($label) -> 出口 IP: $ip (${($sw.ElapsedMilliseconds)}ms)" "success"
                        Send-Response $ctx 200 "application/json; charset=utf-8" (@{ ok = $true; ip = $ip; ms = $sw.ElapsedMilliseconds } | ConvertTo-Json)
                    } else {
                        throw "HTTP $($r.status): $($r.content)"
                    }
                } catch {
                    $sw.Stop()
                    $errMsg = $_.Exception.Message
                    Add-Log "代理测试失败: $errMsg" "error"
                    Send-Response $ctx 502 "application/json; charset=utf-8" (@{ ok = $false; error = $errMsg } | ConvertTo-Json)
                }
            }
            elseif ($method -eq "POST" -and $path -eq "/api/sync-icloud") {
                $raw = Read-RequestBody $req
                $body = if (-not [string]::IsNullOrWhiteSpace($raw)) { $raw | ConvertFrom-Json } else { $null }
                if ($body -and $body.base_url) { $state.icloud_base_url = "$($body.base_url)".Trim().TrimEnd("/") }
                if ($body -and $null -ne $body.token -and -not [string]::IsNullOrWhiteSpace("$($body.token)")) {
                    $state.icloud_token = "$($body.token)".Trim()
                }
                Save-Config

                $baseUrl = $state.icloud_base_url.TrimEnd("/")
                $proxy = [string]$state.global_proxy
                $headers = @{ "Accept" = "application/json" }
                if (-not [string]::IsNullOrWhiteSpace($state.icloud_token)) {
                    $headers["Authorization"] = "Bearer $($state.icloud_token)"
                }

                Add-Log "正在连接 $baseUrl 同步 iCloud 别名邮箱..." "info"
                $icRaw = Invoke-CurlHttp -Url "$baseUrl/api/accounts" -Method "GET" -Headers $headers -Proxy $proxy -TimeoutSec 20
                if ($icRaw.status -eq 401) {
                    $errMsg = "icloud.22y.uk 返回 401 未经授权，请填写正确的 API Token（可在 icloud.22y.uk 页面设置或 F12 -> localStorage['icloud-prime.api-token'] 中获取）。"
                    Add-Log $errMsg "error"
                    Send-Response $ctx 401 "application/json; charset=utf-8" (@{ ok = $false; error = $errMsg } | ConvertTo-Json)
                    continue
                }
                if ($icRaw.status -lt 200 -or $icRaw.status -ge 300) {
                    throw "获取账号列表失败 (HTTP $($icRaw.status)): $($icRaw.content)"
                }

                $icAccounts = $icRaw.content | ConvertFrom-Json
                $accPayload = if ($icAccounts.PSObject.Properties["data"] -and $null -ne $icAccounts.data) { $icAccounts.data } else { $icAccounts }
                $accArr = if ($accPayload -is [System.Array]) { @($accPayload) } elseif ($null -ne $accPayload) { @($accPayload) } else { @() }
                $rows = @()
                $totalAliases = 0
                foreach ($ia in $accArr) {
                    if (-not $ia.id) { continue }
                    $aliasUrl = "$baseUrl/api/aliases?account_id=$([Uri]::EscapeDataString($ia.id))"
                    $aliasRaw = Invoke-CurlHttp -Url $aliasUrl -Method "GET" -Headers $headers -Proxy $proxy -TimeoutSec 60
                    if ($aliasRaw.status -lt 200 -or $aliasRaw.status -ge 300) {
                        Add-Log "拉取账号 $($ia.id) 别名失败 (HTTP $($aliasRaw.status))" "warn"
                        continue
                    }
                    $aliasResp = $aliasRaw.content | ConvertFrom-Json
                    $aliasContainer = if ($aliasResp.PSObject.Properties["data"] -and $null -ne $aliasResp.data) { $aliasResp.data } else { $aliasResp }
                    $aliases = if ($aliasContainer.PSObject.Properties["aliases"] -and $null -ne $aliasContainer.aliases) { @($aliasContainer.aliases) } elseif ($aliasContainer -is [System.Array]) { @($aliasContainer) } else { @() }
                    foreach ($al in $aliases) {
                        $totalAliases++
                        if ($al.PSObject.Properties["isActive"] -and $al.isActive -eq $false) { continue }
                        if ($al.PSObject.Properties["active"] -and $al.active -eq $false) { continue }
                        $em = if ($al.email) { "$($al.email)".Trim() } else { "" }
                        $pu = if ($al.pickup_url) { "$($al.pickup_url)".Trim() } else { "" }
                        if (-not [string]::IsNullOrWhiteSpace($pu) -and $pu.StartsWith("/")) {
                            $pu = "$baseUrl$pu"
                        }
                        if ($em -match "^[^@\s]+@[^@\s]+\.[^@\s]+$" -and $pu -match "^https?://") {
                            $rows += [ordered]@{ email = $em; pickup_url = $pu }
                        }
                    }
                }

                $impRes = Import-AccountRows $rows "icloud.22y.uk 同步"
                $impRes["icloud_accounts"] = $accArr.Count
                $impRes["total_aliases"] = $totalAliases
                Send-Response $ctx 200 "application/json; charset=utf-8" ($impRes | ConvertTo-Json)
            }
            elseif ($method -eq "POST" -and $path -eq "/api/balance/refresh") {
                $raw = Read-RequestBody $req
                $body = if (-not [string]::IsNullOrWhiteSpace($raw)) { $raw | ConvertFrom-Json } else { $null }
                $targetId = if ($body -and $body.id) { "$($body.id)" } else { "" }
                $proxy = [string]$state.global_proxy
                $apiKey = "AIzaSyC8VPCQ94cqTlHbo3_u2ZXYgegwOTAnSwA"
                $all = Load-Accounts
                $targets = if ($targetId) {
                    @($all | Where-Object { $_.id -eq $targetId -and $_.status -eq "done" })
                } else {
                    @($all | Where-Object { $_.status -eq "done" -and -not [string]::IsNullOrWhiteSpace($_.password) })
                }

                $updatedCount = 0
                $failedCount = 0
                foreach ($acc in $targets) {
                    $cookieFile = [System.IO.Path]::GetTempFileName()
                    try {
                        $fbHeaders = @{ "Content-Type" = "application/json"; "Origin" = "https://platform.asari.ai"; "Referer" = "https://platform.asari.ai/" }
                        $sRaw = Invoke-CurlHttp -Url "https://identitytoolkit.googleapis.com/v1/accounts:signInWithPassword?key=$apiKey" -Method "POST" -Headers $fbHeaders -Body (@{ email = $acc.email; password = $acc.password; returnSecureToken = $true } | ConvertTo-Json -Compress) -Proxy $proxy -TimeoutSec 20
                        if ($sRaw.status -lt 200 -or $sRaw.status -ge 300) { throw "Firebase 登录失败 HTTP $($sRaw.status)" }
                        $idToken = ($sRaw.content | ConvertFrom-Json).idToken

                        $hdrs = @{ "Content-Type" = "application/json"; "Origin" = "https://platform.asari.ai"; "Referer" = "https://platform.asari.ai/login"; "User-Agent" = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36" }
                        $sessRaw = Invoke-CurlHttp -Url "https://platform.asari.ai/api/auth/session" -Method "POST" -Headers $hdrs -Body (@{ idToken = $idToken } | ConvertTo-Json -Compress) -Proxy $proxy -CookieFile $cookieFile -TimeoutSec 20
                        if ($sessRaw.status -lt 200 -or $sessRaw.status -ge 300) { throw "会话建立失败 HTTP $($sessRaw.status)" }

                        $orgId = if ($acc.PSObject.Properties["org_id"] -and $acc.org_id) { [string]$acc.org_id } else { "" }
                        if ([string]::IsNullOrWhiteSpace($orgId)) {
                            $kRaw = Invoke-CurlHttp -Url "https://platform.asari.ai/api/api-keys" -Method "GET" -Headers @{ "User-Agent" = $hdrs["User-Agent"] } -Proxy $proxy -CookieFile $cookieFile -TimeoutSec 20
                            if ($kRaw.status -ge 200 -and $kRaw.status -lt 300) {
                                $orgId = ($kRaw.content | ConvertFrom-Json).current_org_id
                            }
                        }
                        if ([string]::IsNullOrWhiteSpace($orgId)) { throw "未获取到 org_id" }

                        $bRaw = Invoke-CurlHttp -Url "https://platform.asari.ai/api/billing/balance?org_id=$([Uri]::EscapeDataString($orgId))" -Method "GET" -Headers @{ "User-Agent" = $hdrs["User-Agent"] } -Proxy $proxy -CookieFile $cookieFile -TimeoutSec 20
                        if ($bRaw.status -lt 200 -or $bRaw.status -ge 300) { throw "查询余额失败 HTTP $($bRaw.status)" }
                        $balObj = $bRaw.content | ConvertFrom-Json
                        $balMicro = [long]$balObj.balance_micro_usd
                        $balUsd = [Math]::Round($balMicro / 1000000.0, 4)

                        $acc | Add-Member -NotePropertyName "org_id" -NotePropertyValue $orgId -Force
                        $acc | Add-Member -NotePropertyName "balance_micro_usd" -NotePropertyValue $balMicro -Force
                        $acc | Add-Member -NotePropertyName "balance_usd" -NotePropertyValue $balUsd -Force
                        $acc | Add-Member -NotePropertyName "balance_updated_at" -NotePropertyValue (Get-Date).ToString("o") -Force
                        $updatedCount++
                    } catch {
                        $failedCount++
                        Add-Log "[$($acc.email)] 刷新余额失败: $($_.Exception.Message)" "warn"
                    } finally {
                        if (Test-Path $cookieFile) { Remove-Item $cookieFile -Force -ErrorAction SilentlyContinue }
                    }
                }
                Save-Accounts $all
                Add-Log "余额刷新完成：成功 $updatedCount 个，失败 $failedCount 个" "info"
                Send-Response $ctx 200 "application/json; charset=utf-8" (@{ ok = $true; updated = $updatedCount; failed = $failedCount } | ConvertTo-Json)
            }
            elseif ($method -eq "POST" -and $path -eq "/api/config") {
                $body = Read-RequestBody $req | ConvertFrom-Json
                if ($null -ne $body.referral_codes) {
                    $cleanCodes = @()
                    $rawList = if ($body.referral_codes -is [string]) { $body.referral_codes -split "[\r\n,;]+" } else { @($body.referral_codes) }
                    foreach ($item in $rawList) {
                        $c = Extract-RefCode "$item"
                        if (-not [string]::IsNullOrWhiteSpace($c) -and ($cleanCodes -notcontains $c)) {
                            $cleanCodes += $c
                        }
                    }
                    if ($cleanCodes.Count -gt 0) { $state.referral_codes = $cleanCodes }
                }
                if ($body.max_per_referral) {
                    $state.max_per_referral = [Math]::Max(1, [Math]::Min(10, [int]$body.max_per_referral))
                }
                if ($null -ne $body.auto_use_own_referral) {
                    $state.auto_use_own_referral = [bool]$body.auto_use_own_referral
                }
                if ($body.api_key_name) {
                    $state.api_key_name = "$($body.api_key_name)".Trim()
                }
                if ($body.poll_timeout_sec) {
                    $state.poll_timeout_sec = [Math]::Max(15, [int]$body.poll_timeout_sec)
                }
                if ($body.icloud_base_url) {
                    $state.icloud_base_url = "$($body.icloud_base_url)".Trim().TrimEnd("/")
                }
                if ($null -ne $body.icloud_token -and -not [string]::IsNullOrWhiteSpace("$($body.icloud_token)")) {
                    $state.icloud_token = "$($body.icloud_token)".Trim()
                }
                if ($null -ne $body.global_proxy) {
                    $state.global_proxy = "$($body.global_proxy)".Trim()
                }
                Save-Config
                $pMsg = if ([string]::IsNullOrWhiteSpace($state.global_proxy)) { "直连" } else { $state.global_proxy }
                Add-Log "配置已保存：每码上限=$($state.max_per_referral)，Key=$($state.api_key_name)，代理=$pMsg" "info"
                Send-Response $ctx 200 "application/json; charset=utf-8" (@{
                    ok = $true
                    referral_codes = @($state.referral_codes)
                    max_per_referral = [int]$state.max_per_referral
                    auto_use_own_referral = [bool]$state.auto_use_own_referral
                    api_key_name = [string]$state.api_key_name
                    poll_timeout_sec = [int]$state.poll_timeout_sec
                    global_proxy = [string]$state.global_proxy
                } | ConvertTo-Json)
            }
            elseif ($method -eq "POST" -and $path -eq "/api/start") {
                $rawBody = Read-RequestBody $req
                $targetIds = @()
                $limitCount = 0
                if (-not [string]::IsNullOrWhiteSpace($rawBody)) {
                    $body = $rawBody | ConvertFrom-Json
                    if ($body.ids) { $targetIds = @($body.ids) }
                    if ($body.limit -and [int]$body.limit -gt 0) { $limitCount = [int]$body.limit }
                }
                $started = Start-Worker $targetIds $limitCount
                Send-Response $ctx 200 "application/json; charset=utf-8" (@{ ok = $started; running = $state.running; limit = $limitCount } | ConvertTo-Json)
            }
            elseif ($method -eq "POST" -and $path -eq "/api/stop") {
                $state.stop_requested = $true
                Add-Log "已请求停止，等待当前步骤结束..." "warn"
                Send-Response $ctx 200 "application/json; charset=utf-8" (@{ ok = $true } | ConvertTo-Json)
            }
            elseif ($method -eq "POST" -and $path -eq "/api/delete") {
                $body = Read-RequestBody $req | ConvertFrom-Json
                $existing = Load-Accounts
                if ($body.id) {
                    $kept = @($existing | Where-Object { $_.id -ne $body.id })
                    Save-Accounts $kept
                    Add-Log "已删除账号记录 $($body.id)" "info"
                } elseif ($body.mode -eq "failed") {
                    $kept = @($existing | Where-Object { $_.status -ne "failed" })
                    Save-Accounts $kept
                    Add-Log "已清理所有失败记录" "info"
                }
                Send-Response $ctx 200 "application/json; charset=utf-8" (@{ ok = $true } | ConvertTo-Json)
            }
            elseif ($method -eq "POST" -and $path -eq "/api/logs/clear") {
                $state.logs.Clear()
                Send-Response $ctx 200 "application/json; charset=utf-8" (@{ ok = $true } | ConvertTo-Json)
            }
            elseif ($method -eq "GET" -and $path -eq "/api/export") {
                $fmt = $req.QueryString["format"]
                $accounts = Load-Accounts
                if ($fmt -eq "csv") {
                    $lines = @("email,password,used_referral_code,own_referral_code,api_key,balance_usd,firebase_uid,status,pickup_url,verified_at")
                    foreach ($a in $accounts) {
                        $bStr = if ($null -ne $a.balance_usd) { $a.balance_usd } else { "" }
                        $lines += "`"$($a.email)`",`"$($a.password)`",`"$($a.referral_code)`",`"$($a.own_referral_code)`",`"$($a.api_key)`",`"$bStr`",`"$($a.firebase_uid)`",`"$($a.status)`",`"$($a.pickup_url)`",`"$($a.verified_at)`""
                    }
                    Send-Response $ctx 200 "text/csv; charset=utf-8" ($lines -join "`r`n") @{ "Content-Disposition" = "attachment; filename=asari_accounts.csv" }
                }
                elseif ($fmt -eq "txt") {
                    $lines = @()
                    foreach ($a in $accounts) {
                        $bStr = if ($null -ne $a.balance_usd) { "$" + [string]::Format('{0:F2}', [double]$a.balance_usd) } else { "-" }
                        $lines += "$($a.email)----$($a.password)----$($a.own_referral_code)----$($a.api_key)----$bStr----$($a.status)"
                    }
                    Send-Response $ctx 200 "text/plain; charset=utf-8" ($lines -join "`r`n") @{ "Content-Disposition" = "attachment; filename=asari_accounts.txt" }
                }
                else {
                    Send-Response $ctx 200 "application/json; charset=utf-8" (To-JsonArray $accounts) @{ "Content-Disposition" = "attachment; filename=asari_accounts.json" }
                }
            }
            else {
                Send-Response $ctx 404 "application/json; charset=utf-8" '{"error":"Not found"}'
            }
        } catch {
            $err = @{ error = $_.Exception.Message } | ConvertTo-Json
            Send-Response $ctx 500 "application/json; charset=utf-8" $err
        }
    }
} finally {
    $listener.Stop()
}
