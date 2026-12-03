#Requires -Version 7.1
$ErrorActionPreference = 'Stop'  # Bei jedem Fehler sofort abbrechen, statt weiterzumachen

# Ermittle den Ordner, in dem dieses Skript liegt, und wechsle dorthin.
# So funktionieren alle relativen Pfade (z.B. .\logs) unabhängig davon, von wo das Skript gestartet wird.
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Definition
Set-Location $scriptDir

# Lade gemeinsame Hilfsfunktionen (info, warn, err, fail, Import-Config, ...)
. "$scriptDir\common.ps1"

# Lade die Konfigurationsdatei. Wenn die Umgebungsvariable CONFIG_FILE gesetzt ist,
# wird diese verwendet – sonst die Standard-Datei pipeline_settings.env.
$configFile = if ($env:CONFIG_FILE) { $env:CONFIG_FILE } else { Join-Path $scriptDir 'pipeline_settings.env' }
Import-Config $configFile

# Prüfe, ob alle Pflicht-Variablen aus der Konfiguration gesetzt sind.
# Wenn eine fehlt, bricht das Skript mit einer Fehlermeldung ab.
Assert-Env 'LOG_DIR'
Assert-Env 'MACMON_BASE'
Assert-Env 'MACMON_USER'
Assert-Env 'MACMON_PASSWORD'
Assert-Env 'INTUNE_CSV_PATH'
Assert-Env 'FAILED_DIR'

# Logdatei initialisieren (wird unter LOG_DIR als macmon_upload.log gespeichert)
Initialize-Logger $env:LOG_DIR 'macmon_upload'

# Stoppuhr starten, um am Ende die Gesamtlaufzeit anzuzeigen
$timer = [System.Diagnostics.Stopwatch]::StartNew()

