#Requires -Version 7.1
$ErrorActionPreference = 'Stop'

$scriptDir    = Split-Path -Parent $MyInvocation.MyCommand.Definition
. "$scriptDir\common.ps1"

# run_all.ps1 laeuft beim dokumentierten Aufruf '.\run_all.ps1' im Prozess des
# Aufrufers. Umgebung (inkl. Zugangsdaten aus der Konfiguration) und aktuelles
# Verzeichnis werden daher am Ende immer wiederhergestellt, auch bei Fehlern.
$envSnapshot = Save-EnvSnapshot
Push-Location -LiteralPath $scriptDir
try {
	$configFile    = if ($env:CONFIG_FILE) { $env:CONFIG_FILE } else { Join-Path $scriptDir 'pipeline_settings.env' }
	$intuneScript  = "$scriptDir\intunes_download.ps1"
	$macmonScript  = "$scriptDir\macmon_upload.ps1"

	if (-not (Test-Path -LiteralPath $intuneScript -PathType Leaf)) { fail "Nicht gefunden: $intuneScript" }
	if (-not (Test-Path -LiteralPath $macmonScript -PathType Leaf)) { fail "Nicht gefunden: $macmonScript" }
	if (-not (Test-Path -LiteralPath $configFile -PathType Leaf))   { fail "Konfiguration fehlt: $configFile" }

	Import-Config $configFile
	if ([string]::IsNullOrWhiteSpace($env:LOG_DIR)) {
		$env:LOG_DIR = Join-Path $scriptDir 'logs'
	}
	Initialize-Logger $env:LOG_DIR 'run_all'

	$env:CONFIG_FILE = $configFile
	# Kind-Skripte erkennen daran, dass sie unter run_all.ps1 laufen (z.B. OUTPUT_FILE ignorieren).
	# Die Konfiguration kann diese Werte nicht ueberschreiben (reservierte Schluessel).
	$env:PIPELINE_RUN_ALL = '1'

	$overallTimer = [System.Diagnostics.Stopwatch]::StartNew()

	Assert-Env 'AZURE_CLIENT_ID'
	Assert-Env 'AZURE_TENANT_ID'
	Assert-Env 'AZURE_CLIENT_SECRET'
	Assert-Env 'MACMON_PASSWORD'

	# Kind-Skripte melden Fehler per throw (landet im catch unten). Zusaetzlich wird
	# ein expliziter Exit-Code != 0 geprueft, falls ein Kind-Skript doch 'exit' nutzt.
	function Invoke-Step {
		param([string]$Path)
		$global:LASTEXITCODE = 0
		& $Path
		if ($LASTEXITCODE -ne 0) { throw "$(Split-Path -Leaf $Path) endete mit Exit-Code $LASTEXITCODE." }
	}

	try {
		info "Starte Intune-Export..."
		$intuneTimer = [System.Diagnostics.Stopwatch]::StartNew()
		Invoke-Step $intuneScript
		$intuneTimer.Stop()

		info "Starte MacMon-Upload..."
		$macmonTimer = [System.Diagnostics.Stopwatch]::StartNew()
		Invoke-Step $macmonScript
		$macmonTimer.Stop()

		$overallTimer.Stop()

		info "Laufzeit Uebersicht:"
		info "- intunes_download.ps1: $([math]::Round($intuneTimer.Elapsed.TotalSeconds, 1))s"
		info "- macmon_upload.ps1: $([math]::Round($macmonTimer.Elapsed.TotalSeconds, 1))s"
		info "- Gesamt (run_all.ps1): $([math]::Round($overallTimer.Elapsed.TotalSeconds, 1))s"
		info "Fertig. Logs liegen unter: $($env:LOG_DIR)"
	} catch {
		$overallTimer.Stop()
		# Diagnose nur best effort: der urspruengliche Fehler muss beim Aufrufer ankommen.
		try { err "Laufzeit bis Fehler (run_all.ps1): $([math]::Round($overallTimer.Elapsed.TotalSeconds, 1))s" } catch { }
		throw
	}
} finally {
	Pop-Location
	Restore-EnvSnapshot -Snapshot $envSnapshot
}
