function Get-Timestamp
{
    return "[" + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + "]"
}

# Load configuration file from REBOOT_CONFIG_PATH or default to config.json
$configPath = $env:REBOOT_CONFIG_PATH
if (-not $configPath) { $configPath = "config.json" }
if (-not (Test-Path $configPath))
{
    Write-Host "$(Get-Timestamp) [DEBUG] Configuration file not found at $configPath. Exiting."
    exit 1
}
try
{
    $configContent = Get-Content $configPath -Raw | ConvertFrom-Json
}
catch
{
    Write-Host "$(Get-Timestamp) [DEBUG] Failed to parse configuration file. Exiting."
    exit 1
}

# Get Unifi controller connection details from environment variables
$controllerUrl = $env:UNIFI_CONTROLLER_URL      # e.g. "https://unifi.example.com"
$controllerUser = $env:UNIFI_CONTROLLER_USER        # e.g. "YourUsername"
$controllerPassword = $env:UNIFI_CONTROLLER_PASSWORD  # e.g. "YourPassword"
if (-not ($controllerUrl -and $controllerUser -and $controllerPassword))
{
    Write-Host "$(Get-Timestamp) [DEBUG] Missing one or more Unifi controller environment variables. Exiting."
    exit 1
}

# Define a cookie file for cURL session persistence
$cookieFile = "cookie.txt"

# Set by Login-Unifi. A UniFi OS console (UniFi OS Server, UDM, Cloud Key on UniFi OS)
# serves the Network API under /proxy/network and needs a CSRF token on every write call.
# A standalone Network Application serves it at the root and needs no token.
$script:apiBase = $controllerUrl
$script:csrfToken = $null

# Function to run curl and return the HTTP status, the response headers and the body.
function Invoke-UnifiCurl
{
    param(
        [string[]]$curlArgs
    )
    $headerFile = [System.IO.Path]::GetTempFileName()
    $bodyFile = [System.IO.Path]::GetTempFileName()
    try
    {
        $status = & curl -k -s -D $headerFile -o $bodyFile -w "%{http_code}" @curlArgs
        if ($LASTEXITCODE -ne 0)
        {
            throw "curl exited with code $LASTEXITCODE"
        }
        return [pscustomobject]@{
            Status  = [int]$status
            Headers = Get-Content $headerFile
            Body    = Get-Content $bodyFile -Raw
        }
    }
    finally
    {
        Remove-Item $headerFile, $bodyFile -ErrorAction SilentlyContinue
    }
}

# Function to log in to the Unifi controller via cURL.
# It tries the UniFi OS login first, then the login of a standalone Network Application.
# Sensitive information is not printed in logs.
function Login-Unifi
{
    param(
        [string]$url,
        [string]$user,
        [string]$pass,
        [string]$cookieFile
    )
    $loginBody = @{ username = $user; password = $pass } | ConvertTo-Json -Compress
    $attempts = @(
        @{ Type = "UniFi OS"; LoginUrl = "$url/api/auth/login"; ApiBase = "$url/proxy/network" },
        @{ Type = "standalone Network Application"; LoginUrl = "$url/api/login"; ApiBase = $url }
    )
    $statuses = @()
    foreach ($attempt in $attempts)
    {
        # Do not log sensitive details; print a masked command instead.
        Write-Host "$(Get-Timestamp) [DEBUG] Logging in with curl: curl -k -c `"$cookieFile`" -X POST -H `"Content-Type: application/json`" -d [REDACTED] `"$($attempt.LoginUrl)`""
        try
        {
            $response = Invoke-UnifiCurl -curlArgs @("-c", $cookieFile, "-X", "POST", "-H", "Content-Type: application/json", "-d", $loginBody, $attempt.LoginUrl)
        }
        catch
        {
            Write-Host "$(Get-Timestamp) [DEBUG] Error during login: $($_.Exception.Message)"
            exit 1
        }
        $statuses += "$($attempt.LoginUrl) returned $($response.Status)"
        if ($response.Status -eq 200)
        {
            $script:apiBase = $attempt.ApiBase
            $tokenHeader = $response.Headers | Where-Object { $_ -match '^x-csrf-token:\s*(\S+)' } | Select-Object -First 1
            $script:csrfToken = if ($tokenHeader -match '^x-csrf-token:\s*(\S+)') { $Matches[1] } else { $null }
            Write-Host "$(Get-Timestamp) [DEBUG] Logged in to a $($attempt.Type) controller. API base: $($script:apiBase)"
            return
        }
    }
    Write-Host "$(Get-Timestamp) [DEBUG] Login failed: $($statuses -join '; '). Exiting."
    exit 1
}

