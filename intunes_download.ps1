#Requires -Version 7.1
$ErrorActionPreference = 'Stop'

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Definition
Set-Location $scriptDir
. "$scriptDir\common.ps1"

$configFile = if ($env:CONFIG_FILE) { $env:CONFIG_FILE } else { Join-Path $scriptDir 'pipeline_settings.env' }
Import-Config $configFile

Assert-Env 'LOG_DIR'
Assert-Env 'INTUNE_CSV_PATH'
Assert-Env 'HOURS_DEFAULT'
Assert-Env 'AZURE_CLIENT_ID'
Assert-Env 'AZURE_CLIENT_SECRET'
Assert-Env 'AZURE_TENANT_ID'

Initialize-Logger $env:LOG_DIR 'intune_download'

$timer = [System.Diagnostics.Stopwatch]::StartNew()

# OUTPUT_FILE ist nur fuer Einzelaufrufe gedacht: run_all.ps1 laedt danach
# INTUNE_CSV_PATH hoch, ein abweichender Pfad wuerde dort nie ankommen.
$outputFile = $env:INTUNE_CSV_PATH
if ($env:OUTPUT_FILE) {
    if ($env:PIPELINE_RUN_ALL -eq '1') {
        warn "OUTPUT_FILE wird unter run_all.ps1 ignoriert; Export geht nach INTUNE_CSV_PATH ($($env:INTUNE_CSV_PATH))."
    } else {
        $outputFile = $env:OUTPUT_FILE
    }
}
$hours      = if ($env:HOURS)       { $env:HOURS }       else { $env:HOURS_DEFAULT }

$firstRun = ($env:FIRST_RUN -eq 'true')

# Zahlen vor dem Login pruefen, damit ein Tippfehler nicht erst nach der Anmeldung auffaellt.
$hoursValue = 0
if (-not $firstRun) {
    if ($hours -notmatch '^\d+$' -or -not [int]::TryParse($hours, [ref]$hoursValue) -or $hoursValue -lt 1 -or $hoursValue -gt 87600) {
        fail "HOURS muss eine Ganzzahl zwischen 1 und 87600 sein (aktuell: '$hours')"
    }
}

# INTUNE_ENRICH_ETHERNET_MAX: leer = unbegrenzt (dokumentierter Standard), 0 = unbegrenzt,
# alles andere muss eine gueltige positive Ganzzahl sein.
$enrichEthernetMax = 0
$enrichMaxRaw = [string]$env:INTUNE_ENRICH_ETHERNET_MAX
if (-not [string]::IsNullOrWhiteSpace($enrichMaxRaw)) {
    $enrichMaxRaw = $enrichMaxRaw.Trim()
    if ($enrichMaxRaw -notmatch '^\d+$' -or -not [int]::TryParse($enrichMaxRaw, [ref]$enrichEthernetMax)) {
        fail "INTUNE_ENRICH_ETHERNET_MAX muss leer oder eine Ganzzahl >= 0 sein (aktuell: '$($env:INTUNE_ENRICH_ETHERNET_MAX)')"
    }
}

# Feld fuer den inkrementellen Export:
#  enrolledDateTime (Standard) = nur neu eingerollte Geraete im Zeitfenster.
#  lastSyncDateTime            = auch bestehende Geraete, die sich im Zeitfenster
#                                gemeldet haben (z.B. neue/geaenderte Ethernet-MAC).
$filterField = if ([string]::IsNullOrWhiteSpace($env:INTUNE_FILTER_FIELD)) { 'enrolledDateTime' } else { $env:INTUNE_FILTER_FIELD.Trim() }
if ($filterField -notin @('enrolledDateTime', 'lastSyncDateTime')) {
    fail "INTUNE_FILTER_FIELD muss enrolledDateTime oder lastSyncDateTime sein (aktuell: '$($env:INTUNE_FILTER_FIELD)')"
}

Connect-Graph

$select = '$select=id,deviceName,lastSyncDateTime,wiFiMacAddress,ethernetMacAddress'
if ($firstRun) {
    info "Login erfolgreich. Start Export (Erster Lauf - alle Geraete)"
    $uri = (
        'https://graph.microsoft.com/v1.0/deviceManagement/managedDevices' +
        "?`$orderby=$([uri]::EscapeDataString('enrolledDateTime desc'))" +
        "&$select"
    )
} else {
    $sinceUtc = (Get-Date).ToUniversalTime().AddHours(-$hoursValue).ToString('yyyy-MM-ddTHH:mm:ssZ')
    $filter   = "$filterField ge $sinceUtc"
    info "Login erfolgreich. Start Export: HOURS=$hoursValue, Filter=$filterField"
    $uri = (
        'https://graph.microsoft.com/v1.0/deviceManagement/managedDevices' +
        "?`$filter=$([uri]::EscapeDataString($filter))" +
        "&`$orderby=$([uri]::EscapeDataString("$filterField desc"))" +
        "&$select"
    )
}

