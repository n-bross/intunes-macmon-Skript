#Requires -Version 7.1
$ErrorActionPreference = 'Stop'

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Definition
Set-Location $scriptDir
# Nur fuer die Graph-Hilfsfunktionen (Connect-Graph, Invoke-GraphGet); Fehler
# werden hier abgefangen und auf die Exit-Codes dieses Skripts abgebildet.
. "$scriptDir\common.ps1"

$configFile = if ($env:CONFIG_FILE) { $env:CONFIG_FILE } else { Join-Path $scriptDir 'pipeline_settings.env' }

$requiredEnv = @(
    'LOG_DIR',
    'MACMON_BASE',
    'MACMON_USER',
    'MACMON_PASSWORD',
    'AZURE_CLIENT_ID',
    'AZURE_CLIENT_SECRET',
    'AZURE_TENANT_ID',
    'INTUNE_CSV_PATH'
)

$validHeaders = @(
    'Device name,Last check-in,Wi-Fi MAC,EthernetMAC,Device ID',
    'Device name,Last check-in,Wi-Fi MAC,EthernetMAC',
    'Device name,Last check-in,Wi-Fi MAC,EthernetMac'
)

$EXIT_OK = 0
$EXIT_CONFIG = 10
$EXIT_NETWORK = 20
$EXIT_TLS = 30
$EXIT_AUTH = 40
$EXIT_API = 50
$EXIT_GRAPH = 60
$EXIT_DATA = 70
$EXIT_STRESS = 80

$summary = [System.Collections.ArrayList]::new()

function Write-Check {
    param(
        [string]$Status,
        [string]$Name,
        [string]$Message
    )

    $color = switch ($Status) {
        'OK'   { 'Green' }
        'WARN' { 'Yellow' }
        'FAIL' { 'Red' }
        default { 'White' }
    }

    $line = "[{0}] {1} - {2}" -f $Status, $Name, $Message
    Write-Host $line -ForegroundColor $color
    [void]$summary.Add($line)
}

function Stop-WithCode {
    param(
        [int]$Code,
        [string]$Name,
        [string]$Message
    )

    Write-Check -Status 'FAIL' -Name $Name -Message $Message
    Write-Host "Exit-Code: $Code" -ForegroundColor Red
    exit $Code
}

function Import-ConfigFile {
    param([string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        Stop-WithCode -Code $EXIT_CONFIG -Name 'Config' -Message "Konfiguration nicht gefunden: $Path"
    }

    # Gleicher Parser wie die Pipeline (common.ps1). Lesefehler (z.B. fehlende
    # Rechte) oder ungueltige Zeilen → Exit-Code 10 statt generischem Abbruch.
    try {
        Import-Config $Path
    } catch {
        Stop-WithCode -Code $EXIT_CONFIG -Name 'Config' -Message "Konfiguration nicht lesbar: $($_.Exception.Message)"
    }
}

function Get-MacmonAuthHeader {
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("$($env:MACMON_USER):$($env:MACMON_PASSWORD)"))
    return @{ Authorization = "Basic $b64"; Accept = 'application/json' }
}

function Test-TlsMessage {
    param([string]$Message)

    if ([string]::IsNullOrWhiteSpace($Message)) { return $false }
    return ($Message -match 'SSL|TLS|secure channel|trust relationship|zertifikat|certificate|Authentication failed')
}

# Liest eine ganzzahlige Einstellung mit Standardwert und Bereich.
# Ungueltige Werte brechen mit Exit-Code 10 (Config) ab.
function Get-IntSetting {
    param([string]$Name, [int]$Default, [int]$Min, [int]$Max)
    $raw = [string](Get-Item -Path "env:$Name" -ErrorAction SilentlyContinue).Value
    if ([string]::IsNullOrWhiteSpace($raw)) { return $Default }
    $value = 0
    if ($raw.Trim() -notmatch '^\d+$' -or -not [int]::TryParse($raw.Trim(), [ref]$value) -or $value -lt $Min -or $value -gt $Max) {
        Stop-WithCode -Code $EXIT_CONFIG -Name 'Config' -Message "$Name muss eine Ganzzahl zwischen $Min und $Max sein (aktuell: '$raw')"
    }
    return $value
}

