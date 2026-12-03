#Requires -Version 7.1
# Kleine Selbsttests ohne Netz und ohne Pester: pwsh -File .\tests\run_tests.ps1
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
. (Join-Path $repo 'common.ps1')

$script:failures = 0
function Check([string]$Name, [scriptblock]$Test) {
    try {
        $ok = & $Test
        if ($ok) { Write-Host "PASS $Name" } else { Write-Host "FAIL $Name"; $script:failures++ }
    } catch {
        Write-Host "FAIL $Name -> $($_.Exception.Message)"; $script:failures++
    }
}
function Throws([scriptblock]$Block, [string]$Pattern = '.') {
    try { & $Block; return $false } catch { return ($_.Exception.Message -match $Pattern) }
}

$tmp = Join-Path ([IO.Path]::GetTempPath()) ("macmon-tests-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp | Out-Null
function New-Cfg([string[]]$Lines) {
    $p = Join-Path $tmp ([guid]::NewGuid().ToString('N') + '.env')
    Set-Content -LiteralPath $p -Value $Lines -Encoding UTF8
    return $p
}

try {
    # ── Config-Parser ────────────────────────────────────────────────────────
    Check 'Parser: quoted, unquoted, Kommentare, leer' {
        $v = Read-ConfigFile (New-Cfg @('# Kommentar', '', 'A="x y"', 'B=plain', '  C = "" ', 'D='))
        $v.A -eq 'x y' -and $v.B -eq 'plain' -and $v.C -eq '' -and $v.D -eq ''
    }
    Check 'Parser: halbe Anfuehrungszeichen → Fehler mit Zeilennummer, ohne Wert' {
        try { Read-ConfigFile (New-Cfg @('OK="1"', 'AZURE_CLIENT_SECRET="geheim123')); $false }
        catch { $_.Exception.Message -match 'Zeile 2' -and $_.Exception.Message -notmatch 'geheim123' }
    }
    Check 'Parser: Zeile ohne = → Fehler' { Throws { Read-ConfigFile (New-Cfg @('KAPUTT')) } 'Zeile 1' }
    Check 'Parser: reservierter Schluessel → Fehler' { Throws { Read-ConfigFile (New-Cfg @('PIPELINE_RUN_ALL="0"')) } 'PIPELINE_RUN_ALL' }

    Check 'Import-Config: FIRST_RUN aus Umgebung hat Vorrang, andere Werte aus Datei' {
        $snap = Save-EnvSnapshot
        try {
            $env:FIRST_RUN = 'false'; $env:TEST_X = 'alt'
            Import-Config (New-Cfg @('FIRST_RUN="true"', 'TEST_X="neu"'))
            $env:FIRST_RUN -eq 'false' -and $env:TEST_X -eq 'neu'
        } finally { Restore-EnvSnapshot $snap }
    }

    # ── Umgebung sichern/wiederherstellen ────────────────────────────────────
    Check 'Env-Snapshot: neue Variablen entfernt, geaenderte zurueckgesetzt' {
        $env:TEST_KEEP = 'orig'
        $snap = Save-EnvSnapshot
        $env:TEST_KEEP = 'geaendert'; $env:TEST_NEW_SECRET = 'x'
        Restore-EnvSnapshot $snap
        $r = ($env:TEST_KEEP -eq 'orig') -and -not (Test-Path env:TEST_NEW_SECRET)
        Remove-Item env:TEST_KEEP
        $r
    }

    # ── Ganzzahl-Einstellungen ───────────────────────────────────────────────
    Check 'Get-IntEnv: Int32-Ueberlauf → Standardwert' {
        $env:TEST_INT = '2147483648'
        $r = (Get-IntEnv -Name TEST_INT -Default 20 -Min 1 6>$null) -eq 20
        Remove-Item env:TEST_INT; $r
    }
    Check 'Get-IntEnv: 0 erlaubt bei Min 0, abgelehnt bei Min 1' {
        $env:TEST_INT = '0'
        $r = ((Get-IntEnv -Name TEST_INT -Default 5 -Min 0 6>$null) -eq 0) -and ((Get-IntEnv -Name TEST_INT -Default 5 -Min 1 6>$null) -eq 5)
        Remove-Item env:TEST_INT; $r
    }

    # ── Sperre ───────────────────────────────────────────────────────────────
    Check 'Enter-FileLock: zweite Sperre auf dieselbe Datei schlaegt fehl' {
        $lockPath = Join-Path $tmp 'x.csv.lock'
        $l1 = Enter-FileLock -Path $lockPath
        try { Throws { (Enter-FileLock -Path $lockPath -TimeoutSec 0).Dispose() } 'belegt' }
        finally { $l1.Dispose() }
    }
    Check 'Enter-FileLock: nach Freigabe wieder belegbar' {
        $lockPath = Join-Path $tmp 'y.csv.lock'
        (Enter-FileLock -Path $lockPath).Dispose()
        $l2 = Enter-FileLock -Path $lockPath -TimeoutSec 0; $l2.Dispose(); $true
    }

    # ── Graph: Wiederholung bei 429 ──────────────────────────────────────────
    Check 'Invoke-GraphGet: 429 mit Retry-After wird wiederholt' {
        $script:_GraphToken = 'dummy'; $script:_GraphTokenExpires = (Get-Date).AddHours(1)
        $script:calls = 0; $script:sleeps = @()
        function Start-Sleep { param([int]$Seconds) $script:sleeps += $Seconds }
        function Invoke-RestMethod {
            $script:calls++
            if ($script:calls -lt 3) {
                $resp = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::TooManyRequests)
                $resp.Headers.RetryAfter = [System.Net.Http.Headers.RetryConditionHeaderValue]::new([timespan]::FromSeconds(7))
                throw [Microsoft.PowerShell.Commands.HttpResponseException]::new('throttled', $resp)
            }
            return [PSCustomObject]@{ ok = 1 }
        }
        try {
            $r = Invoke-GraphGet -Uri 'https://graph.example/x' 3>$null
            $r.ok -eq 1 -and $script:calls -eq 3 -and ($script:sleeps -join ',') -eq '7,7'
        } finally { Remove-Item function:Invoke-RestMethod, function:Start-Sleep }
    }
    Check 'Invoke-GraphGet: Fehler traegt StatusCode, 404 ohne Wiederholung' {
        $script:calls = 0
        function Invoke-RestMethod {
            $script:calls++
            throw [Microsoft.PowerShell.Commands.HttpResponseException]::new('nf', [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::NotFound))
        }
        try {
            try { Invoke-GraphGet -Uri 'https://graph.example/x'; $false }
            catch { $_.Exception.Data['StatusCode'] -eq 404 -and $script:calls -eq 1 }
        } finally { Remove-Item function:Invoke-RestMethod }
    }

    # ── run_all.ps1: Sitzung bleibt sauber, auch bei Fehler ──────────────────
    Check 'run_all: Fehler beim Setup hinterlaesst keine Secrets/Marker/Location' {
        $cfg = New-Cfg @("LOG_DIR=""$tmp/logs""", 'AZURE_CLIENT_ID="id"', 'AZURE_TENANT_ID="t"', 'AZURE_CLIENT_SECRET=""', 'MACMON_PASSWORD="pw-geheim"')
        $before = Get-Location
        $snap = Save-EnvSnapshot
        $env:CONFIG_FILE = $cfg
        try {
            Set-Location $tmp
            $threw = $false
            try { & (Join-Path $repo 'run_all.ps1') 6>$null } catch { $threw = $true }
            $threw -and ((Get-Location).Path -eq $tmp) -and -not (Test-Path env:MACMON_PASSWORD) -and
                -not (Test-Path env:PIPELINE_RUN_ALL) -and $env:CONFIG_FILE -eq $cfg
        } finally { Set-Location $before; Restore-EnvSnapshot $snap }
    }
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:failures -gt 0) { Write-Host "$($script:failures) Test(s) fehlgeschlagen"; exit 1 }
Write-Host 'Alle Tests bestanden.'