# Dieselbe Sperre wie der Export: waehrend dieser Upload die CSV liest, abgleicht
# und am Ende loescht bzw. sichert, kann kein anderer Lauf sie ersetzen.
$csvLock = Enter-FileLock -Path "$($env:INTUNE_CSV_PATH).lock"
try {
    # ── CSV-Datei prüfen ──────────────────────────────────────────────────────────
    # Die CSV wurde vorher von intunes_download.ps1 erstellt.
    # Wenn sie nicht existiert, macht ein Upload keinen Sinn.
    # INTUNE_CSV_PATH ist ein einzelner Dateiname, kein Muster: daher immer -LiteralPath.
    $csvPath = $env:INTUNE_CSV_PATH
    if (-not (Test-Path -LiteralPath $csvPath -PathType Leaf)) {
        fail "Datei nicht gefunden: $csvPath. Bitte zuerst .\intunes_download.ps1 oder .\run_all.ps1 ausfuehren."
    }

    # Erste Zeile der CSV lesen und prüfen ob der Header wie erwartet aussieht.
    # Dadurch erkennen wir frühzeitig, wenn Intune das Format geändert hat.
    $firstLine = Get-Content -LiteralPath $csvPath -TotalCount 1 -Encoding UTF8
    if ($null -eq $firstLine -or [string]::IsNullOrWhiteSpace([string]$firstLine)) {
        fail "CSV ist leer (kein Header): $csvPath. Bitte den Intune-Export erneut ausfuehren."
    }
    $firstLine = ([string]$firstLine).TrimEnd("`r")
    $validHeaders = @(
        'Device name,Last check-in,Wi-Fi MAC,EthernetMAC,Device ID',
        'Device name,Last check-in,Wi-Fi MAC,EthernetMAC',
        'Device name,Last check-in,Wi-Fi MAC,EthernetMac'
    )
    if ($firstLine -notin $validHeaders) { fail "Unerwarteter CSV-Header: $firstLine" }
    info "CSV-Header validiert."

    # ── MACMON_BASE prüfen ────────────────────────────────────────────────────────
    # Basic-Auth-Zugangsdaten duerfen nur per HTTPS an eine absolute URL gehen.
    # Query/Fragment sind verboten: die MAC wird an den Pfad angehaengt und wuerde
    # sonst im Query-Wert oder Fragment landen (GET traefe dann die Liste).
    $baseUri = $null
    if (-not [System.Uri]::TryCreate($env:MACMON_BASE.Trim(), [System.UriKind]::Absolute, [ref]$baseUri) -or $baseUri.Scheme -ne 'https') {
        fail "MACMON_BASE muss eine absolute https://-URL sein (aktuell: '$($env:MACMON_BASE)')."
    }
    if ($baseUri.Query -or $baseUri.Fragment -or $env:MACMON_BASE.Contains('?') -or $env:MACMON_BASE.Contains('#')) {
        fail "MACMON_BASE darf keine Query (?) und kein Fragment (#) enthalten (aktuell: '$($env:MACMON_BASE)')."
    }

    # ── Authentifizierung vorbereiten ─────────────────────────────────────────────
    # macmon erwartet "Basic Auth": Benutzername:Passwort wird Base64-kodiert
    # und als Authorization-Header bei jedem Request mitgeschickt.
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("$($env:MACMON_USER):$($env:MACMON_PASSWORD)"))
    $authHeaders = @{ Authorization = "Basic $b64"; Accept = 'application/json' }

    # Timeout aus der Konfiguration lesen, Standardwert 20 Sekunden
    $httpTimeoutSeconds = Get-IntEnv -Name 'MACMON_TIMEOUT_SECONDS' -Default 20 -Min 1 -Max 3600

    # Zertifikatspruefung: standardmaessig AKTIVIERT (sicherer).
    # Nur mit MACMON_SKIP_CERT_CHECK=true wird -SkipCertificateCheck gesetzt.
    # Besser: die interne CA auf dem System als vertrauenswuerdig hinterlegen.
    $skipCert = ($env:MACMON_SKIP_CERT_CHECK -eq 'true')
    if ($skipCert) { warn "Zertifikatspruefung deaktiviert (MACMON_SKIP_CERT_CHECK=true). Zugangsdaten sind so nicht gegen einen falschen Server geschuetzt." }

    # ── Hilfsfunktion: HTTP-Request an macmon senden ──────────────────────────────
    # Kapselt GET und POST Requests. Gibt immer ein Objekt mit StatusCode und Body zurück,
    # auch wenn ein Fehler aufgetreten ist (kein unkontrollierter Absturz).
    # - HTTP-Fehler (4xx/5xx) kommen als echte Antwort zurück (SkipHttpErrorCheck).
    # - Weiterleitungen werden NICHT verfolgt (z.B. auf eine Anmeldeseite); ein 3xx
    #   wird vom Aufrufer als Fehler behandelt.
    # - Ohne HTTP-Antwort (DNS, TLS, Timeout, ...) ist StatusCode immer 0. Es wird
    #   nie ein Statuscode aus Fehlertexten geraten.
    # Die Funktion ist eigenstaendig (alle Werte als Parameter), damit sie auch in
    # ForEach-Object -Parallel verwendet werden kann.
    function Invoke-MacmonRequest {
        param(
            [Parameter(Mandatory = $true)][ValidateSet('GET','POST')][string]$Method,
            [Parameter(Mandatory = $true)][string]$Uri,
            [Parameter(Mandatory = $true)][hashtable]$Headers,
            [int]$TimeoutSec = 20,
            [bool]$SkipCert = $false,
            [string]$Body
        )

        $webParams = @{
            UseBasicParsing    = $true
            Method             = $Method
            Uri                = $Uri
            Headers            = $Headers
            TimeoutSec         = $TimeoutSec
            MaximumRedirection = 0
            SkipHttpErrorCheck = $true
            # Nicht abbrechen: bei einem 3xx liefert PowerShell die Antwort UND einen Fehler.
            ErrorAction        = 'SilentlyContinue'
            ErrorVariable      = 'reqErrors'
        }
        if ($Method -eq 'POST') { $webParams.Body = $Body; $webParams.ContentType = 'application/json; charset=utf-8' }
        if ($SkipCert) { $webParams.SkipCertificateCheck = $true }
        $reqErrors = $null
        $resp = $null
        try { $resp = Invoke-WebRequest @webParams } catch { $reqErrors = @($_) }

        # Es gab eine echte HTTP-Antwort (auch 3xx/4xx/5xx) → deren Status verwenden.
        if ($resp -and $resp.StatusCode) {
            return [PSCustomObject]@{ StatusCode = [int]$resp.StatusCode; Body = [string]$resp.Content; TransportCategory = '' }
        }

        # Keine HTTP-Antwort → Transportfehler, Status bleibt 0.
        $ex = if ($reqErrors -and $reqErrors[0].Exception) { $reqErrors[0].Exception } else { [System.Exception]::new('Keine Antwort erhalten') }
        $content = [string]$ex.Message
        $inner = $ex.InnerException
        $socketEx = if ($inner -is [System.Net.Sockets.SocketException]) { $inner }
                    elseif ($inner -and $inner.InnerException -is [System.Net.Sockets.SocketException]) { $inner.InnerException }
                    else { $null }

        # Transport-Fehler genauer klassifizieren (DNS, TLS, Timeout, Refused, Network)
        $transportCategory = 'Network'
        if ($ex -is [System.Threading.Tasks.TaskCanceledException] -or
            $ex -is [System.OperationCanceledException] -or
            $content -match 'Timeout|timed out|TaskCanceledException') {
            $transportCategory = 'Timeout'
        }
        elseif (($socketEx -and $socketEx.SocketErrorCode -in @('HostNotFound','NoData')) -or
                $content -match 'No such host|Name or service not known|resolve|DNS|getaddrinfo') {
            $transportCategory = 'DNS'
        }
        elseif (($socketEx -and $socketEx.SocketErrorCode -eq 'ConnectionRefused') -or
                $content -match 'Connection refused|actively refused|No connection could be made') {
            $transportCategory = 'Refused'
        }
        elseif ($inner -is [System.Security.Authentication.AuthenticationException] -or
                ($inner -and $inner.InnerException -is [System.Security.Authentication.AuthenticationException]) -or
                $content -match 'SSL|TLS|certificate|secure channel|trust relationship') {
            $transportCategory = 'TLS'
        }

        return [PSCustomObject]@{ StatusCode = 0; Body = $content; TransportCategory = $transportCategory }
    }

    # Funktionsdefinition als Text, damit die parallelen Runspaces dieselbe Logik nutzen.
    $macmonRequestDef = ${function:Invoke-MacmonRequest}.ToString()

    # ── Hilfsfunktion: MAC-Adresse normalisieren ──────────────────────────────────
    # Intune liefert MACs in verschiedenen Formaten (z.B. "AA:BB:CC:DD:EE:FF" oder "AABBCCDDEEFF").
    # macmon erwartet das Format "AA-BB-CC-DD-EE-FF".
    # Diese Funktion prüft das komplette Format, entfernt dann die Trennzeichen
    # und formatiert die MAC mit Bindestrichen.
    function Normalize-Mac {
        param([string]$InputText)
        if ([string]::IsNullOrWhiteSpace($InputText)) { return '' }
        $trimmed = $InputText.Trim()
        # Nur bekannte Formate akzeptieren, damit aus kaputten Eingaben (z.B. mit einem
        # stray 'G') keine andere, gueltig aussehende MAC entsteht:
        # AABBCCDDEEFF, AA:BB:CC:DD:EE:FF, AA-BB-CC-DD-EE-FF, AABB.CCDD.EEFF
        if ($trimmed -notmatch '^(?:[0-9A-Fa-f]{12}|[0-9A-Fa-f]{2}(?::[0-9A-Fa-f]{2}){5}|[0-9A-Fa-f]{2}(?:-[0-9A-Fa-f]{2}){5}|[0-9A-Fa-f]{4}(?:\.[0-9A-Fa-f]{4}){2})$') {
            return ''  # Ungültige MAC → leer zurückgeben
        }
        $clean = ($trimmed -replace '[^0-9a-fA-F]', '').ToUpper()
        return $clean -replace '^(.{2})(.{2})(.{2})(.{2})(.{2})(.{2})$', '$1-$2-$3-$4-$5-$6'
    }

    # ── CSV einlesen und MAC-Adressen sammeln ─────────────────────────────────────
    # Alle Zeilen der CSV werden durchlaufen. Pro Gerät gibt es bis zu zwei MACs:
    # eine für WLAN und eine für Ethernet. Doppelte MACs werden übersprungen.
    $csvData = Import-Csv -LiteralPath $csvPath -Encoding UTF8
    info "Import gestartet. Quelle: $csvPath"

    $macList    = [System.Collections.ArrayList]::new()
    $uniqueMacs = New-Object System.Collections.Generic.HashSet[string]  # Verhindert Duplikate

    foreach ($row in $csvData) {
        $deviceName = [string]$row.'Device name'
        if ([string]::IsNullOrWhiteSpace($deviceName)) { continue }  # Leere Zeilen überspringen

        $wifiMac = Normalize-Mac ([string]$row.'Wi-Fi MAC')

        # Intune exportiert den Ethernet-Spaltenname manchmal unterschiedlich (MAC vs. Mac)
        $ethProp = $row.PSObject.Properties['EthernetMAC']
        $ethMac  = if ($ethProp) { Normalize-Mac ([string]$row.'EthernetMAC') } else { Normalize-Mac ([string]$row.'EthernetMac') }

        # Nur gültige, noch nicht gesehene MACs zur Liste hinzufügen
        if (-not [string]::IsNullOrWhiteSpace($wifiMac)) {
            if ($uniqueMacs.Add($wifiMac)) {
                [void]$macList.Add([PSCustomObject]@{ Mac = $wifiMac; DeviceName = $deviceName; MacType = 'Wi-Fi' })
            }
        }
        if (-not [string]::IsNullOrWhiteSpace($ethMac)) {
            if ($uniqueMacs.Add($ethMac)) {
                [void]$macList.Add([PSCustomObject]@{ Mac = $ethMac; DeviceName = $deviceName; MacType = 'Ethernet' })
            }
        }
    }

    $deviceCount  = ($csvData | Where-Object { -not [string]::IsNullOrWhiteSpace($_.'Device name') }).Count
    $totalMacs    = $macList.Count
    $skippedCount = ($deviceCount * 2) - $totalMacs  # Geräte * 2 mögliche MACs minus tatsächlich gefundene
    $keepCsv      = ($env:KEEP_INTUNE_CSV -eq 'true')

    info "Gesammelt: $totalMacs MAC-Adressen von $deviceCount Geraeten (uebersprungen: $skippedCount ohne gueltige MAC)"

    # Wenn keine MACs gefunden wurden, gibt es nichts zu tun
    if ($totalMacs -eq 0) {
        info "Keine pruefbaren MAC-Adressen gefunden -> ueberspringe API-Login und Upload."
        if ($keepCsv) {
            info "CSV beibehalten (KEEP_INTUNE_CSV=true): $csvPath"
        } else {
            Remove-Item -LiteralPath $csvPath -Force
            info "CSV geloescht: $csvPath"
        }
        $timer.Stop()
        info "Laufzeit gesamt: $([math]::Round($timer.Elapsed.TotalSeconds, 1))s"
        return
    }

    # ── Optionaler Login-Check ────────────────────────────────────────────────────
    # Bevor wir hunderte parallele Requests starten, einmal prüfen ob die API
    # überhaupt erreichbar und das Passwort korrekt ist. Spart Zeit bei Problemen.
    $performLoginCheck = ($env:MACMON_LOGIN_CHECK -eq 'true')
    if ($performLoginCheck) {
        info "Pruefe API-Login bei macmon..."
        $login = Invoke-MacmonRequest -Method GET -Uri $baseUri.AbsoluteUri -Headers $authHeaders -TimeoutSec $httpTimeoutSeconds -SkipCert $skipCert
        if ($login.StatusCode -in 401, 403) { fail "Authentifizierung bei macmon fehlgeschlagen (HTTP $($login.StatusCode))." }
        if ($login.StatusCode -ge 300 -and $login.StatusCode -lt 400) { fail "MacMon API leitet weiter (HTTP $($login.StatusCode)). MACMON_BASE pruefen; Weiterleitungen werden nicht verfolgt." }
        if ($login.StatusCode -eq 0 -or $login.StatusCode -ge 500) {
            $categoryHint = if ($login.TransportCategory) { " [$($login.TransportCategory)]" } else { '' }
            fail "MacMon API derzeit nicht gesund (HTTP $($login.StatusCode))$categoryHint. Lauf wird vor Parallelphase abgebrochen. Details: $($login.Body)"
        }
        if ($login.StatusCode -ge 200 -and $login.StatusCode -lt 300) {
            # Ein 2xx allein reicht nicht (z.B. Anmeldeseite eines Proxys mit HTTP 200):
            # die macmon-API antwortet mit JSON.
            $loginJsonOk = $false
            try { $null = $login.Body | ConvertFrom-Json -ErrorAction Stop; $loginJsonOk = -not [string]::IsNullOrWhiteSpace($login.Body) } catch { $loginJsonOk = $false }
            if (-not $loginJsonOk) { fail "MacMon antwortet mit HTTP $($login.StatusCode), aber nicht mit JSON (Anmeldeseite/Proxy?). MACMON_BASE pruefen." }
            info "API-Login erfolgreich (HTTP $($login.StatusCode))."
        }
        else { warn "API erreichbar, Login aber nicht bestaetigt (HTTP $($login.StatusCode)). MACMON_BASE pruefen." }
    } else {
        info "Login-Precheck deaktiviert (MACMON_LOGIN_CHECK != true) -> starte direkt mit MAC-Pruefung."
    }

    # ── Parallel: alle MACs prüfen ────────────────────────────────────────────────
    # Für jede MAC-Adresse fragen wir bei macmon: "Kennst du diesen Endpunkt schon?"
    # Das passiert gleichzeitig (parallel) für bis zu $parallelLimit MACs auf einmal,
    # was die Gesamtdauer drastisch verkürzt (statt nacheinander = Anzahl × Wartezeit).
    #
    # PS7-Feature: ForEach-Object -Parallel ersetzt den komplexen Runspace-Pool-Code aus PS5.
    # Variablen aus dem äußeren Scope werden mit "$using:Variablenname" übergeben.
    $parallelLimit  = Get-IntEnv -Name 'MACMON_PARALLEL' -Default 20 -Min 1 -Max 200
    info "Starte parallele Verarbeitung mit max $parallelLimit gleichzeitigen Requests..."

    $macmonBase     = $baseUri.AbsoluteUri.TrimEnd('/')
    $timeoutSeconds = $httpTimeoutSeconds

    $checkResults = $macList | ForEach-Object -Parallel {
        ${function:Invoke-MacmonRequest} = $using:macmonRequestDef
        $entry = $_
        $uri   = "$using:macmonBase/$($entry.Mac)"  # z.B. https://macmon/api/v1.1/endpoints/AA-BB-CC-DD-EE-FF

        $r = Invoke-MacmonRequest -Method GET -Uri $uri -Headers $using:authHeaders -TimeoutSec $using:timeoutSeconds -SkipCert $using:skipCert

        # HTTP 200 zaehlt nur als "vorhanden", wenn die Antwort ein JSON-Endpunkt
        # fuer genau diese MAC ist (eine Proxy-Anmeldeseite mit 200 waere sonst
        # fuer jede MAC "vorhanden" und die CSV wuerde geloescht).
        # "Unbekannt" → anlegen: echte HTTP-404-Antwort, oder 4xx (ohne 401/403/
        # 407/429) mit macmon-Fehlercode genau 1010 im JSON. Alles andere (auch
        # Weiterleitungen, 5xx und Transportfehler mit Status 0) → Fehler.
        $json = $null
        if ($r.Body) { try { $json = $r.Body | ConvertFrom-Json -ErrorAction Stop } catch { $json = $null } }
        $action = 'error'
        if ($r.StatusCode -eq 200) {
            $want = $entry.Mac -replace '-', ''
            $found = $null
            if ($json -is [System.Management.Automation.PSCustomObject]) {
                foreach ($candidate in @($json.mac, $json.data.mac, $json.result.mac)) {
                    if ($candidate) { $found = [string]$candidate; break }
                }
            }
            if ($found) {
                if ((($found -replace '[^0-9A-Fa-f]', '').ToUpper()) -eq $want) { $action = 'exists' }
            } elseif ($json -and ((($r.Body -replace '[^0-9A-Fa-f]', '').ToUpper()).Contains($want))) {
                $action = 'exists'
            }
        }
        elseif ($r.StatusCode -eq 404) { $action = 'create' }
        elseif ($r.StatusCode -ge 400 -and $r.StatusCode -lt 500 -and $r.StatusCode -notin 401, 403, 407, 429 -and
                $json -is [System.Management.Automation.PSCustomObject] -and
                ($json.code -is [int] -or $json.code -is [long]) -and $json.code -eq 1010) { $action = 'create' }
        [PSCustomObject]@{ MacEntry = $entry; StatusCode = $r.StatusCode; Body = $r.Body; Action = $action; TransportCategory = $r.TransportCategory }
    } -ThrottleLimit $parallelLimit

    # ── Ergebnisse der Prüfung auswerten ─────────────────────────────────────────
    $existsCount       = 0
    $errorCount        = 0
    $dnsErrorCount     = 0
    $tlsErrorCount     = 0
    $timeoutErrorCount = 0
    $refusedErrorCount = 0
    $networkErrorCount = 0
    $authErrorCount    = 0
    $serverErrorCount  = 0
    $otherErrorCount   = 0
    $toCreate          = [System.Collections.ArrayList]::new()

    foreach ($r in $checkResults) {
        $entry = $r.MacEntry
        switch ($r.Action) {
            'exists' {
                $existsCount++
                info "[$($entry.MacType)] Bereits vorhanden: $($entry.Mac)"
            }
            'create' {
                # Diese MAC wird in der nächsten Phase neu angelegt
                [void]$toCreate.Add($entry)
                info "[$($entry.MacType)] Nicht gefunden: $($entry.Mac) -> wird angelegt"
            }
            'error' {
                # Fehler kategorisieren für die spätere Zusammenfassung
                $errorCount++
                if ($r.StatusCode -eq 0) {
                    switch ($r.TransportCategory) {
                        'DNS'     { $dnsErrorCount++ }
                        'TLS'     { $tlsErrorCount++ }
                        'Timeout' { $timeoutErrorCount++ }
                        'Refused' { $refusedErrorCount++ }
                        default   { $networkErrorCount++ }
                    }
                }
                elseif ($r.StatusCode -in 401, 403) { $authErrorCount++ }  # falsches Passwort o.ä.
                elseif ($r.StatusCode -ge 500) { $serverErrorCount++ }      # macmon-Server hat ein Problem
                else { $otherErrorCount++ }
                $errorLabel = if ($r.StatusCode -eq 0 -and $r.TransportCategory) { $r.TransportCategory } else { "HTTP $($r.StatusCode)" }
                err "[$($entry.MacType)] Fehler beim Pruefen $($entry.Mac) ($errorLabel)"
                if ($r.Body) { err "  Details: $($r.Body)" }
            }
        }
    }

    info "Pruefung abgeschlossen: $existsCount vorhanden, $($toCreate.Count) neu anzulegen, $errorCount Fehler"

    # ── Parallel: fehlende Endpunkte anlegen ──────────────────────────────────────
    # Alle MACs die noch nicht in macmon sind, werden jetzt per POST-Request angelegt.
    # Auch das passiert parallel für schnellere Verarbeitung.
    $createdCount = 0

    if ($toCreate.Count -gt 0) {
        info "Lege $($toCreate.Count) neue Endpunkte an..."

        $createResults = $toCreate | ForEach-Object -Parallel {
            ${function:Invoke-MacmonRequest} = $using:macmonRequestDef
            $entry   = $_
            # JSON-Objekt mit MAC, Status "aktiv" und einem Kommentar (Gerätename + Typ)
            $payload = @{ mac = $entry.Mac; active = $true; comment = "$($entry.DeviceName) ($($entry.MacType))" } | ConvertTo-Json -Compress

            # POST an die macmon-API → neuen Endpunkt anlegen
            $r = Invoke-MacmonRequest -Method POST -Uri $using:macmonBase -Headers $using:authHeaders -Body $payload -TimeoutSec $using:timeoutSeconds -SkipCert $using:skipCert
            $success = ($r.StatusCode -in 200, 201)
            [PSCustomObject]@{ MacEntry = $entry; StatusCode = $r.StatusCode; Body = $r.Body; Success = $success; TransportCategory = $r.TransportCategory }
        } -ThrottleLimit $parallelLimit

        # Ergebnisse des Anlegens auswerten
        foreach ($result in $createResults) {
            $entry = $result.MacEntry
            if ($result.Success) {
                $createdCount++
                info "[$($entry.MacType)] Angelegt: $($entry.Mac)"
            } elseif ($result.StatusCode -eq 409) {
                # 409 Conflict = MAC wurde zwischenzeitlich von woanders angelegt → kein Fehler
                $existsCount++
                warn "[$($entry.MacType)] Bereits vorhanden (409 Conflict): $($entry.Mac)"
            } else {
                $errorCount++
                if ($result.StatusCode -eq 0) {
                    switch ($result.TransportCategory) {
                        'DNS'     { $dnsErrorCount++ }
                        'TLS'     { $tlsErrorCount++ }
                        'Timeout' { $timeoutErrorCount++ }
                        'Refused' { $refusedErrorCount++ }
                        default   { $networkErrorCount++ }
                    }
                }
                elseif ($result.StatusCode -in 401, 403) { $authErrorCount++ }
                elseif ($result.StatusCode -ge 500) { $serverErrorCount++ }
                else { $otherErrorCount++ }
                $errorLabel = if ($result.StatusCode -eq 0 -and $result.TransportCategory) { $result.TransportCategory } else { "HTTP $($result.StatusCode)" }
                err "[$($entry.MacType)] Fehler beim Anlegen $($entry.Mac) ($errorLabel)"
                if ($result.Body) { err "  Details: $($result.Body)" }
            }
        }
    }

    # ── Abschlussmeldung ─────────────────────────────────────────────────────────
    $checkedCount = $totalMacs
    info "Import beendet. Geraete=$deviceCount, Geprueft=$checkedCount, Uebersprungen=$skippedCount, Vorhanden=$existsCount, Neu=$createdCount, Fehler=$errorCount"
    if ($errorCount -gt 0) {
        $transportTotal = $dnsErrorCount + $tlsErrorCount + $timeoutErrorCount + $refusedErrorCount + $networkErrorCount
        $transportSummary = "Transport=$transportTotal"
        if ($transportTotal -gt 0) {
            $transportSummary += " (DNS=$dnsErrorCount, TLS=$tlsErrorCount, Timeout=$timeoutErrorCount, Refused=$refusedErrorCount, Network=$networkErrorCount)"
        }
        info "Fehlerzusammenfassung: $transportSummary, Auth(401/403)=$authErrorCount, Server(5xx)=$serverErrorCount, Sonstige=$otherErrorCount"
    }

    if ($createdCount -eq 0) {
        info "Keine Aenderungen in macmon vorgenommen (0 neue Eintraege)."
        if     ($checkedCount -eq 0)               { warn "Keine pruefbaren MAC-Adressen in der CSV gefunden." }
        elseif ($errorCount -gt 0)                 { warn "Keine neuen Endpunkte angelegt, weil API-Fehler aufgetreten sind." }
        elseif ($existsCount -eq $checkedCount)    { warn "Keine neuen Endpunkte angelegt, alle geprueften MACs existieren bereits." }
    }

    # ── CSV aufräumen oder bei Fehler sichern ────────────────────────────────────
    if ($errorCount -eq 0) {
        # Alles gut → CSV löschen (oder behalten wenn KEEP_INTUNE_CSV=true)
        if ($keepCsv) {
            info "CSV beibehalten (KEEP_INTUNE_CSV=true): $csvPath"
        } else {
            Remove-Item -LiteralPath $csvPath -Force
            info "CSV geloescht: $csvPath"
        }
        $timer.Stop()
        info "Laufzeit gesamt: $([math]::Round($timer.Elapsed.TotalSeconds, 1))s"
    } else {
        # Fehler aufgetreten → CSV mit Zeitstempel in FAILED_DIR kopieren zur späteren Analyse
        New-Item -ItemType Directory -Force -Path $env:FAILED_DIR | Out-Null
        $timestamp  = Get-Date -Format 'yyyyMMdd_HHmmss'
        $failedFile = Join-Path $env:FAILED_DIR "intune_devices_failed_$timestamp.csv"

        try {
            Copy-Item -LiteralPath $csvPath -Destination $failedFile
            err "Upload war nicht vollstaendig erfolgreich."
            err "CSV zur Analyse gespeichert unter: $failedFile"
        } catch {
            err "Upload war nicht vollstaendig erfolgreich."
            err "CSV konnte nicht kopiert werden, Original liegt unter: $csvPath"
        }

        $timer.Stop()
        err "Laufzeit bis Fehler: $([math]::Round($timer.Elapsed.TotalSeconds, 1))s"

        # Abbrechender Fehler statt 'exit 1', damit run_all.ps1 nicht "Fertig" meldet.
        throw "Upload war nicht vollstaendig erfolgreich ($errorCount Fehler)."
    }
} finally {
    $csvLock.Dispose()
}