# Erfolgskriterium fuer den Stresstest: 2xx mit JSON-Antwort (macmon-API).
# 404 zaehlt nur, wenn schon der Login-Check 404 lieferte (dort als WARN gemeldet);
# lieferte der Login 2xx, ist ein 404 unter Last ein Fehler.
# Alles andere (0, 3xx, 401/403, 429, 5xx, ...) gilt als Fehler.
function Test-MacmonAnswered {
    param([int]$StatusCode, [bool]$IsJson, [bool]$AcceptNotFound)
    if ($StatusCode -ge 200 -and $StatusCode -lt 300) { return $IsJson }
    return ($AcceptNotFound -and $StatusCode -eq 404)
}

# HTTP-Probe ohne Weiterleitungen. Liefert den echten HTTP-Status (auch 3xx/4xx/5xx)
# oder StatusCode 0, wenn keine HTTP-Antwort kam. Kein Raten aus Fehlertexten.
function Invoke-HttpProbe {
    param(
        [string]$Method = 'Get',
        [string]$Uri,
        [hashtable]$Headers = @{},
        [int]$TimeoutSec = 10,
        [bool]$SkipCert = $false
    )

    $webParams = @{ UseBasicParsing = $true; Method = $Method; Uri = $Uri; Headers = $Headers; TimeoutSec = $TimeoutSec; MaximumRedirection = 0; SkipHttpErrorCheck = $true; ErrorAction = 'SilentlyContinue'; ErrorVariable = 'probeErrors' }
    if ($SkipCert) { $webParams.SkipCertificateCheck = $true }
    $probeErrors = $null
    $resp = $null
    try { $resp = Invoke-WebRequest @webParams } catch { $probeErrors = @($_) }
    if ($resp -and $resp.StatusCode) {
        $isJson = $false
        $content = [string]$resp.Content
        if (-not [string]::IsNullOrWhiteSpace($content)) {
            try { $null = $content | ConvertFrom-Json -ErrorAction Stop; $isJson = $true } catch { $isJson = $false }
        }
        return [PSCustomObject]@{ StatusCode = [int]$resp.StatusCode; Message = ''; IsJson = $isJson }
    }
    $msg = if ($probeErrors -and $probeErrors[0].Exception) { [string]$probeErrors[0].Exception.Message } else { 'Keine Antwort erhalten' }
    return [PSCustomObject]@{ StatusCode = 0; Message = $msg; IsJson = $false }
}

Write-Host '=== Preflight Diagnose Start ===' -ForegroundColor Cyan

# Check 1: Config
Import-ConfigFile -Path $configFile
foreach ($k in $requiredEnv) {
    $item = Get-Item -Path "env:$k" -ErrorAction SilentlyContinue
    if (-not $item -or [string]::IsNullOrWhiteSpace($item.Value)) {
        Stop-WithCode -Code $EXIT_CONFIG -Name 'Config' -Message "Pflichtvariable fehlt oder leer: $k"
    }
}

# Diagnose-Einstellungen erst NACH dem Laden der Konfiguration lesen.
$stressRequests         = Get-IntSetting -Name 'DIAG_STRESS_REQUESTS'           -Default 20 -Min 0 -Max 1000
$stressParallel         = Get-IntSetting -Name 'DIAG_STRESS_PARALLEL'           -Default 10 -Min 1 -Max 100
$stressTimeoutSeconds   = Get-IntSetting -Name 'DIAG_STRESS_TIMEOUT_SECONDS'    -Default 12 -Min 1 -Max 600
$stressFailThresholdPct = Get-IntSetting -Name 'DIAG_STRESS_FAIL_THRESHOLD_PCT' -Default 20 -Min 0 -Max 100
$diagWarnEthMissingPct  = Get-IntSetting -Name 'DIAG_WARN_ETH_MISSING_PCT'      -Default 90 -Min 0 -Max 100

