#Requires -Version 5.1
<#
  DeyeCloud Auto-Updating Solar Dashboard Script
  Reads credentials from c:\Users\saray\AntiGravity_IDE\.env
  Fetches the last 100 days of daily station history + live snapshot + inverter TOU/Battery config
  Generates:
    - c:\Users\saray\AntiGravity_IDE\deye-dashboard\deye_dashboard.html
    - c:\Users\saray\AntiGravity_IDE\deye-dashboard\deye_history.csv
    - c:\Users\saray\AntiGravity_IDE\deye-dashboard\update.log
#>

param(
    [switch]$OpenBrowser
)

$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$RootDir   = Split-Path -Parent $ScriptDir
$EnvFile   = Join-Path $RootDir ".env"
$Template  = Join-Path $ScriptDir "dashboard_template.html"
$OutHtml   = Join-Path $ScriptDir "deye_dashboard.html"
$OutCsv    = Join-Path $ScriptDir "deye_history.csv"
$LogFile   = Join-Path $ScriptDir "update.log"

function Write-Log($msg) {
    $line = "[{0}] {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $msg
    Add-Content -Path $LogFile -Value $line -Encoding UTF8
    Write-Host $line
}

function Load-DotEnv($path) {
    if (-not (Test-Path $path)) { throw ".env file not found: $path" }
    $map = @{}
    foreach ($raw in Get-Content $path -Encoding UTF8) {
        $line = $raw.Trim()
        if (-not $line -or $line.StartsWith("#")) { continue }
        $idx = $line.IndexOf("=")
        if ($idx -gt 0) {
            $k = $line.Substring(0, $idx).Trim()
            $v = $line.Substring($idx + 1).Trim().Trim('"').Trim("'")
            $map[$k] = $v
        }
    }
    return $map
}

function Get-Sha256Hex($text) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($text)
    $hash = $sha.ComputeHash($bytes)
    return ([BitConverter]::ToString($hash) -replace "-", "").ToLower()
}

function Invoke-DeyePost($url, $bodyObj, $token = $null) {
    $headers = @{ "Content-Type" = "application/json" }
    if ($token) { $headers["Authorization"] = "Bearer $token" }
    $json = ($bodyObj | ConvertTo-Json -Depth 6 -Compress)
    return Invoke-RestMethod -Uri $url -Method Post -Headers $headers -Body $json -TimeoutSec 30
}

