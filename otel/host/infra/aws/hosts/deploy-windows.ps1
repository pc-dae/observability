# Installs or upgrades otelcol-contrib and the otelcol-host-config MSI on the Windows VM, run as LocalSystem by the SSM
# document in ssm.tf, which sets $CollectorVersion, $ConfigVersion, $DnsSuffix and $DownloadDir, and has downloaded
# the config MSI to $DownloadDir\config and the forwarder's CA certificate to $DownloadDir\ca. It does nothing when the
# VM already has the versions and settings, State Manager runs it on a schedule and when the versions change.
#
# The upstream MSI's service runs otelcol-contrib with the COLLECTOR_SVC_ARGS property, it defaults to its own
# config.yaml, so it is installed with the host configuration's path, on every install and upgrade. An upgrade deletes
# and recreates the service, losing its Environment value, the settings only known on the VM, so they are set after
# every install, and checked on every run. See Deploying to AWS in otel/host/README.md
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$HostDir = 'C:\ProgramData\otelcol-host'
$ConfigPath = "$HostDir\config.yaml"
$ServiceName = 'otelcol-contrib'
$ServiceKey = "HKLM:\SYSTEM\CurrentControlSet\Services\$ServiceName"
$SvcArgs = "--config=$ConfigPath"
$Restart = $false

function Write-Log([string]$Message) {
    Write-Output "otelcol-host-deploy: $Message"
}

# aws:downloadContent's destination is a folder, or the file itself
function Get-Downloaded([string]$Path, [string]$Name) {
    if (Test-Path -LiteralPath $Path -PathType Leaf) { return $Path }
    if (Test-Path -LiteralPath (Join-Path $Path $Name) -PathType Leaf) { return (Join-Path $Path $Name) }
    $found = Get-ChildItem -LiteralPath $Path -Recurse -Filter $Name -File -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($found) { return $found.FullName }
    return $null
}

# The installed MSI product whose name matches, from the uninstall registry keys
function Get-Product([string]$NamePattern) {
    Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*' -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName -like $NamePattern } | Select-Object -First 1
}