# MACMON_BASE muss eine absolute HTTPS-URL sein (Basic-Auth nie im Klartext).
$uriObj = $null
if (-not [System.Uri]::TryCreate($env:MACMON_BASE.Trim(), [System.UriKind]::Absolute, [ref]$uriObj) -or $uriObj.Scheme -ne 'https') {
    Stop-WithCode -Code $EXIT_CONFIG -Name 'Config' -Message "MACMON_BASE muss eine absolute https://-URL sein: $($env:MACMON_BASE)"
}
if ($uriObj.Query -or $uriObj.Fragment -or $env:MACMON_BASE.Contains('?') -or $env:MACMON_BASE.Contains('#')) {
    Stop-WithCode -Code $EXIT_CONFIG -Name 'Config' -Message "MACMON_BASE darf keine Query (?) und kein Fragment (#) enthalten: $($env:MACMON_BASE)"
}
$hostName = $uriObj.Host
$port     = $uriObj.Port
$macmonUri = $uriObj.AbsoluteUri

# Wie im Uploader: Zertifikate werden geprueft, ausser MACMON_SKIP_CERT_CHECK=true.
$skipCert = ($env:MACMON_SKIP_CERT_CHECK -eq 'true')

Write-Check -Status 'OK' -Name 'Config' -Message 'Konfiguration und Pflichtvariablen sind gesetzt.'

# Check 2: DNS + Port

try {
    [void][System.Net.Dns]::GetHostAddresses($hostName)
} catch {
    Stop-WithCode -Code $EXIT_NETWORK -Name 'Network' -Message "DNS-Aufloesung fehlgeschlagen fuer $hostName"
}

$tnc = Test-NetConnection -ComputerName $hostName -Port $port -WarningAction SilentlyContinue
if (-not $tnc.TcpTestSucceeded) {
    Stop-WithCode -Code $EXIT_NETWORK -Name 'Network' -Message "Port $port nicht erreichbar fuer $hostName"
}
Write-Check -Status 'OK' -Name 'Network' -Message "DNS und Port $port erreichbar fuer $hostName"

# Check 3: TLS/HTTPS handshake
# Jede HTTP-Antwort (auch 401/403/404) heisst: TLS-Handshake hat geklappt.
$head = Invoke-HttpProbe -Method 'Head' -Uri $macmonUri -TimeoutSec 10 -SkipCert $skipCert
if ($head.StatusCode -eq 0) {
    if (Test-TlsMessage -Message $head.Message) {
        Stop-WithCode -Code $EXIT_TLS -Name 'TLS' -Message "TLS/HTTPS Fehler: $($head.Message)"
    }
    Stop-WithCode -Code $EXIT_NETWORK -Name 'Network' -Message "HTTPS Verbindung fehlgeschlagen: $($head.Message)"
}
if ($skipCert) {
    Write-Check -Status 'WARN' -Name 'TLS' -Message 'HTTPS erreichbar, Zertifikat aber NICHT geprueft (MACMON_SKIP_CERT_CHECK=true).'
} else {
    Write-Check -Status 'OK' -Name 'TLS' -Message 'TLS/HTTPS Handshake inkl. Zertifikatspruefung erfolgreich.'
}

