# common.ps1 – Gemeinsame Hilfsfunktionen (dot-source in allen PS-Skripten)
#
# Logger-Zustand liegt im Skript-Scope des aufrufenden Skripts (nicht global),
# damit Kind-Skripte, die run_all.ps1 im selben Prozess startet, den Logger von
# run_all.ps1 nicht ueberschreiben.

$script:_LogFile       = $null
$script:_LogScriptName = ''

function Initialize-Logger {
    param([string]$LogDir, [string]$Name)
    $script:_LogScriptName = $Name
    New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
    $script:_LogFile = Join-Path $LogDir "$Name.log"
}

function Write-Log {
    param([string]$Level, [string]$Message)
    $name = if ($script:_LogScriptName) { $script:_LogScriptName } else { 'script' }
    $ts   = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $line = "$ts [$name] [$Level] $Message"
    Write-Host $line
    if ($script:_LogFile) {
        # Best effort: ein Schreibfehler im Log (z.B. volle Platte) darf den
        # eigentlichen Fehler, der gerade gemeldet wird, nicht ersetzen.
        try {
            Add-Content -LiteralPath $script:_LogFile -Value $line -Encoding UTF8 -ErrorAction Stop
        } catch {
            Write-Warning "Log-Datei nicht beschreibbar ($($script:_LogFile)): $($_.Exception.Message)"
        }
    }
}

function info { param([string]$msg) Write-Log 'INFO'  $msg }
function warn { param([string]$msg) Write-Log 'WARN'  $msg }
function err  { param([string]$msg) Write-Log 'ERROR' $msg }

# Wirft einen abbrechenden Fehler statt 'exit 1'. So landet ein Fehler in einem
# Kind-Skript im catch von run_all.ps1; bei Einzelaufruf per 'pwsh -File' endet
# das Skript trotzdem mit Exit-Code 1.
function fail { param([string]$msg) err $msg; throw $msg }

# Schluessel, die nur die Skripte selbst setzen. Eine Konfigurationsdatei darf
# sie nicht ueberschreiben (sonst z.B. OUTPUT_FILE unter run_all.ps1 aktiv).
$script:ReservedConfigKeys = @('CONFIG_FILE', 'PIPELINE_RUN_ALL')

# Als "Standardwert" dokumentierte Einstellungen: ein bereits gesetzter Wert aus
# der Umgebung hat Vorrang vor der Datei.
$script:EnvOverridableKeys = @('FIRST_RUN', 'HOURS_DEFAULT')

# Liest KEY=value bzw. KEY="value" (Leerzeilen und #-Kommentare erlaubt).
# Jede andere Zeile bricht mit Zeilennummer ab, ohne den Wert auszugeben, damit
# ein Tippfehler nicht stillschweigend einen alten Wert aktiv laesst.
function Read-ConfigFile {
    param([Parameter(Mandatory = $true)][string]$Path)

    $values = [ordered]@{}
    $lineNo = 0
    foreach ($line in @(Get-Content -LiteralPath $Path -Encoding UTF8 -ErrorAction Stop)) {
        $lineNo++
        if ($line -match '^\s*(#.*)?$') { continue }
        if ($line -match '^\s*([A-Za-z_]\w*)\s*=\s*"([^"]*)"\s*$') {
            $key = $Matches[1]; $value = $Matches[2]
        } elseif ($line -match '^\s*([A-Za-z_]\w*)\s*=\s*([^"\s](?:[^"]*[^"\s])?)?\s*$') {
            $key = $Matches[1]; $value = [string]$Matches[2]
        } else {
            $keyHint = if ($line -match '^\s*([A-Za-z_]\w*)\s*=') { " (Schluessel $($Matches[1]))" } else { '' }
            throw "Ungueltige Zeile $lineNo in ${Path}${keyHint}: erwartet KEY=wert oder KEY=""wert""."
        }
        if ($key -in $script:ReservedConfigKeys) {
            throw "Zeile $lineNo in ${Path}: $key darf nicht in der Konfigurationsdatei stehen."
        }
        $values[$key] = $value
    }
    return $values
}