function Invoke-Msiexec([string[]]$Arguments, [string]$What) {
    $log = Join-Path $env:TEMP ("otelcol-host-msiexec-{0}.log" -f (Get-Date -Format 'yyyyMMddHHmmss'))
    $process = Start-Process -FilePath msiexec.exe -ArgumentList ($Arguments + @('/qn', '/norestart', '/l*v', "`"$log`"")) -Wait -PassThru
    # 3010, success, a reboot is needed
    if ($process.ExitCode -ne 0 -and $process.ExitCode -ne 3010) {
        Get-Content -LiteralPath $log -Tail 40 -ErrorAction SilentlyContinue | Write-Output
        throw "$What failed, msiexec exit code $($process.ExitCode), see $log"
    }
}

# Removes an installed MSI product, before installing a lower version, a rollback, which MajorUpgrade refuses
function Remove-Product($Product, [string]$What) {
    Write-Log "Removing $What $($Product.DisplayVersion) before installing a lower version"
    Invoke-Msiexec @('/x', $Product.PSChildName) "Removing $What"
}

try {
    New-Item -ItemType Directory -Force -Path $HostDir | Out-Null

    # 1. The forwarder's CA certificate, the collector doesn't start without it, so before the collector's MSI starts it
    $ca = Get-Downloaded (Join-Path $DownloadDir 'ca') 'ca.crt'
    if (-not $ca) { throw "The forwarder's CA certificate wasn't downloaded, upload it with upload-packages.sh --ca" }
    $caTarget = "$HostDir\ca.crt"
    if (-not (Test-Path -LiteralPath $caTarget) -or (Get-FileHash -LiteralPath $ca).Hash -ne (Get-FileHash -LiteralPath $caTarget).Hash) {
        Copy-Item -LiteralPath $ca -Destination $caTarget -Force
        Write-Log "Updated $caTarget"
        $Restart = $true
    }

    # 2. The config package, before the collector's MSI starts the service with it
    $config = Get-Product 'otelcol-host-config'
    if (-not $config -or $config.DisplayVersion -ne $ConfigVersion) {
        $msi = Get-Downloaded (Join-Path $DownloadDir 'config') "otelcol-host-config-$ConfigVersion-x64.msi"
        if (-not $msi) { throw "otelcol-host-config $ConfigVersion wasn't downloaded, upload it with upload-packages.sh" }
        if ($config -and [version]$config.DisplayVersion -gt [version]$ConfigVersion) {
            Remove-Product $config 'otelcol-host-config'
        }
        Write-Log "otelcol-host-config $(if ($config) { $config.DisplayVersion } else { 'not installed' }), installing $ConfigVersion"
        Invoke-Msiexec @('/i', "`"$msi`"") 'Installing otelcol-host-config'
        $Restart = $true
    }

    # 3. otelcol-contrib, from the GitHub release, its checksum file is the hash only
    $collector = Get-Product 'OpenTelemetry Collector*otelcol-contrib*'
    if (-not $collector -or $collector.DisplayVersion -ne $CollectorVersion) {
        Write-Log "otelcol-contrib $(if ($collector) { $collector.DisplayVersion } else { 'not installed' }), installing $CollectorVersion"
        $name = "otelcol-contrib_${CollectorVersion}_windows_x64.msi"
        $url = "https://github.com/open-telemetry/opentelemetry-collector-releases/releases/download/v$CollectorVersion/$name"
        $msi = Join-Path $DownloadDir $name
        New-Item -ItemType Directory -Force -Path $DownloadDir | Out-Null
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -Uri $url -OutFile $msi -UseBasicParsing
        # Downloaded to a file, Windows PowerShell's Invoke-WebRequest gives a binary response's Content as bytes
        Invoke-WebRequest -Uri "$url.sha256" -OutFile "$msi.sha256" -UseBasicParsing
        $expected = ((Get-Content -LiteralPath "$msi.sha256" -Raw).Trim() -split '\s+')[0]
        if ((Get-FileHash -LiteralPath $msi -Algorithm SHA256).Hash -ne $expected.ToUpper()) {
            throw "$name's SHA256 isn't $expected"
        }
        if ($collector -and [version]$collector.DisplayVersion -gt [version]$CollectorVersion) {
            Remove-Product $collector 'otelcol-contrib'
        }
        # The property's value is the service's command line arguments, the path has no spaces
        Invoke-Msiexec @('/i', "`"$msi`"", "COLLECTOR_SVC_ARGS=`"$SvcArgs`"") 'Installing otelcol-contrib'
        $Restart = $true
    }

    # 4. The service: the host configuration's path, a lost one is put back, and the settings only known on the VM
    $service = Get-ItemProperty -LiteralPath $ServiceKey
    if ($service.ImagePath -notlike "*$ConfigPath*") {
        $exe = if ($service.ImagePath -match '^\s*"([^"]+)"') { $Matches[1] } else { ($service.ImagePath -split '\s+')[0] }
        Set-ItemProperty -LiteralPath $ServiceKey -Name ImagePath -Value "`"$exe`" $SvcArgs"
        Write-Log "Set the service's command line to `"$exe`" $SvcArgs"
        $Restart = $true
    }
    $token = Invoke-RestMethod -Method Put -Uri 'http://169.254.169.254/latest/api/token' -Headers @{ 'X-aws-ec2-metadata-token-ttl-seconds' = '300' }
    $ip = Invoke-RestMethod -Uri 'http://169.254.169.254/latest/meta-data/local-ipv4' -Headers @{ 'X-aws-ec2-metadata-token' = $token }
    $environment = @(
        "OTEL_MCE_DNS_SUFFIX=$DnsSuffix",
        "OTEL_SYNTHETIC_ENDPOINT=http://${ip}:4330/v1/metrics"
    )
    $current = @($service.Environment)
    if (($current -join "`n") -ne ($environment -join "`n")) {
        New-ItemProperty -LiteralPath $ServiceKey -Name Environment -PropertyType MultiString -Value $environment -Force | Out-Null
        Write-Log "Set the service's environment: $($environment -join ', ')"
        $Restart = $true
    }
    # Restart the collector if it stops
    & sc.exe failure $ServiceName reset= 86400 actions= restart/60000/restart/60000/restart/60000 | Out-Null

    # 5. The synthetic prober's probes
    if (-not (Get-NetFirewallRule -Name 'otelcol-host-synthetic' -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -Name 'otelcol-host-synthetic' -DisplayName 'otelcol-host synthetic probes' -Direction Inbound `
            -Protocol TCP -LocalPort 4330 -Action Allow | Out-Null
        Write-Log 'Opened port 4330/tcp'
    }

    Set-Service -Name $ServiceName -StartupType Automatic
    if ($Restart) {
        Write-Log "Restarting $ServiceName"
        Restart-Service -Name $ServiceName -Force
    } elseif ((Get-Service -Name $ServiceName).Status -ne 'Running') {
        Write-Log "$ServiceName isn't running, starting it"
        Start-Service -Name $ServiceName
    }

    # 6. Check the collector is healthy
    for ($attempt = 1; $attempt -le 12; $attempt++) {
        try {
            Invoke-WebRequest -Uri 'http://127.0.0.1:13133/' -UseBasicParsing -TimeoutSec 5 | Out-Null
            $collector = Get-Product 'OpenTelemetry Collector*otelcol-contrib*'
            $config = Get-Product 'otelcol-host-config'
            Write-Log "otelcol-contrib $($collector.DisplayVersion), otelcol-host-config $($config.DisplayVersion), healthy"
            exit 0
        } catch {
            Start-Sleep -Seconds 5
        }
    }
    Get-WinEvent -LogName Application -MaxEvents 20 -ErrorAction SilentlyContinue |
        Where-Object { $_.ProviderName -like '*otelcol*' } | Format-List TimeCreated, Message | Out-String | Write-Output
    throw "$ServiceName isn't healthy, see the Application event log"
} finally {
    Remove-Item -LiteralPath $DownloadDir -Recurse -Force -ErrorAction SilentlyContinue
}