try {
    Write-Log "=== Starting DeyeCloud Dashboard Update ==="
    $cfg = Load-DotEnv $EnvFile

    $dcMap = @{
        "eu"    = "https://eu1-developer.deyecloud.com"
        "am"    = "https://us1-developer.deyecloud.com"
        "india" = "https://india-developer.deyecloud.com"
    }
    $dc = if ($cfg["DEYE_DATA_CENTER"]) { $cfg["DEYE_DATA_CENTER"].ToLower() } else { "eu" }
    $baseUrl = $dcMap[$dc]
    if (-not $baseUrl) { throw "Unsupported DEYE_DATA_CENTER: $dc" }

    $appId     = $cfg["DEYE_APP_ID"]
    $appSecret = $cfg["DEYE_APP_SECRET"]
    $stationId = [long]$cfg["DEYE_STATION_ID"]

    # 1. Authenticate
    $tokenBody = @{
        appSecret = $appSecret
        password  = (Get-Sha256Hex $cfg["DEYE_PASSWORD"])
    }
    if ($cfg["DEYE_EMAIL"]) {
        $tokenBody["email"] = $cfg["DEYE_EMAIL"]
    } elseif ($cfg["DEYE_MOBILE"]) {
        $tokenBody["mobile"] = $cfg["DEYE_MOBILE"]
        $tokenBody["countryCode"] = if ($cfg["DEYE_COUNTRY_CODE"]) { $cfg["DEYE_COUNTRY_CODE"] } else { "66" }
    }
    $tokResp = Invoke-DeyePost "$baseUrl/v1.0/account/token?appId=$appId" $tokenBody
    if (-not $tokResp.accessToken) {
        throw "Failed to obtain accessToken: $($tokResp | ConvertTo-Json -Compress)"
    }
    $token = $tokResp.accessToken
    Write-Log "Authenticated with DeyeCloud ($dc)."

    # 2. Fetch station list (to get station name & installedCapacity) + devices + latest
    $stList = Invoke-DeyePost "$baseUrl/v1.0/station/list" @{ page = 1; size = 20 } $token
    $stInfo = $stList.stationList | Where-Object { [long]$_.id -eq $stationId } | Select-Object -First 1
    $stationName = if ($stInfo -and $stInfo.name) { $stInfo.name } else { "Station $stationId" }
    $installedCap = if ($stInfo -and $stInfo.installedCapacity) { [double]$stInfo.installedCapacity } else { 10.0 }

    $latest = Invoke-DeyePost "$baseUrl/v1.0/station/latest" @{ stationId = $stationId } $token
    $devResp = Invoke-DeyePost "$baseUrl/v1.0/station/device" @{ stationIds = @($stationId); page = 1; size = 20 } $token
    $invDev = $devResp.deviceListItems | Where-Object { $_.deviceType -eq "INVERTER" } | Select-Object -First 1
    $inverterSn = if ($invDev) { $invDev.deviceSn } else { "" }

    # 3. Fetch inverter config (best-effort)
    $cfgTou = $null; $cfgBat = $null; $cfgSys = $null
    if ($inverterSn) {
        try { $cfgTou = Invoke-DeyePost "$baseUrl/v1.0/config/tou" @{ deviceSn = $inverterSn } $token } catch { Write-Log "Warn: config/tou failed: $_" }
        try { $cfgBat = Invoke-DeyePost "$baseUrl/v1.0/config/battery" @{ deviceSn = $inverterSn } $token } catch { Write-Log "Warn: config/battery failed: $_" }
        try { $cfgSys = Invoke-DeyePost "$baseUrl/v1.0/config/system" @{ deviceSn = $inverterSn } $token } catch { Write-Log "Warn: config/system failed: $_" }
    }

    # 4. Fetch last 4 calendar months in <=25-day chunks (safely under Deye 31-day cap)
    $today = (Get-Date).Date
    $startMonth = (Get-Date -Year $today.Year -Month $today.Month -Day 1).AddMonths(-3)
    $endLimit = $today.AddDays(1)
    $allItems = @{}
    $cursor = $startMonth
    while ($cursor -lt $endLimit) {
        $chunkEnd = $cursor.AddDays(25)
        if ($chunkEnd -gt $endLimit) { $chunkEnd = $endLimit }
        $sStr = $cursor.ToString("yyyy-MM-dd")
        $eStr = $chunkEnd.ToString("yyyy-MM-dd")
        Write-Log "Fetching daily history: $sStr .. $eStr"
        $hist = Invoke-DeyePost "$baseUrl/v1.0/station/history" @{
            stationId   = $stationId
            granularity = 2
            startAt     = $sStr
            endAt       = $eStr
        } $token

        $rows = $hist.stationDataItems
        if ($rows) {
            foreach ($r in $rows) {
                $dStr = "{0:0000}-{1:00}-{2:00}" -f [int]$r.year, [int]$r.month, [int]$r.day
                $dt = [datetime]::ParseExact($dStr, "yyyy-MM-dd", $null)
                $gen  = [double]($r.generationValue)
                $cons = [double]($r.consumptionValue)
                $grid = [double]($r.purchaseValue)
                $exp  = [double]($r.gridValue)
                $chg  = [double]($r.chargeValue)
                $dis  = [double]($r.dischargeValue)
                $fph  = if ($null -ne $r.fullPowerHours -and [double]$r.fullPowerHours -gt 0) { [double]$r.fullPowerHours } elseif ($installedCap -gt 0) { $gen / $installedCap } else { 0 }
                $toBatt = [math]::Min($gen, $chg)
                $toLoad = [math]::Max(0.0, $gen - $toBatt - $exp)
                $solarSup = [math]::Max(0.0, $cons - $grid)
                $ss = if ($cons -gt 0) { [math]::Round(($solarSup / $cons) * 100.0, 1) } else { 0.0 }

                $allItems[$dStr] = [pscustomobject]@{
                    date     = $dStr
                    month    = $dt.ToString("yyyy-MM")
                    dow      = [int]$dt.DayOfWeek
                    cons     = [math]::Round($cons, 2)
                    gen      = [math]::Round($gen, 2)
                    chg      = [math]::Round($chg, 2)
                    dis      = [math]::Round($dis, 2)
                    grid     = [math]::Round($grid, 2)
                    export   = [math]::Round($exp, 2)
                    toLoad   = [math]::Round($toLoad, 2)
                    toBatt   = [math]::Round($toBatt, 2)
                    fph      = [math]::Round($fph, 2)
                    solarSup = [math]::Round($solarSup, 2)
                    selfSuff = $ss
                    partial  = ($dt -eq $today)
                }
            }
        }
        $cursor = $chunkEnd
    }

    $daysSorted = $allItems.Values | Sort-Object date
    Write-Log "Collected $($daysSorted.Count) daily records."

    # 5. Export CSV (UTF-8 BOM for Thai Excel)
    $csvLines = @("date,month,generation_kWh,consumption_kWh,gridPurchase_kWh,batteryCharge_kWh,batteryDischarge_kWh,fullPowerHours,selfSufficiency_pct")
    foreach ($d in $daysSorted) {
        $csvLines += ("{0},{1},{2},{3},{4},{5},{6},{7},{8}" -f $d.date, $d.month, $d.gen, $d.cons, $d.grid, $d.chg, $d.dis, $d.fph, $d.selfSuff)
    }
    [System.IO.File]::WriteAllLines($OutCsv, $csvLines, (New-Object System.Text.UTF8Encoding $true))

    # 6. Build Dashboard HTML
    $payload = [pscustomobject]@{
        meta = @{
            stationId         = $stationId
            stationName       = $stationName
            installedCapacity = $installedCap
            inverterSn        = $inverterSn
            updatedAt         = (Get-Date -Format "yyyy-MM-dd HH:mm:ss")
        }
        latest        = $latest
        configSystem  = $cfgSys
        configBattery = $cfgBat
        configTou     = $cfgTou
        days          = @($daysSorted)
    }
    $payloadJson = $payload | ConvertTo-Json -Depth 8 -Compress
    $tplContent = [System.IO.File]::ReadAllText($Template, [System.Text.Encoding]::UTF8)
    $finalHtml = $tplContent.Replace("/*__DEYE_PAYLOAD__*/", $payloadJson)
    [System.IO.File]::WriteAllText($OutHtml, $finalHtml, (New-Object System.Text.UTF8Encoding $false))

    Write-Log "Successfully updated: $OutHtml and $OutCsv"
    if ($OpenBrowser) {
        Start-Process $OutHtml
    }
}
catch {
    Write-Log "ERROR: $($_.Exception.Message)"
    throw
}