# Check 4: MacMon login check
$authHeaders = Get-MacmonAuthHeader
$login = Invoke-HttpProbe -Uri $macmonUri -Headers $authHeaders -TimeoutSec $stressTimeoutSeconds -SkipCert $skipCert
if ($login.StatusCode -ge 200 -and $login.StatusCode -lt 300) {
    # Ein 2xx allein bestaetigt keinen Login (z.B. Anmeldeseite eines Proxys mit
    # HTTP 200). Die macmon-API antwortet auf den geschuetzten Endpunkt mit JSON.
    if (-not $login.IsJson) {
        Stop-WithCode -Code $EXIT_API -Name 'MacMon Login' -Message "HTTP $($login.StatusCode), aber keine JSON-Antwort der macmon-API (Anmeldeseite/Proxy?). MACMON_BASE pruefen."
    }
    Write-Check -Status 'OK' -Name 'MacMon Login' -Message "Login-Check erfolgreich (HTTP $($login.StatusCode), JSON-Antwort)."
} elseif ($login.StatusCode -eq 404) {
    Write-Check -Status 'WARN' -Name 'MacMon Login' -Message 'Server antwortet mit HTTP 404, Login damit nicht bestaetigt. MACMON_BASE pruefen.'
} elseif ($login.StatusCode -in 401, 403) {
    Stop-WithCode -Code $EXIT_AUTH -Name 'MacMon Login' -Message "Authentifizierung fehlgeschlagen (HTTP $($login.StatusCode))."
} elseif ($login.StatusCode -ge 300 -and $login.StatusCode -lt 400) {
    Stop-WithCode -Code $EXIT_API -Name 'MacMon Login' -Message "API leitet weiter (HTTP $($login.StatusCode)). MACMON_BASE pruefen."
} elseif ($login.StatusCode -eq 0 -or $login.StatusCode -ge 500) {
    Stop-WithCode -Code $EXIT_API -Name 'MacMon Login' -Message "API nicht gesund (HTTP $($login.StatusCode)). $($login.Message)"
} else {
    Stop-WithCode -Code $EXIT_API -Name 'MacMon Login' -Message "Unerwartete API-Antwort (HTTP $($login.StatusCode))."
}

# Check 5: Graph API auth + endpoint
# Token im Prozess (kein 'az login'): kein Secret in der Befehlszeile, kein
# veraendertes oder zurueckgelassenes Azure-CLI-Profil.
try {
    Connect-Graph
} catch {
    Stop-WithCode -Code $EXIT_GRAPH -Name 'Graph API' -Message "Azure Login fehlgeschlagen. $($_.Exception.Message)"
}

$graphUri = 'https://graph.microsoft.com/v1.0/deviceManagement/managedDevices?$top=5&$select=deviceName,lastSyncDateTime,wiFiMacAddress,ethernetMacAddress'
try {
    $null = Invoke-GraphGet -Uri $graphUri
} catch {
    Stop-WithCode -Code $EXIT_GRAPH -Name 'Graph API' -Message "Graph Endpoint Test fehlgeschlagen. $($_.Exception.Message)"
}
Write-Check -Status 'OK' -Name 'Graph API' -Message 'Token und Endpoint-Test erfolgreich.'