# Function to reboot an AP using cURL and the session cookie.
# If the response indicates that login is required, re-authenticate and retry.
function Reboot-AP
{
    param(
        [string]$mac,
        [pscustomobject]$apDetails
    )
    Write-Host "$(Get-Timestamp) [DEBUG] Initiating reboot for AP: $($apDetails.name) (MAC: $mac)"
    $jsonBody = @{ cmd = "restart"; mac = $mac } | ConvertTo-Json -Compress
    $result = $null
    foreach ($try in 1..2)
    {
        $uri = "$($script:apiBase)/api/s/default/cmd/devmgr"
        $curlArgs = @(
            "-b", $cookieFile, # Use cookie file for authentication
            "-X", "POST",
            "-H", "Content-Type: application/json"
        )
        if ($script:csrfToken)
        {
            $curlArgs += @("-H", "X-CSRF-Token: $($script:csrfToken)")
        }
        $curlArgs += @("-d", $jsonBody, $uri)
        Write-Host "$(Get-Timestamp) [DEBUG] Sending curl command: curl -k -b `"$cookieFile`" -X POST -d $jsonBody `"$uri`""
        try
        {
            $result = Invoke-UnifiCurl -curlArgs $curlArgs
        }
        catch
        {
            Write-Host "$(Get-Timestamp) [DEBUG] Error during curl call for AP ${mac}: $($_.Exception.Message)"
            return
        }
        $loginRequired = $result.Status -in 401, 403 -or $result.Body -match "LoginRequired"
        if (-not $loginRequired -or $try -eq 2)
        {
            break
        }
        # The session or the CSRF token expired: log in again and retry the reboot call once.
        Write-Host "$(Get-Timestamp) [DEBUG] Session expired. Re-authenticating..."
        Login-Unifi -url $controllerUrl -user $controllerUser -pass $controllerPassword -cookieFile $cookieFile
    }
    Write-Host "$(Get-Timestamp) [DEBUG] Reboot response for AP ${mac} (HTTP $($result.Status)): $($result.Body)"
}

# At startup, log in to the controller
Login-Unifi -url $controllerUrl -user $controllerUser -pass $controllerPassword -cookieFile $cookieFile

# Main loop: Check schedule and reboot matching APs
while ($true)
{
    $now = Get-Date
    $currentDay = $now.DayOfWeek.ToString().ToLower()
    $currentTime = $now.ToString("HH:mm")
    Write-Host "$(Get-Timestamp) [DEBUG] Checking schedules - Day: $currentDay, Time: $currentTime"
    
    foreach ($prop in $configContent.PSObject.Properties)
    {
        $mac = $prop.Name
        $apDetails = $prop.Value
        Write-Host "$(Get-Timestamp) [DEBUG] Config for AP ${mac}: " + ($apDetails | ConvertTo-Json -Depth 3)
        if (($apDetails.days -contains $currentDay) -and ($currentTime -eq $apDetails.time))
        {
            Write-Host "$(Get-Timestamp) [DEBUG] Schedule match found for AP ${mac} ($($apDetails.name)). Reboot time: $($apDetails.time)"
            Reboot-AP -mac $mac -apDetails $apDetails
        }
        else
        {
            Write-Host "$(Get-Timestamp) [DEBUG] No schedule match for AP ${mac} ($($apDetails.name)). Expected time: $($apDetails.time) on days: " + ($apDetails.days -join ", ")
        }
    }
    Start-Sleep -Seconds 60
}
