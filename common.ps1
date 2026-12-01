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
        Add-Content -LiteralPath $script:_LogFile -Value $line -Encoding UTF8
    }
}

function info { param([string]$msg) Write-Log 'INFO'  $msg }
function warn { param([string]$msg) Write-Log 'WARN'  $msg }
function err  { param([string]$msg) Write-Log 'ERROR' $msg }

# Wirft einen abbrechenden Fehler statt 'exit 1'. So landet ein Fehler in einem
# Kind-Skript im catch von run_all.ps1; bei Einzelaufruf per 'pwsh -File' endet
# das Skript trotzdem mit Exit-Code 1.
function fail { param([string]$msg) err $msg; throw $msg }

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
    Get-Content -LiteralPath $Path | ForEach-Object {
        if ($_ -match '^\s*([A-Za-z_]\w*)\s*=\s*"?([^"]*)"?\s*$') {
            Set-Item -Path "env:$($Matches[1])" -Value $Matches[2]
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
# einzelne optionale Abfragen per try/catch abfangen koennen.
function Invoke-GraphGet {
    param([Parameter(Mandatory = $true)][string]$Uri)

    if (-not $script:_GraphToken -or (Get-Date) -ge $script:_GraphTokenExpires) { Connect-Graph }
    try {
        return Invoke-RestMethod -Method Get -Uri $Uri -Headers @{ Authorization = "Bearer $($script:_GraphToken)" } `
            -TimeoutSec 120 -ErrorAction Stop
    } catch {
        $detail = if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $_.ErrorDetails.Message } else { $_.Exception.Message }
        throw "Graph-Abfrage fehlgeschlagen ($Uri): $detail"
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