# Check 6: CSV header + MAC sample
# Auf einer frischen Installation gibt es noch keinen Export (die CSV entsteht erst
# durch intunes_download.ps1 bzw. run_all.ps1). Dann nur Hinweis, kein Abbruch.
$csvPath = $env:INTUNE_CSV_PATH
if (Test-Path -LiteralPath $csvPath -PathType Container) {
    Stop-WithCode -Code $EXIT_CONFIG -Name 'CSV' -Message "INTUNE_CSV_PATH zeigt auf einen Ordner, nicht auf eine Datei: $csvPath"
}
if (-not (Test-Path -LiteralPath $csvPath)) {
    Write-Check -Status 'WARN' -Name 'CSV' -Message "Noch keine CSV vorhanden ($csvPath). Wird beim ersten Export erzeugt; Pruefung uebersprungen."
} else {
    try {
        $firstLine = Get-Content -LiteralPath $csvPath -TotalCount 1 -Encoding UTF8 -ErrorAction Stop
        $sampleRows = @(Import-Csv -LiteralPath $csvPath -Encoding UTF8 -ErrorAction Stop | Select-Object -First 200)
    } catch {
        Stop-WithCode -Code $EXIT_DATA -Name 'CSV' -Message "CSV nicht lesbar ($csvPath): $($_.Exception.Message)"
    }
    if ($null -eq $firstLine -or [string]::IsNullOrWhiteSpace([string]$firstLine)) {
        Stop-WithCode -Code $EXIT_DATA -Name 'CSV' -Message "CSV ist leer (kein Header): $csvPath. Intune-Export erneut ausfuehren."
    }
    $firstLine = ([string]$firstLine).TrimEnd("`r")
    if ($firstLine -notin $validHeaders) {
        Stop-WithCode -Code $EXIT_DATA -Name 'CSV' -Message "Unerwarteter CSV-Header: $firstLine"
    }

    if (-not $sampleRows -or $sampleRows.Count -eq 0) {
        Write-Check -Status 'WARN' -Name 'CSV' -Message 'CSV ist leer, Header aber gueltig.'
    } else {
        $wifiCount = ($sampleRows | Where-Object { -not [string]::IsNullOrWhiteSpace($_.'Wi-Fi MAC') }).Count
        $ethCount = ($sampleRows | Where-Object { -not [string]::IsNullOrWhiteSpace($_.'EthernetMAC') -or -not [string]::IsNullOrWhiteSpace($_.'EthernetMac') }).Count
        $ethMissingPct = [math]::Round((($sampleRows.Count - $ethCount) / [double]$sampleRows.Count) * 100, 1)

        if ($ethMissingPct -ge $diagWarnEthMissingPct) {
            Write-Check -Status 'WARN' -Name 'CSV' -Message "Ethernet-MAC in Stichprobe haeufig leer ($ethMissingPct% von $($sampleRows.Count))."
        } else {
            Write-Check -Status 'OK' -Name 'CSV' -Message "Header gueltig, Stichprobe ok (Wi-Fi=$wifiCount, Ethernet=$ethCount, Rows=$($sampleRows.Count))."
        }
    }
}

# Check 7: short stress test
if ($stressRequests -eq 0) {
    Write-Check -Status 'WARN' -Name 'Stress' -Message 'Stresstest uebersprungen (DIAG_STRESS_REQUESTS=0).'
} else {
$stressUri     = $macmonUri
$stressHeaders = $authHeaders
$stressTimeout = $stressTimeoutSeconds
$answeredDef   = ${function:Test-MacmonAnswered}.ToString()
$probeDef      = ${function:Invoke-HttpProbe}.ToString()
$acceptNotFound = ($login.StatusCode -eq 404)

$stressResults = 1..$stressRequests | ForEach-Object -Parallel {
    ${function:Test-MacmonAnswered} = $using:answeredDef
    ${function:Invoke-HttpProbe} = $using:probeDef
    $r = Invoke-HttpProbe -Uri $using:stressUri -Headers $using:stressHeaders -TimeoutSec $using:stressTimeout -SkipCert $using:skipCert
    [PSCustomObject]@{ Ok = (Test-MacmonAnswered -StatusCode $r.StatusCode -IsJson $r.IsJson -AcceptNotFound $using:acceptNotFound); StatusCode = $r.StatusCode; Message = $r.Message }
} -ThrottleLimit $stressParallel

$okCount   = @($stressResults | Where-Object { $_.Ok }).Count
$failCount = @($stressResults | Where-Object { -not $_.Ok }).Count

$failPct = [math]::Round(($failCount / [double]$stressRequests) * 100, 1)
if ($failCount -gt 0 -and $failPct -ge $stressFailThresholdPct) {
    Stop-WithCode -Code $EXIT_STRESS -Name 'Stress' -Message "Stresstest auffaellig: $failCount/$stressRequests fehlgeschlagen ($failPct%)."
}
if ($failCount -gt 0) {
    Write-Check -Status 'WARN' -Name 'Stress' -Message "Teilweise Fehler im Stresstest: $failCount/$stressRequests ($failPct%)."
} else {
    Write-Check -Status 'OK' -Name 'Stress' -Message "Stresstest stabil: $okCount/$stressRequests erfolgreich."
}
}

Write-Host '=== Preflight Diagnose Ende ===' -ForegroundColor Cyan
Write-Host "Exit-Code: $EXIT_OK" -ForegroundColor Green
exit $EXIT_OK