# Alle Seiten lesen (Graph liefert grosse Ergebnisse paginiert ueber @odata.nextLink).
$devices = Get-GraphCollection -Uri $uri
info "Geraete aus Graph gelesen: $(@($devices).Count)"

# Einheitliche Pruefung auf "fehlt": leer, 'None' oder 'null' gelten als fehlend.
function Get-CleanValue([object]$v) {
    if ($null -eq $v) { return '' }
    $s = ([string]$v).Trim() -replace "`r|`n", ''
    if ($s -eq 'None' -or $s -eq 'null') { return '' }
    return $s
}

function ConvertTo-CsvField([string]$v) {
    $v = Get-CleanValue $v
    if (-not $v) { return '' }
    # Feld in Anführungszeichen wenn es Kommas oder Anführungszeichen enthält
    if ($v -match '[,"]') {
        return '"' + $v.Replace('"', '""') + '"'
    }
    return $v
}

function Get-EthernetMacFromDetail {
    param([string]$DeviceId)

    if ([string]::IsNullOrWhiteSpace($DeviceId)) { return '' }

    # Invoke-GraphGet wiederholt Drosselung (429/503/504) bereits selbst.
    # 404 = Geraet inzwischen geloescht → ohne Ethernet-MAC weiter. Jeder andere
    # Fehler wird gezaehlt; der Export bricht danach ab, statt das Geraet still
    # nur mit WLAN-MAC hochzuladen (die Ethernet-MAC waere sonst evtl. nie mehr dran).
    try {
        $detailUri = "https://graph.microsoft.com/v1.0/deviceManagement/managedDevices('$([uri]::EscapeDataString($DeviceId))')?`$select=ethernetMacAddress"
        $detail = Invoke-GraphGet -Uri $detailUri
        return Get-CleanValue $detail.ethernetMacAddress
    } catch {
        if ($_.Exception.Data['StatusCode'] -eq 404) {
            warn "Ethernet-Detail fuer Geraet ${DeviceId}: Geraet nicht mehr vorhanden (404)."
            return ''
        }
        $script:enrichErrors++
        err "Ethernet-Detail fuer Geraet $DeviceId nicht abrufbar: $($_.Exception.Message)"
        return ''
    }
}

$header = 'Device name,Last check-in,Wi-Fi MAC,EthernetMAC,Device ID'
$rows = [System.Collections.ArrayList]::new()
$missingWifiCount = 0
$missingEthCount = 0
$missingBothCount = 0
$missingMacReportEnabled = ($env:INTUNE_MISSING_MAC_REPORT -eq 'true')
$missingMacReportRows = [System.Collections.ArrayList]::new()
$enrichEthernetEnabled = ($env:INTUNE_ENRICH_ETHERNET_FROM_DETAIL -eq 'true')
$enrichTried = 0
$enrichFilled = 0
$enrichErrors = 0

foreach ($d in $devices) {
    $nameRaw = Get-CleanValue $d.deviceName
    $deviceId = Get-CleanValue $d.id
    $checkinRaw = Get-CleanValue $d.lastSyncDateTime
    $wifiRaw = Get-CleanValue $d.wiFiMacAddress
    $ethRaw = Get-CleanValue $d.ethernetMacAddress

    if (($enrichEthernetEnabled) -and (-not $ethRaw) -and (($enrichEthernetMax -eq 0) -or ($enrichTried -lt $enrichEthernetMax))) {
        $enrichTried++
        $ethFromDetail = Get-EthernetMacFromDetail -DeviceId $deviceId
        if ($ethFromDetail) {
            $ethRaw = $ethFromDetail
            $enrichFilled++
        }
    }

    $name    = ConvertTo-CsvField $nameRaw
    $checkin = ConvertTo-CsvField $checkinRaw
    $wifi    = ConvertTo-CsvField $wifiRaw
    $eth     = ConvertTo-CsvField $ethRaw
    $idField = ConvertTo-CsvField $deviceId
    [void]$rows.Add("$name,$checkin,$wifi,$eth,$idField")

    $wifiMissing = -not $wifiRaw
    $ethMissing = -not $ethRaw

    if ($wifiMissing) { $missingWifiCount++ }
    if ($ethMissing) { $missingEthCount++ }
    if ($wifiMissing -and $ethMissing) { $missingBothCount++ }

    if ($missingMacReportEnabled -and ($wifiMissing -or $ethMissing)) {
        $reason = if ($wifiMissing -and $ethMissing) { 'missing_both' } elseif ($ethMissing) { 'missing_ethernet' } else { 'missing_wifi' }
        [void]$missingMacReportRows.Add([PSCustomObject]@{
            DeviceName = ConvertTo-SpreadsheetText $nameRaw
            LastCheckIn = ConvertTo-SpreadsheetText $checkinRaw
            WifiMac = ConvertTo-SpreadsheetText $wifiRaw
            EthernetMac = ConvertTo-SpreadsheetText $ethRaw
            MissingReason = $reason
        })
    }
}