function Import-Config {
    param([string]$Path = './pipeline_settings.env')

    if ([string]::IsNullOrWhiteSpace($Path)) {
        $Path = './pipeline_settings.env'
    }

    $Path = $Path.Trim()

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        Write-Host "FEHLER: Konfiguration fehlt: $Path"
        Write-Host 'Bitte zuerst pipeline_settings.env anlegen.'
        throw "Konfiguration fehlt: $Path"
    }
    $values = Read-ConfigFile -Path $Path
    foreach ($key in $values.Keys) {
        if ($key -in $script:EnvOverridableKeys) {
            $current = Get-Item -Path "env:$key" -ErrorAction SilentlyContinue
            if ($current -and -not [string]::IsNullOrEmpty($current.Value)) { continue }
        }
        Set-Item -Path "env:$key" -Value $values[$key]
    }
}

# Sichert alle Umgebungsvariablen des Prozesses bzw. stellt sie wieder her.
# run_all.ps1 nutzt das, damit Zugangsdaten und Einstellungen nach dem Lauf
# nicht in der aufrufenden PowerShell-Sitzung zurueckbleiben.
function Save-EnvSnapshot {
    $snap = @{}
    foreach ($e in Get-ChildItem -Path env:) { $snap[$e.Name] = $e.Value }
    return $snap
}

function Restore-EnvSnapshot {
    param([Parameter(Mandatory = $true)][hashtable]$Snapshot)
    foreach ($e in @(Get-ChildItem -Path env:)) {
        if (-not $Snapshot.ContainsKey($e.Name)) {
            Remove-Item -LiteralPath "env:$($e.Name)" -ErrorAction SilentlyContinue
        }
    }
    foreach ($name in $Snapshot.Keys) {
        $current = Get-Item -LiteralPath "env:$name" -ErrorAction SilentlyContinue
        if (-not $current -or $current.Value -cne $Snapshot[$name]) {
            Set-Item -LiteralPath "env:$name" -Value $Snapshot[$name]
        }
    }
}

# Liest eine ganzzahlige Einstellung. Leer, keine Zahl, ausserhalb von
# Min..Max (auch Int32-Ueberlauf) → Standardwert (mit Warnung).
function Get-IntEnv {
    param([string]$Name, [int]$Default, [int]$Min = 1, [int]$Max = [int]::MaxValue)
    $raw = [string](Get-Item -Path "env:$Name" -ErrorAction SilentlyContinue).Value
    if ([string]::IsNullOrWhiteSpace($raw)) { return $Default }
    $value = 0
    if ($raw.Trim() -match '^\d+$' -and [int]::TryParse($raw.Trim(), [ref]$value) -and $value -ge $Min -and $value -le $Max) {
        return $value
    }
    warn "$Name ungueltig ('$raw', erlaubt $Min-$Max) -> Standardwert $Default"
    return $Default
}