if (@($devices).Count -gt 0) {
    $deviceTotal = @($devices).Count
    $pctWifiMissing = [math]::Round(($missingWifiCount / [double]$deviceTotal) * 100, 1)
    $pctEthMissing = [math]::Round(($missingEthCount / [double]$deviceTotal) * 100, 1)
    $pctBothMissing = [math]::Round(($missingBothCount / [double]$deviceTotal) * 100, 1)
    info "MAC-Diagnose: Wi-Fi leer=$missingWifiCount/$deviceTotal ($pctWifiMissing%), Ethernet leer=$missingEthCount/$deviceTotal ($pctEthMissing%), beide leer=$missingBothCount/$deviceTotal ($pctBothMissing%)"
    if ($enrichEthernetEnabled) {
        $maxText = if ($enrichEthernetMax -eq 0) { 'unbegrenzt' } else { [string]$enrichEthernetMax }
        info "Ethernet-Enrichment: versucht=$enrichTried, erfolgreich nachgezogen=$enrichFilled, Fehler=$enrichErrors, max=$maxText"
    }
} else {
    info 'MAC-Diagnose: Keine Geraete aus Graph erhalten.'
}

if ($enrichErrors -gt 0) {
    fail "Ethernet-Detail fuer $enrichErrors Geraet(e) nicht abrufbar. Export abgebrochen, damit diese Geraete nicht ohne Ethernet-MAC hochgeladen werden; vorhandene CSV bleibt unveraendert."
}

if ($missingMacReportEnabled) {
    $reportPath = Join-Path $scriptDir 'intune_missing_macs.csv'
    $missingMacReportRows | Export-Csv -LiteralPath $reportPath -NoTypeInformation -Encoding UTF8
    info "Missing-MAC-Report geschrieben: $reportPath (Zeilen=$($missingMacReportRows.Count))"
}

# Vollexport ersetzt die Datei. Inkrementell wird mit einer noch vorhandenen CSV
# (z.B. nach fehlgeschlagenem Upload) zusammengefuehrt, damit diese Geraete erneut
# versucht werden. Schluessel ist die Graph-Geraete-ID (aeltere Zeilen ohne ID:
# Geraetename + MACs). Eine frische Zeile ersetzt die alte Zeile desselben Geraets,
# auch wenn sich dessen MAC geaendert hat; innerhalb des frischen Abrufs gewinnt
# der erste (neueste) Eintrag.
function Get-RowKey([string]$line) {
    $f = @($line | ConvertFrom-Csv -Header 'n','c','w','e','i')
    if ($f.Count -eq 0) { return $line }
    if (-not [string]::IsNullOrWhiteSpace($f[0].i)) { return "id|$($f[0].i)" }
    return "nm|$($f[0].n)|$($f[0].w)|$($f[0].e)"
}

# Lesen, Zusammenfuehren und Ersetzen der CSV unter derselben Sperre wie der
# Upload, damit ueberlappende Laeufe sich nicht gegenseitig Zeilen verwerfen.
$csvLock = Enter-FileLock -Path "$outputFile.lock"
$tmpFile = "$outputFile.$([guid]::NewGuid().ToString('N')).tmp"
try {
    $existingRows = @()
    if (-not $firstRun -and (Test-Path -LiteralPath $outputFile -PathType Leaf) -and (Get-Item -LiteralPath $outputFile).Length -gt 0) {
        $existingRows = @(Get-Content -LiteralPath $outputFile -Encoding UTF8 | Select-Object -Skip 1 | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    }

    $merged = [ordered]@{}
    foreach ($line in $rows) {
        $k = Get-RowKey $line
        if (-not $merged.Contains($k)) { $merged[$k] = $line }
    }
    $keptCount = 0
    foreach ($line in $existingRows) {
        $k = Get-RowKey $line
        if (-not $merged.Contains($k)) { $merged[$k] = $line; $keptCount++ }
    }

    Set-Content -LiteralPath $tmpFile -Value (@($header) + @($merged.Values)) -Encoding UTF8
    Move-Item -LiteralPath $tmpFile -Destination $outputFile -Force
} finally {
    if (Test-Path -LiteralPath $tmpFile) { Remove-Item -LiteralPath $tmpFile -Force -ErrorAction SilentlyContinue }
    $csvLock.Dispose()
}
if ($existingRows.Count -gt 0) {
    info "Export zusammengefuehrt: $(@($rows).Count) neue Zeilen, $keptCount aus vorhandener CSV uebernommen, gesamt $($merged.Count) -> $outputFile"
} else {
    info "Export erstellt: $(@($rows).Count) Zeilen -> $outputFile"
}

$timer.Stop()
info "Laufzeit gesamt: $([math]::Round($timer.Elapsed.TotalSeconds, 1))s"