# Exklusive Sperre ueber eine Lock-Datei (z.B. "<csv>.lock"). Export und Upload
# halten dieselbe Sperre, damit sich ueberlappende Laeufe nicht gegenseitig die
# CSV ersetzen oder loeschen. Rueckgabe mit .Dispose() freigeben.
function Enter-FileLock {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [int]$TimeoutSec = 600
    )
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ($true) {
        try {
            return [System.IO.FileStream]::new($full, [System.IO.FileMode]::OpenOrCreate,
                [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        } catch [System.IO.IOException] {
            if ((Get-Date) -ge $deadline) {
                throw "Sperre $full ist seit $TimeoutSec s belegt (laeuft noch ein anderer Export/Upload?)."
            }
            Start-Sleep -Seconds 2
        }
    }
}

function Assert-Env {
    param([string]$Name)
    $item = Get-Item -Path "env:$Name" -ErrorAction SilentlyContinue
    if (-not $item -or [string]::IsNullOrEmpty($item.Value)) {
        fail "$Name ist leer (in pipeline_settings.env setzen)"
    }
}

# Schuetzt Felder in Berichten, die Menschen in Excel oeffnen, vor
# Formel-Auswertung (=, +, -, @, Tab, CR am Anfang).
function ConvertTo-SpreadsheetText {
    param([string]$Value)
    if ($null -eq $Value) { return '' }
    if ($Value -match "^[=+\-@`t`r]") { return "'" + $Value }
    return $Value
}

# ── Microsoft Graph ──────────────────────────────────────────────────────────
# Token wird im Prozess per Client-Credentials geholt. Das Client-Secret steht
# so in keiner Befehlszeile (kein 'az login -p'), es gibt keinen cmd.exe-Umweg
# und kein Azure-CLI-Profil wird veraendert.

$script:_GraphToken        = $null
$script:_GraphTokenExpires = [datetime]::MinValue

function Connect-Graph {
    $tenant = [uri]::EscapeDataString($env:AZURE_TENANT_ID)
    $body = @{
        client_id     = $env:AZURE_CLIENT_ID
        client_secret = $env:AZURE_CLIENT_SECRET
        scope         = 'https://graph.microsoft.com/.default'
        grant_type    = 'client_credentials'
    }
    try {
        $resp = Invoke-RestMethod -Method Post -Uri "https://login.microsoftonline.com/$tenant/oauth2/v2.0/token" `
            -Body $body -ContentType 'application/x-www-form-urlencoded' -TimeoutSec 60 -ErrorAction Stop
    } catch {
        $detail = if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $_.ErrorDetails.Message } else { $_.Exception.Message }
        throw "Azure-Anmeldung (Service Principal) fehlgeschlagen: $detail"
    }
    if ([string]::IsNullOrWhiteSpace($resp.access_token)) {
        throw 'Azure-Anmeldung lieferte kein Access-Token.'
    }
    $script:_GraphToken = $resp.access_token
    $lifetime = if ($resp.expires_in) { [int]$resp.expires_in } else { 3600 }
    $script:_GraphTokenExpires = (Get-Date).AddSeconds($lifetime - 300)
}

# GET gegen Graph. Wirft bei Fehlern (HTTP oder Transport), damit Aufrufer
# einzelne optionale Abfragen per try/catch abfangen koennen. Der HTTP-Status
# steht in Exception.Data['StatusCode'] (0 = keine HTTP-Antwort).
# Gedrosselte bzw. kurz nicht verfuegbare Antworten (429/503/504) werden bis zu
# $MaxRetries-mal wiederholt; Retry-After wird beachtet (max. 120 s je Pause).
function Invoke-GraphGet {
    param(
        [Parameter(Mandatory = $true)][string]$Uri,
        [int]$MaxRetries = 5
    )

    $attempt = 0
    while ($true) {
        if (-not $script:_GraphToken -or (Get-Date) -ge $script:_GraphTokenExpires) { Connect-Graph }
        try {
            return Invoke-RestMethod -Method Get -Uri $Uri -Headers @{ Authorization = "Bearer $($script:_GraphToken)" } `
                -TimeoutSec 120 -ErrorAction Stop
        } catch {
            $status = 0
            $retryAfter = $null
            $resp = $_.Exception.Response
            if ($resp) {
                try { $status = [int]$resp.StatusCode } catch { $status = 0 }
                try {
                    if ($resp.Headers.RetryAfter -and $resp.Headers.RetryAfter.Delta) {
                        $retryAfter = [int][math]::Ceiling($resp.Headers.RetryAfter.Delta.TotalSeconds)
                    }
                } catch { $retryAfter = $null }
            }
            if ($status -in 429, 503, 504 -and $attempt -lt $MaxRetries) {
                $attempt++
                $wait = if ($null -ne $retryAfter) { $retryAfter } else { [int][math]::Pow(2, $attempt) }
                $wait = [math]::Min([math]::Max($wait, 1), 120)
                Write-Warning "Graph HTTP $status, Wiederholung $attempt/$MaxRetries in $wait s"
                Start-Sleep -Seconds $wait
                continue
            }
            $detail = if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $_.ErrorDetails.Message } else { $_.Exception.Message }
            $ex = [System.Exception]::new("Graph-Abfrage fehlgeschlagen ($Uri, HTTP $status): $detail")
            $ex.Data['StatusCode'] = $status
            throw $ex
        }
    }
}

# Liest alle Seiten einer Graph-Liste und folgt dabei @odata.nextLink genau so,
# wie Graph ihn liefert. Mit -MaxItems > 0 wird nach so vielen Eintraegen gestoppt.
function Get-GraphCollection {
    param(
        [Parameter(Mandatory = $true)][string]$Uri,
        [int]$MaxItems = 0
    )

    $items = [System.Collections.ArrayList]::new()
    $next = $Uri
    while ($next) {
        $page = Invoke-GraphGet -Uri $next
        foreach ($v in @($page.value)) {
            if ($null -eq $v) { continue }
            [void]$items.Add($v)
            if ($MaxItems -gt 0 -and $items.Count -ge $MaxItems) { return , $items.ToArray() }
        }
        $next = $page.'@odata.nextLink'
    }
    return , $items.ToArray()
}
