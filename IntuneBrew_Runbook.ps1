<#
.SYNOPSIS
    This is for you to schedule and run IntuneBrew via a Azure Runbook. 
    
    This will upload all available updates for all macOS applications in Intune.  
.DESCRIPTION
    IntuneBrew is an automation script that streamlines the process of uploading and updating macOS applications
    in Microsoft Intune. It leverages a curated repository of popular applications to ensure your organization's
    apps are always up to date.

    Key Features:
    - Automated version checking against current Intune deployments
    - Secure file downloads with SHA256 verification
    - Automatic app encryption for Intune compatibility
    - Built-in error handling and retry mechanisms
    - Detailed logging for troubleshooting
    - Support for both .pkg and .dmg file formats
    - Automatic logo management for deployed applications

.NOTES
    Version:        0.2
    Author:         Ugur Koc
    Creation Date:  2025-02-24
    Updated:        2026-01-14
    Repository:     https://github.com/ugurkocde/IntuneBrew
    License:        MIT

.LINK
    Project Homepage: https://github.com/ugurkocde/IntuneBrew
    Issue Tracker:    https://github.com/ugurkocde/IntuneBrew/issues
    Sponsor:          https://github.com/sponsors/ugurkocde

.REQUIREMENTS
    - Azure Automation Account with Managed Identity
    - Required Graph API Permissions:
        * DeviceManagementApps.ReadWrite.All
    - PowerShell 7.0 or later
    - Microsoft.Graph.Authentication module
#>
# Disable verbose output to avoid cluttering the Azure Automation Runbook logs
$VerbosePreference = "SilentlyContinue"

# Function to write logs that will be visible in Azure Automation
function Write-Log {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Message,
        [Parameter(Mandatory = $false)]
        [string]$Type = "Info"  # Info, Warning, Error, Verbose
    )
    
    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $logMessage = "[$timestamp] [$Type] $Message"
    if ($Type -eq "Verbose") {
        # Enable verbose output only when we really need it
        $VerbosePreference = "Continue"
        Write-Verbose $logMessage
        $VerbosePreference = "SilentlyContinue"
    }
    else {
        Write-Output $logMessage
    }
}

Write-Log "Starting IntuneBrew Automation Runbook - Version 0.2"

# Authentication START

# Required Graph API permissions for app functionality
$requiredPermissions = @(
    "DeviceManagementApps.ReadWrite.All"
)

# Get the authentication method from Automation Account variable
$AuthenticationMethod = Get-AutomationVariable -Name 'AuthenticationMethod'
# CopyAssignments: Do not change assignments while an app is updating. The script rechecks assignments before removal, but it can miss edits made in those same seconds.
$CopyAssignments = Get-AutomationVariable -Name 'CopyAssignments' -ErrorAction SilentlyContinue

# Get UseExistingIntuneApp setting - when true, updates existing apps instead of creating new ones (Issue #141)
$UseExistingIntuneApp = Get-AutomationVariable -Name 'UseExistingIntuneApp' -ErrorAction SilentlyContinue
if ($null -eq $UseExistingIntuneApp) { $UseExistingIntuneApp = $false }

# Get MaxAppsPerRun setting - limits apps processed per run to prevent memory exhaustion (Issue #45)
$MaxAppsPerRun = Get-AutomationVariable -Name 'MaxAppsPerRun' -ErrorAction SilentlyContinue
if ($null -eq $MaxAppsPerRun -or $MaxAppsPerRun -le 0) { $MaxAppsPerRun = 10 }

# Validate unattended security settings before authentication or any Graph operation.
function ConvertTo-RunbookSecurityConfig {
    param($HoldLevel, $IgnoreHold)
    if ($null -eq $HoldLevel) { $HoldLevel = 'None' }
    if ($HoldLevel -isnot [string] -or $HoldLevel -notin @('None', 'Medium', 'High', 'Critical')) {
        throw 'SecurityHoldLevel must be None, Medium, High or Critical.'
    }
    $levels = @{ none = 'None'; medium = 'Medium'; high = 'High'; critical = 'Critical' }
    if ($null -eq $IgnoreHold) { $IgnoreHold = $false }
    elseif ($IgnoreHold -is [string]) {
        if ($IgnoreHold -ceq 'true') { $IgnoreHold = $true }
        elseif ($IgnoreHold -ceq 'false') { $IgnoreHold = $false }
        else { throw 'IgnoreSecurityHold must be a boolean or the string true or false.' }
    }
    elseif ($IgnoreHold -isnot [bool]) { throw 'IgnoreSecurityHold must be a boolean.' }
    return [pscustomobject]@{ HoldLevel = $levels[$HoldLevel.ToLowerInvariant()]; IgnoreHold = $IgnoreHold }
}

$securityConfig = ConvertTo-RunbookSecurityConfig `
    (Get-AutomationVariable -Name 'SecurityHoldLevel' -ErrorAction SilentlyContinue) `
    (Get-AutomationVariable -Name 'IgnoreSecurityHold' -ErrorAction SilentlyContinue)
$SecurityHoldLevel = $securityConfig.HoldLevel
$IgnoreSecurityHold = $securityConfig.IgnoreHold
if ($IgnoreSecurityHold) { Write-Log 'IgnoreSecurityHold is enabled for this run.' -Type 'Warning' }

if ($CopyAssignments -eq $true) {
    Write-Log "Copy Assignments is set to true"
    $requiredPermissions += "Group.Read.All"
}

# Don't copy assignments if updating existing app (assignments are preserved on existing app)
if ($UseExistingIntuneApp -eq $true) {
    Write-Log "UseExistingIntuneApp is set to true - will update existing apps instead of creating new ones"
    if ($CopyAssignments -eq $true) {
        Write-Log "Note: CopyAssignments is ignored when UseExistingIntuneApp is enabled (assignments are preserved)" -Type "Warning"
        $CopyAssignments = $false
    }
}

# Log configuration summary
Write-Log "Configuration Summary:"
Write-Log "  - Authentication Method: $AuthenticationMethod"
Write-Log "  - Copy Assignments: $CopyAssignments"
Write-Log "  - Use Existing Intune App: $UseExistingIntuneApp"
Write-Log "  - Max Apps Per Run: $MaxAppsPerRun"
Write-Log "  - Security Hold Level: $SecurityHoldLevel"

# Check if the AuthenticationMethod variable is empty
if ([string]::IsNullOrWhiteSpace($AuthenticationMethod)) {
    Write-Log "Authentication method is not specified. Please set the 'AuthenticationMethod' Automation Account variable." -Type "Error"
    throw "Authentication method is required but not provided."
}

# Use Client Secret for authentication (Issues #108, #103)
if ($AuthenticationMethod -eq "ClientSecret") {
    Write-Log "Using Client Secret for authentication"

    # Get authentication details from Automation Account variables
    try {
        $tenantId = Get-AutomationVariable -Name 'TenantId'
        $appId = Get-AutomationVariable -Name 'AppId'
        $clientSecret = Get-AutomationVariable -Name 'ClientSecret'

        Write-Log "Successfully retrieved authentication variables from Automation Account"
    }
    catch {
        Write-Log "Failed to retrieve authentication variables: $_" -Type "Error"
        throw
    }

    # Clear any existing connections to prevent token cache issues
    try {
        Disconnect-MgGraph -ErrorAction SilentlyContinue
    }
    catch {
        # Ignore disconnect errors - there may not be an existing connection
    }

    # Authenticate using client secret from Automation Account
    $authSuccess = $false

    # Primary method: PSCredential approach
    try {
        Write-Log "Attempting primary authentication method (PSCredential)..."
        $SecureClientSecret = ConvertTo-SecureString -String $clientSecret -AsPlainText -Force
        $ClientSecretCredential = New-Object -TypeName System.Management.Automation.PSCredential -ArgumentList $appId, $SecureClientSecret
        Connect-MgGraph -TenantId $tenantId -ClientSecretCredential $ClientSecretCredential -NoWelcome -ErrorAction Stop
        Write-Log "Successfully connected to Microsoft Graph using client secret authentication"
        $authSuccess = $true
    }
    catch {
        Write-Log "Primary authentication method failed: $_" -Type "Warning"
        Write-Log "Attempting fallback authentication method (direct token acquisition)..." -Type "Warning"

        # Fallback method: Direct OAuth2 token acquisition via REST API
        try {
            $tokenBody = @{
                Grant_Type    = "client_credentials"
                Scope         = "https://graph.microsoft.com/.default"
                Client_Id     = $appId
                Client_Secret = $clientSecret
            }
            $tokenResponse = Invoke-RestMethod -Uri "https://login.microsoftonline.com/$tenantId/oauth2/v2.0/token" -Method Post -Body $tokenBody -ContentType "application/x-www-form-urlencoded"
            $accessToken = $tokenResponse.access_token

            # Connect with acquired token
            $secureToken = ConvertTo-SecureString -String $accessToken -AsPlainText -Force
            Connect-MgGraph -AccessToken $secureToken -NoWelcome -ErrorAction Stop
            Write-Log "Successfully connected using fallback token acquisition method"
            $authSuccess = $true
        }
        catch {
            Write-Log "Fallback authentication also failed: $_" -Type "Error"
        }
    }

    if (-not $authSuccess) {
        Write-Log "Failed to authenticate with Microsoft Graph using client secret" -Type "Error"
        Write-Log "Troubleshooting steps:" -Type "Error"
        Write-Log "  1. Verify TenantId, AppId, and ClientSecret are correct" -Type "Error"
        Write-Log "  2. Ensure ClientSecret has not expired" -Type "Error"
        Write-Log "  3. Verify the app registration has required Graph API permissions" -Type "Error"
        Write-Log "  4. Check if the ClientSecret value (not ID) is stored in automation variable" -Type "Error"
        throw "Failed to authenticate with Microsoft Graph using client secret"
    }

    # Log module version for troubleshooting
    $graphModule = Get-Module Microsoft.Graph.Authentication -ErrorAction SilentlyContinue
    if ($graphModule) {
        Write-Log "Microsoft.Graph.Authentication version: $($graphModule.Version)"
    }
}
# Use System Managed Identity for authentication (Issue #43 - improved error handling)
elseif ($AuthenticationMethod -eq "SystemManagedIdentity") {
    Write-Log "Using System Managed Identity for authentication"

    # Authenticate using System Managed Identity from Automation Account
    try {
        Connect-MgGraph -Identity -NoWelcome -ErrorAction Stop
        Write-Log "Successfully connected to Microsoft Graph using System Managed Identity"

        # Log module version for troubleshooting
        $graphModule = Get-Module Microsoft.Graph.Authentication -ErrorAction SilentlyContinue
        if ($graphModule) {
            Write-Log "Microsoft.Graph.Authentication version: $($graphModule.Version)"
        }
    }
    catch {
        Write-Log "Failed to connect to Microsoft Graph using System Managed Identity. Error: $_" -Type "Error"
        Write-Log " " -Type "Error"
        Write-Log "Troubleshooting steps for System Managed Identity:" -Type "Error"
        Write-Log "  1. Go to Azure Portal > Automation Account > Identity" -Type "Error"
        Write-Log "  2. Ensure 'System assigned' tab shows Status: On" -Type "Error"
        Write-Log "  3. Click 'Azure role assignments' and verify Graph API permissions:" -Type "Error"
        Write-Log "     - DeviceManagementApps.ReadWrite.All" -Type "Error"
        Write-Log "     - Group.Read.All (if using CopyAssignments)" -Type "Error"
        Write-Log "  4. If permissions were recently added, wait 5-10 minutes for propagation" -Type "Error"
        Write-Log " " -Type "Error"
        Write-Log "To assign permissions via PowerShell:" -Type "Error"
        Write-Log "  Connect-AzAccount" -Type "Error"
        Write-Log "  \$MI = Get-AzADServicePrincipal -DisplayName '<AutomationAccountName>'" -Type "Error"
        Write-Log "  \$GraphApp = Get-AzADServicePrincipal -Filter \"appId eq '00000003-0000-0000-c000-000000000000'\"" -Type "Error"
        Write-Log "  \$Permission = \$GraphApp.AppRole | Where-Object {{\$_.Value -eq 'DeviceManagementApps.ReadWrite.All'}}" -Type "Error"
        Write-Log "  New-AzADServicePrincipalAppRoleAssignment -ServicePrincipalId \$MI.Id -ResourceId \$GraphApp.Id -AppRoleId \$Permission.Id" -Type "Error"
        throw
    }
}
# Use User Assigned Managed Identity for authentication (Issue #43 - improved error handling)
elseif ($AuthenticationMethod -eq "UserAssignedManagedIdentity") {
    Write-Log "Using User Assigned Managed Identity for authentication"

    # Authenticate using User Assigned Managed Identity from Automation Account
    try {
        $appId = Get-AutomationVariable -Name 'AppId'
        if ([string]::IsNullOrWhiteSpace($appId)) {
            throw "AppId automation variable is not set. Required for User Assigned Managed Identity."
        }
        Write-Log "Using Client ID: $appId"

        Connect-MgGraph -Identity -ClientId $appId -NoWelcome -ErrorAction Stop
        Write-Log "Successfully connected to Microsoft Graph using User Assigned Managed Identity"

        # Log module version for troubleshooting
        $graphModule = Get-Module Microsoft.Graph.Authentication -ErrorAction SilentlyContinue
        if ($graphModule) {
            Write-Log "Microsoft.Graph.Authentication version: $($graphModule.Version)"
        }
    }
    catch {
        Write-Log "Failed to connect to Microsoft Graph using User Assigned Managed Identity. Error: $_" -Type "Error"
        Write-Log " " -Type "Error"
        Write-Log "Troubleshooting steps for User Assigned Managed Identity:" -Type "Error"
        Write-Log "  1. Go to Azure Portal > Automation Account > Identity" -Type "Error"
        Write-Log "  2. Switch to 'User assigned' tab" -Type "Error"
        Write-Log "  3. Click 'Add' and select your User Assigned Managed Identity" -Type "Error"
        Write-Log "  4. Ensure the 'AppId' automation variable contains the Client ID of your User Assigned Identity" -Type "Error"
        Write-Log "  5. Verify the User Assigned Identity has Graph API permissions:" -Type "Error"
        Write-Log "     - DeviceManagementApps.ReadWrite.All" -Type "Error"
        Write-Log "     - Group.Read.All (if using CopyAssignments)" -Type "Error"
        Write-Log " " -Type "Error"
        Write-Log "To find the Client ID of your User Assigned Identity:" -Type "Error"
        Write-Log "  Go to Azure Portal > Managed Identities > Select your identity > Overview > Client ID" -Type "Error"
        throw
    }
}

# Check and display the current permissions
$context = Get-MgContext
if ($null -eq $context) {
    Write-Log "Failed to get Graph context - authentication may have failed silently" -Type "Error"
    throw "No active Graph connection. Please verify authentication succeeded."
}
$currentPermissions = $context.Scopes

# Validate required permissions
$missingPermissions = $requiredPermissions | Where-Object { $_ -notin $currentPermissions }
if ($missingPermissions.Count -gt 0) {
    Write-Log "WARNING: Missing required permissions:" -Type "Warning"
    foreach ($permission in $missingPermissions) {
        Write-Log "  - $permission" -Type "Warning"
    }
    Write-Log "Please ensure these permissions are granted to the app registration" -Type "Warning"
    throw "Missing required permissions"
}

Write-Log "All required permissions are present"

# Authentication END

# Import required modules
Import-Module Microsoft.Graph.Authentication

# Keep this helper identical in the standalone CLI and Automation runbook.
# For a GET, test whether to retry. For creation, test whether the outcome is uncertain.
function Test-UploadFailure($Failure, [switch]$Creation) {
    $exception = if ($Failure -is [Exception]) { $Failure } else { $Failure.Exception }
    if ($exception -is [AggregateException] -and $exception.InnerExceptions.Count) {
        # A later refusal cannot rule out an earlier accepted creation.
        if ($Creation) {
            foreach ($attempt in $exception.InnerExceptions) {
                if (Test-UploadFailure $attempt -Creation) { return $true }
            }
            return $false
        }
        return Test-UploadFailure $exception.InnerExceptions[-1]
    }

    $code = $exception.Response.StatusCode
    if (!$code) { $code = $exception.StatusCode }
    if (!$code) { $code = $exception.ResponseStatusCode }
    if ($code -and $code -isnot [Net.HttpStatusCode]) {
        $code = if ([string]$code -match '^\d+$') { $code -as [int] }
                elseif ($code -is [string] -and $code -match '^[a-z][a-z0-9]*$') { $code -as [Net.HttpStatusCode] }
    }
    $message = if ($Failure -is [Exception]) { $exception.Message } else { [string]$Failure }
    if (!$code -and $message -match '\b(?:HTTP(?:/\d\.\d)?|status code(?: does not indicate success)?:)\s*(\d{3})\b') {
        $code = $Matches[1]
    }
    if ($Creation) { return !$code -or [int]$code -in 408,500,502,504 }
    if ($code) { return [int]$code -in 408,429,500,502,503,504 }
    return $exception -is [IO.IOException] -or $exception -is [Net.Http.HttpRequestException] -or $exception -is [Net.WebException] -or
        $exception -is [Net.Sockets.SocketException] -or $exception -is [TimeoutException] -or
        $exception -is [OperationCanceledException] -or $message -match 'Too many retries performed'
}

function Wait-IntuneUpload {
    param(
        [string]$Uri,
        [ValidateSet('Storage','Commit','Publication')][string]$Stage,
        [string]$ExpectedVersion,
        [string]$CommitBody,
        [switch]$LocalFile
    )
    # Commit polling starts only after Graph has accepted the request. As in
    # the web worker, allow extra time only while it is still pending.
    $seconds = switch ($Stage) { Storage { 60 } Commit { 900 } Publication { 300 } }
    $interval = if ($Stage -eq 'Commit') { 10 } else { 5 }
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $retries = 0
    $readFailures = 0
    $lastReadError = $null
    $last = 'unavailable'
    for ($poll = 0; $poll -lt ($seconds / $interval); $poll++) {
        if ($timer.Elapsed.TotalSeconds -ge $seconds) { break }
        if ($Stage -ne 'Publication' -or $poll) { Start-Sleep -Seconds $interval }
        if ($timer.Elapsed.TotalSeconds -ge $seconds) { break }
        try { $status = Invoke-MgGraphRequest -Method GET -Uri $Uri -ErrorAction Stop }
        catch {
            if ($Stage -ne 'Publication') {
                if ($LocalFile -or ++$readFailures -gt 3 -or !(Test-UploadFailure $_)) { throw }
                $lastReadError = [string]$_
                continue
            }
            $last = 'read-back unavailable'
            continue
        }
        if ($timer.Elapsed.TotalSeconds -ge $seconds) { break }
        if ($Stage -eq 'Publication') {
            $last = "$($status.publishingState), committed version '$($status.committedContentVersion)' (expected '$ExpectedVersion')"
            if ($status.publishingState -eq 'published' -and $ExpectedVersion -and
                [string]$status.committedContentVersion -ceq $ExpectedVersion) { return }
            if ($status.publishingState -match 'failed|error|timedout') { break }
            continue
        }

        $readFailures = 0
        $last = [string]$status.uploadState
        if ($Stage -eq 'Storage' -and $last -eq 'azureStorageUriRequestSuccess') {
            if (!$status.azureStorageUri) { throw 'Storage allocation returned no upload URI.' }
            return $status
        }
        if ($Stage -eq 'Commit') {
            if ($last -eq 'commitFileSuccess') {
                if ($status.isCommitted -is [bool] -and !$status.isCommitted) { break }
                return $status
            }
            if ($last -eq 'commitFilePending') { continue }
            if ($timer.Elapsed.TotalSeconds -ge 600 -or ($poll + 1) * $interval -ge 600) { break }
            if ($last -eq 'commitFileFailed') {
                if ($null -ne $status.isCommitted -and ($status.isCommitted -isnot [bool] -or $status.isCommitted)) { break }
                # Only a final observed refusal with an explicit false flag permits cleanup.
                if ($retries -ge 10) {
                    if ($status.isCommitted -is [bool]) { return $status }
                    break
                }
                Invoke-MgGraphRequest -Method POST -Uri "$Uri/commit" -Body $CommitBody -ErrorAction Stop | Out-Null
                $retries++
                continue
            }
        }
        if ($retries -ge 10 -or $last -match 'failed|error|timedout|cancel') { break }
    }
    if ($lastReadError) { $last += ", last read error: $lastReadError" }
    throw "$Stage unresolved at $Uri (last status: $last). Check Intune before retrying."
}

# Encrypts app file using AES encryption for Intune upload
function EncryptFile($sourceFile) {
    function GenerateKey() {
        $aesSp = [System.Security.Cryptography.AesCryptoServiceProvider]::new()
        try {
            $aesSp.GenerateKey()
            return $aesSp.Key
        }
        finally {
            $aesSp.Dispose()
        }
    }

    $targetFile = "$sourceFile.bin"

    # Initialize all disposable objects to $null for proper cleanup in finally block
    $sha256 = $null
    $aes = $null
    $hmac = $null
    $sourceStream = $null
    $targetStream = $null
    $cryptoStream = $null
    $transform = $null

    # Store values needed for return object before cleanup
    $encryptionKey = $null
    $fileDigest = $null
    $initializationVector = $null
    $macValue = $null
    $macKey = $null

    $encryptionCompleted = $false
    try {
        $sha256 = [System.Security.Cryptography.SHA256]::Create()
        $aes = [System.Security.Cryptography.Aes]::Create()
        $aes.Key = GenerateKey
        $hmac = [System.Security.Cryptography.HMACSHA256]::new()
        $hmac.Key = GenerateKey
        $hashLength = $hmac.HashSize / 8

        $sourceStream = [System.IO.File]::OpenRead($sourceFile)
        $sourceSha256 = $sha256.ComputeHash($sourceStream)
        $sourceStream.Seek(0, "Begin") | Out-Null
        $targetStream = [System.IO.File]::Open($targetFile, "CreateNew")
        $appFiles[$targetFile] = $true

        $targetStream.Write((New-Object byte[] $hashLength), 0, $hashLength)
        $targetStream.Write($aes.IV, 0, $aes.IV.Length)
        $transform = $aes.CreateEncryptor()
        $cryptoStream = [System.Security.Cryptography.CryptoStream]::new($targetStream, $transform, "Write")
        $sourceStream.CopyTo($cryptoStream)
        $cryptoStream.FlushFinalBlock()

        $targetStream.Seek($hashLength, "Begin") | Out-Null
        $mac = $hmac.ComputeHash($targetStream)
        $targetStream.Seek(0, "Begin") | Out-Null
        $targetStream.Write($mac, 0, $mac.Length)

        # Store values before cleanup
        $encryptionKey = [System.Convert]::ToBase64String($aes.Key)
        $fileDigest = [System.Convert]::ToBase64String($sourceSha256)
        $initializationVector = [System.Convert]::ToBase64String($aes.IV)
        $macValue = [System.Convert]::ToBase64String($mac)
        $macKey = [System.Convert]::ToBase64String($hmac.Key)
        $encryptionCompleted = $true
    }
    finally {
        # A failed final flush must not leave the source and target handles open.
        $disposeError = $null
        foreach ($resource in $cryptoStream, $targetStream, $sourceStream, $transform, $hmac, $aes, $sha256) {
            if ($null -eq $resource) { continue }
            try { $resource.Dispose() }
            catch { if (!$disposeError) { $disposeError = $_ } }
        }
        # Preserve any error already propagating from encryption.
        if ($encryptionCompleted -and $disposeError) { throw $disposeError }
    }

    return [PSCustomObject][ordered]@{
        encryptionKey        = $encryptionKey
        fileDigest           = $fileDigest
        fileDigestAlgorithm  = "SHA256"
        initializationVector = $initializationVector
        mac                  = $macValue
        macKey               = $macKey
        profileIdentifier    = "ProfileVersion1"
    }
}

# Aggressively clears memory to prevent Azure Automation sandbox suspension (Issue #45)
function Clear-MemoryAggressively {
    # Force garbage collection multiple times for thorough cleanup
    for ($i = 0; $i -lt 3; $i++) {
        [System.GC]::Collect()
        [System.GC]::WaitForPendingFinalizers()
    }

    # Force full blocking collection
    [System.GC]::Collect([System.GC]::MaxGeneration, [System.GCCollectionMode]::Forced, $true, $true)

    # Log memory usage for monitoring
    try {
        $process = Get-Process -Id $PID -ErrorAction SilentlyContinue
        if ($process) {
            $memoryMB = [Math]::Round($process.WorkingSet64 / 1MB, 2)
            Write-Log "Current memory usage: $memoryMB MB"
        }
    }
    catch {
        # Ignore errors when getting process info in Azure Automation
    }
}

# Handles chunked upload of large files to Azure Storage
# Renews the Azure Storage SAS URI for an in-progress upload via the Graph renewUpload
# action. Large uploads outlast the SAS token validity window, which failed blocks with
# a signed expiry error and forced full restarts (Issue #154, Issue #87).
function Request-RenewedSasUri {
    param([string]$fileStatusUri)

    if ([string]::IsNullOrEmpty($fileStatusUri)) {
        Write-Log "No content file status URI available to renew the upload URL." -Type "Warning"
        return $null
    }

    try {
        Invoke-MgGraphRequest -Method POST -Uri "$fileStatusUri/renewUpload" -Body "{}" -ErrorAction Stop | Out-Null
    }
    catch {
        Write-Log "Upload URL renewal request failed: $($_.Exception.Message)" -Type "Warning"
    }

    for ($renewAttempt = 0; $renewAttempt -lt 6; $renewAttempt++) {
        Start-Sleep -Seconds 5
        $renewedStatus = Invoke-MgGraphRequest -Method GET -Uri $fileStatusUri
        if ($renewedStatus.azureStorageUri) {
            return $renewedStatus.azureStorageUri
        }
    }
    return $null
}

function UploadFileToAzureStorage($sasUri, $filepath) {
    try {
        Write-Log "Starting file upload to Azure Storage"
        $fileSize = [Math]::Round((Get-Item -LiteralPath $filepath).Length / 1MB, 2)
        Write-Log "File size: $fileSize MB"

        $blockSize = 8 * 1024 * 1024  # 8 MB block size
        $fileSize = (Get-Item -LiteralPath $filepath).Length
        $totalBlocks = [Math]::Ceiling($fileSize / $blockSize)

        $maxRetries = 3
        $retryCount = 0
        $uploadSuccess = $false
        $lastProgressReport = 0

        # Renew the SAS URI proactively during long uploads so blocks never hit the
        # token expiry window (Issue #154)
        $sasRenewalStopwatch = [System.Diagnostics.Stopwatch]::StartNew()
        $sasRenewalIntervalMinutes = 7

        while (-not $uploadSuccess -and $retryCount -lt $maxRetries) {
            try {
                if ($retryCount -gt 0) {
                    Write-Log "Retry attempt $($retryCount + 1) of $maxRetries" -Type "Warning"
                }
                
                $fileStream = [System.IO.File]::OpenRead($filepath)
                $blockId = 0
                $blockList = [System.Xml.Linq.XDocument]::Parse(@"
<?xml version="1.0" encoding="utf-8"?>
<BlockList></BlockList>
"@)
                
                $blockList.Declaration.Encoding = "utf-8"
                $blockBuffer = [byte[]]::new($blockSize)
                
                while ($bytesRead = $fileStream.Read($blockBuffer, 0, $blockSize)) {
                    # Refresh the SAS URI before it expires so multi-GB uploads survive (Issue #154)
                    if ($sasRenewalStopwatch.Elapsed.TotalMinutes -ge $sasRenewalIntervalMinutes) {
                        $renewedUri = Request-RenewedSasUri $fileStatusUri
                        if ($renewedUri) {
                            $sasUri = $renewedUri
                        }
                        $sasRenewalStopwatch.Restart()
                    }

                    $blockIdBytes = [System.Text.Encoding]::UTF8.GetBytes($blockId.ToString("D6"))
                    $id = [System.Convert]::ToBase64String($blockIdBytes)
                    $blockList.Root.Add([System.Xml.Linq.XElement]::new("Latest", $id))

                    $uploadBlockSuccess = $false
                    $blockRetries = 3
                    while (-not $uploadBlockSuccess -and $blockRetries -gt 0) {
                        try {
                            $blockUri = "$sasUri&comp=block&blockid=$id"
                            Invoke-WebRequest -Method Put $blockUri `
                                -Headers @{"x-ms-blob-type" = "BlockBlob" } `
                                -Body ([byte[]]($blockBuffer[0..$($bytesRead - 1)])) `
                                -ErrorAction Stop | Out-Null

                            $uploadBlockSuccess = $true
                        }
                        catch {
                            $blockRetries--
                            if ($blockRetries -gt 0) {
                                # An expired SAS token is the most common block failure on long
                                # uploads - renew it and retry the same block (Issue #154)
                                if ($_.Exception.Message -match "AuthenticationFailed|Signed expiry time|403") {
                                    Write-Log "Upload token expired. Requesting a new upload URL..." -Type "Warning"
                                    $renewedUri = Request-RenewedSasUri $fileStatusUri
                                    if ($renewedUri) {
                                        $sasUri = $renewedUri
                                        $sasRenewalStopwatch.Restart()
                                    }
                                }
                                Start-Sleep -Seconds 2
                            }
                            else {
                                Write-Log "Failed to upload block. Error: $_" -Type "Error"
                            }
                        }
                    }

                    if (-not $uploadBlockSuccess) {
                        throw "Failed to upload block after multiple retries"
                    }

                    $percentComplete = [Math]::Round(($blockId + 1) / $totalBlocks * 100, 1)
                    # Only log progress at 10% intervals
                    if ($percentComplete - $lastProgressReport -ge 10) {
                        Write-Log "Upload progress: $percentComplete%"
                        $lastProgressReport = [Math]::Floor($percentComplete / 10) * 10
                    }
                    
                    $blockId++
                }
                
                $fileStream.Close()

                Write-Log "Finalizing upload..."
                Invoke-RestMethod -Method Put "$sasUri&comp=blocklist" -Body $blockList | Out-Null
                Write-Log "Installer file transferred. Intune still has to process it."
                
                $uploadSuccess = $true
            }
            catch {
                $retryCount++
                Write-Log "Upload attempt failed: $_" -Type "Error"
                if ($retryCount -lt $maxRetries) {
                    Write-Log "Retrying upload..." -Type "Warning"
                    $renewedUri = Request-RenewedSasUri $fileStatusUri
                    if ($renewedUri) {
                        $sasUri = $renewedUri
                        $sasRenewalStopwatch.Restart()
                        Write-Log "Received new upload URL"
                    }
                    Start-Sleep -Seconds 5
                }
                else {
                    Write-Log "Failed all upload attempts" -Type "Error"
                    throw
                }
            }
            finally {
                if ($fileStream) {
                    $fileStream.Close()
                }
            }
        }
    }
    catch {
        Write-Log "Critical error during upload: $_" -Type "Error"
        throw
    }
}

# Function to get assignments for a specific Intune app
function Get-IntuneAppAssignments {
    param([string]$AppId)

    if ([string]::IsNullOrWhiteSpace($AppId)) { throw 'Missing source app ID.' }
    $uri = "https://graph.microsoft.com/beta/deviceAppManagement/mobileApps/$AppId/assignments"
    # Pages can overlap. Never copy or count an ID twice, or choose between
    # conflicting versions of the same assignment during a paged read.
    $seen = @{}
    $items = foreach ($item in (Get-IntuneAppCollection -Uri $uri).value) {
        if (![string]::IsNullOrWhiteSpace($item.id)) {
            if ($seen.ContainsKey($item.id)) {
                if ((ConvertTo-Json -InputObject $seen[$item.id] -Depth 100 -Compress) -cne
                    (ConvertTo-Json -InputObject $item -Depth 100 -Compress)) {
                    throw "Conflicting versions of assignment $($item.id) in Graph response."
                }
                continue
            }
            $seen[$item.id] = $item
        }
        $item
    }
    return $items
}

function Get-AssignmentSnapshot {
    param($Assignment)

    # Graph returns dictionaries or custom objects. Compare nested settings by
    # value, preserving array order but ignoring property order and annotations.
    function ConvertTo-ComparableSettings {
        param($Value)

        if ($Value -is [System.Collections.IList]) {
            $entries = [object[]]::new($Value.Count)
            for ($index = 0; $index -lt $Value.Count; $index++) {
                $entries[$index] = ConvertTo-ComparableSettings $Value[$index]
            }
            return ,$entries
        }
        if ($Value -is [System.Collections.IDictionary]) { $names = $Value.psbase.Keys }
        elseif ($Value -is [System.Management.Automation.PSCustomObject]) { $names = $Value.PSObject.Properties.Name }
        else { return $Value }

        $result = [ordered]@{}
        foreach ($name in ($names | Sort-Object -CaseSensitive)) {
            if ($name -notlike '*@odata.*') { $result[$name] = ConvertTo-ComparableSettings $Value.$name }
        }
        return $result
    }

    $target = $Assignment.target
    $filterType = $target.deviceAndAppManagementAssignmentFilterType
    $filterId = $target.deviceAndAppManagementAssignmentFilterId
    if ((!$filterType -or $filterType -eq 'none') -and
        ([string]::IsNullOrWhiteSpace($filterId) -or $filterId -eq [guid]::Empty.ToString())) {
        $filterType = $null
        $filterId = $null
    }
    # Only compare the assignment fields that determine its behavior.
    $snapshot = [ordered]@{
        intent = $Assignment.intent
        targetType = $target.'@odata.type'
        groupId = $target.groupId
        filterType = $filterType
        filterId = $filterId
        settingsType = $Assignment.settings.'@odata.type'
        settings = ConvertTo-ComparableSettings $Assignment.settings
    }
    return ConvertTo-Json -InputObject $snapshot -Depth 100 -Compress -ErrorAction Stop
}

function Get-AssignmentFailure($attempt) {
    $code = $attempt.Response.StatusCode
    if (!$code) { $code = $attempt.StatusCode }
    if (!$code) { $code = $attempt.ResponseStatusCode }
    if ($code -is [string] -and $code -match '^[a-z][a-z0-9]*$') { $code = $code -as [Net.HttpStatusCode] }
    $code = $code -as [int]
    if (!$code -and $attempt.Message -match '\b(?:HTTP(?:/\d\.\d)?|status code(?: does not indicate success)?:)\s*(\d{3})\b') {
        $code = [int]$Matches[1]
    }
    if ($code) { return "HTTP $code" }
    return $attempt.GetType().Name
}

function Get-AssignedVersionWarning {
    param($Name, $Assigned, $Latest, $Lists)

    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $Assigned = @($Assigned | Where-Object { ![string]::IsNullOrWhiteSpace($_.id) -and $seen.Add($_.id) })
    if ($Assigned.Count -lt 2) { return }

    $ErrorActionPreference = 'Stop'
    try {
        $confirmed = @(foreach ($entry in $Assigned) {
            if (!$Lists.ContainsKey($entry.id)) {
                $Lists[$entry.id] = @(Get-IntuneAppAssignments -AppId $entry.id)
            }
            if ($Lists[$entry.id].Count) { $entry }
        })
    }
    catch {
        return "${Name}: $($Assigned.Count) versions are marked as assigned in Intune, but their assignments could not be read. $(Get-AssignmentFailure $_.Exception)."
    }
    if ($confirmed.Count -lt 2) { return }

    $remaining = @($confirmed | Sort-Object id)
    $versions = while ($remaining.Count) {
        $entry = if ($Latest.id -in $remaining.id) { $Latest } else { Select-LatestAppRecord $remaining }
        if (!$entry) { $entry = $remaining[0] }
        $version = $entry.primaryBundleVersion
        if ([string]::IsNullOrWhiteSpace($version)) { $version = 'unknown version' }
        "$version (ID $($entry.id))"
        $remaining = @($remaining | Where-Object id -ne $entry.id)
    }
    $message = "${Name}: $($confirmed.Count) versions are assigned in Intune: $($versions -join ', ')."
    $message += ' An earlier move of assignments may be unfinished, or they may be assigned separately on purpose. Compare their assignments in Intune first, then check which version each group should get, and which groups must stay excluded. If you decided to remove assignments from one of these versions, read the README section ''Two versions of an app are assigned'' first. Remove its included groups, all users and all devices before its excluded groups, and only after you checked that nobody who should have the app loses it.'
    return $message + ' While more than one version is assigned, the Runbook does not update this app.'
}

# Retry a complete read so a failed later page cannot leave earlier pages
# in the result. Share the pause budget across all checks for this app.
function Invoke-AssignmentRead {
    param($Move, [scriptblock]$Read, [scriptblock]$BeforeRetry)

    for ($attempt = 0; ; $attempt++) {
        $Move.Mismatch = $null
        try {
            $result = & $Read
            if (!$Move.Mismatch) { return $result }
            if ($attempt -ge 3 -or !$Move.Pauses) { throw $Move.Mismatch }
        }
        catch {
            if ($attempt -ge 3 -or !$Move.Pauses -or !(Test-UploadFailure $_)) { throw }
            $failure = $_
        }
        $Move.Pauses--
        Start-Sleep -Seconds 2
        if ($BeforeRetry) { & $BeforeRetry $failure }
    }
}

function Assert-DestinationAssignments {
    param([string]$NewAppId, [array]$Expected, $Move)

    # Count identical snapshots separately so duplicates cannot hide a missing target.
    $counts = [System.Collections.Generic.Dictionary[string,int]]::new([StringComparer]::Ordinal)
    foreach ($item in $Expected) {
        $key = Get-AssignmentSnapshot $item
        if (!$counts.ContainsKey($key)) { $counts[$key] = 0 }
        $counts[$key]++
    }
    $Move.Verified = $false
    Invoke-AssignmentRead $Move {
        $actual = @(Get-IntuneAppAssignments -AppId $NewAppId)
        $left = [System.Collections.Generic.Dictionary[string,int]]::new($counts, [StringComparer]::Ordinal)
        foreach ($item in $actual) {
            if ([string]::IsNullOrWhiteSpace($item.id) -or !$item.target.'@odata.type' -or
                ($item.target.'@odata.type' -like '*groupAssignmentTarget' -and !$item.target.groupId)) {
                if ($actual.Count -ne $Expected.Count) {
                    throw "Destination app $NewAppId returned $($actual.Count) assignments, expected $($Expected.Count)."
                }
                throw "Destination app $NewAppId did not return the expected assignment set."
            }
            $key = Get-AssignmentSnapshot $item
            if (!$left.ContainsKey($key) -or !$left[$key]) {
                $Move.Mismatch = "Destination app $NewAppId did not return the expected assignment set."
            }
            else { $left[$key]-- }
        }
        if ($actual.Count -ne $Expected.Count) {
            $Move.Mismatch = "Destination app $NewAppId returned $($actual.Count) assignments, expected $($Expected.Count)."
        }
    }
    $Move.Verified = $true
}

function Write-AssignmentMoveDetails {
    param($AppName, $Move, $NewAppId, $PostFailure, $Sent)

    # Read each list once after the move stops, outside its retry budget.
    $ErrorActionPreference = 'Stop'
    try {
        $oldId = $Move.Source.IntuneAppId
        $oldVersion = $Move.Source.AssignmentSourceVersion
        $newVersion = $Move.NewVersion
        if ([string]::IsNullOrWhiteSpace($oldVersion)) { $oldVersion = 'unknown version' }
        if ([string]::IsNullOrWhiteSpace($newVersion)) { $newVersion = 'unknown version' }
        $lists = foreach ($id in $oldId, $NewAppId) {
            try {
                $rows = @(Get-IntuneAppAssignments -AppId $id)
                if (!$rows.Count) { 'empty'; continue }
                $items = foreach ($row in $rows) {
                    $target = $row.target
                    $type = $target.'@odata.type'
                    $filter = $target.deviceAndAppManagementAssignmentFilterType
                    $filterId = $target.deviceAndAppManagementAssignmentFilterId
                    if ($type -isnot [string] -or $row.intent -isnot [string] -or $row.intent -notin 'required','available','uninstall','availableWithoutEnrollment') {
                        'unknown assignment'
                        continue
                    }
                    $label = switch ($type) {
                        '#microsoft.graph.groupAssignmentTarget' { if ($target.groupId -is [string] -and $target.groupId -as [guid]) { "group ID $($target.groupId)" } }
                        '#microsoft.graph.exclusionGroupAssignmentTarget' { if ($target.groupId -is [string] -and $target.groupId -as [guid]) { "excluded group ID $($target.groupId)" } }
                        '#microsoft.graph.allLicensedUsersAssignmentTarget' { 'all users' }
                        '#microsoft.graph.allDevicesAssignmentTarget' { 'all devices' }
                    }
                    if ($filter -in 'include','exclude' -and $filterId -is [string] -and ($filterId -as [guid]) -and $filterId -ne [guid]::Empty.ToString()) {
                        if ($label) { $label += " filter $filter $filterId" }
                    }
                    elseif (($filter -and $filter -ne 'none') -or ($filterId -and $filterId -ne [guid]::Empty.ToString())) {
                        $label = $null
                    }
                    if ($label) { "$($row.intent): $label" } else { 'unknown assignment' }
                }
                $items -join ', '
            }
            catch { 'could not be read' }
        }
        $text = "${AppName}: Lists as read now. Old version $oldVersion (ID $oldId): $($lists[0]). New version $newVersion (ID $NewAppId): $($lists[1])."
        if ($PostFailure) {
            $status = Get-AssignmentFailure $PostFailure.Exception
            if ($status -match '^HTTP 4[0-9]{2}$' -and $status -notin 'HTTP 408','HTTP 429') {
                $groups = @($Sent.target.groupId | Where-Object { $_ -is [string] -and $_ -as [guid] } | Select-Object -Unique)
                $message = "$($PostFailure.Exception.Message) $($PostFailure.ErrorDetails.Message)"
                $named = @($groups | Where-Object { $message -match [regex]::Escape($_) })
                if ($named.Count) {
                    $text += " Intune refused the assignments. The error text the script received contains group ID $($named -join ' and group ID ')."
                }
                else {
                    $text += ' Intune refused the assignments.'
                    if ($groups.Count) { $text += " The error text the script received contains none of the group IDs that were sent: $($groups -join ', ')." }
                }
            }
        }
        if ($lists[0] -ne 'empty') {
            $text += " If you decided to remove assignments from the old version, compare both lists first and check the README section 'Two versions of an app are assigned'. Remove included groups, all users and all devices before excluded groups, and only if the new list is complete."
        }
        $text = $text -replace '[\r\n]+', ' '
    }
    catch { return }
    Write-Warning $text
}

function Set-IntuneAppAssignments {
    param (
        [string]$NewAppId,
        [array]$Assignments,
        [string]$AppType,
        [string]$AppName = $NewAppId,
        $Move = @{ Pauses = 15 }
    )

    $posting = $false
    try {
        if ([string]::IsNullOrWhiteSpace($NewAppId) -or !$Assignments.Count) {
            throw 'Missing destination app ID or assignments.'
        }
        $exclusions = @()
        $inclusions = @()
        foreach ($assignment in $Assignments) {
            $source = $assignment.target
            $type = $source.'@odata.type'
            $target = @{ '@odata.type' = $type }
            $description = "Assignment $($assignment.id) ($($assignment.intent))"
            if ($type -cin '#microsoft.graph.groupAssignmentTarget', '#microsoft.graph.exclusionGroupAssignmentTarget') {
                if ([string]::IsNullOrWhiteSpace($source.groupId)) { throw "$description has no group ID for $type." }
                $target.groupId = $source.groupId
            }
            elseif ($type -cnotin '#microsoft.graph.allLicensedUsersAssignmentTarget', '#microsoft.graph.allDevicesAssignmentTarget') {
                throw "$description has an unsupported or missing target type '$type'."
            }

            $filterType = $source.deviceAndAppManagementAssignmentFilterType
            $filterId = $source.deviceAndAppManagementAssignmentFilterId
            if ($filterType -in 'include', 'exclude' -and ![string]::IsNullOrWhiteSpace($filterId)) {
                $target.deviceAndAppManagementAssignmentFilterType = $filterType
                $target.deviceAndAppManagementAssignmentFilterId = $filterId
            }
            elseif ($filterType -ne 'none' -and ($filterType -or $filterId)) {
                throw "$description has an invalid or incomplete filter '$filterType'."
            }
            if ($AppType -eq 'macOSPkgApp' -and $assignment.intent -eq 'uninstall') {
                throw "$description cannot be copied because PKG apps do not support Uninstall."
            }

            $item = @{
                '@odata.type' = '#microsoft.graph.mobileAppAssignment'
                intent = $assignment.intent
                target = $target
            }
            # Preserve the original settings type. Let Graph reject incompatible settings
            # instead of guessing a PKG/DMG conversion or retrying without settings.
            if ($null -ne $assignment.settings) { $item.settings = $assignment.settings }
            if ($type -eq '#microsoft.graph.exclusionGroupAssignmentTarget') { $exclusions += $item }
            else { $inclusions += $item }
        }

        # assign replaces the entire list on the newly created app. Submit the full
        # scope together so no inclusion is published separately from its exclusions.
        $body = @{ mobileAppAssignments = $exclusions + $inclusions } | ConvertTo-Json -Depth 100 -Compress -ErrorAction Stop
        $uri = "https://graph.microsoft.com/beta/deviceAppManagement/mobileApps/$NewAppId/assign"
        $posting = $true
        Invoke-MgGraphRequest -Method POST -Uri $uri -Body $body -ContentType 'application/json' -ErrorAction Stop | Out-Null
        $posting = $false
        Assert-DestinationAssignments -NewAppId $NewAppId -Expected $Assignments -Move $Move
        return $true
    }
    catch {
        Write-Warning "${AppName}: Could not copy the full set of $($Assignments.Count) assignments. $($_.Exception.Message) Old assignments kept. The next run will not retry because the new version is current. Review both apps and set assignments manually in Intune."
        if ($posting) { $Move.PostFailure = $_ }
        $Move.Sent = $exclusions + $inclusions
        return $false
    }
}

# Function to remove assignments from a specific Intune app
function Remove-IntuneAppAssignments {
    param (
        [string]$OldAppId,
        [array]$AssignmentsToRemove,
        [string]$AppName = $OldAppId,
        [string]$NewAppId,
        $Move = @{ Pauses = 15 }
    )

    if ([string]::IsNullOrEmpty($OldAppId)) {
        Write-Log "Error: Old App ID is required to remove assignments." -Type "Error"
        return
    }

    if ($AssignmentsToRemove -eq $null -or $AssignmentsToRemove.Count -eq 0) {
        Write-Log "ℹ️ No assignments specified for removal." -Type "Info"
        return
    }

    Write-Log "Removing assignments from old app (ID: $OldAppId)..." -Type "Info"
    $removedIds = [System.Collections.Generic.List[string]]::new()
    $alreadyGone = [System.Collections.Generic.List[string]]::new()
    $uncertainDeletes = [System.Collections.Generic.List[string]]::new()
    $issues = [System.Collections.Generic.List[string]]::new()

    # Stop on the first destination failure. Keep the source checks closest
    # to DELETE so a new inclusion can still block removal of an exclusion.
    function Test-DestinationCopy {
        try {
            Assert-DestinationAssignments -NewAppId $NewAppId -Expected $AssignmentsToRemove -Move $Move
            return $true
        }
        catch {
            $issues.Add("Could not verify destination assignments. $($_.Exception.Message) Cleanup stopped. Review both apps manually in Intune.")
            return $false
        }
    }

    function Test-CopiedAssignment {
        param($Item)

        if ([string]::IsNullOrWhiteSpace($item.id)) {
            $issues.Add('Cannot remove an assignment without an ID.')
            return $false
        }
        $uri = "https://graph.microsoft.com/beta/deviceAppManagement/mobileApps/$OldAppId/assignments/$($item.id)"
        # A PATCH can change the assignment without changing its ID. This
        # check narrows the race but cannot prevent edits between GET and DELETE.
        try {
            $copied = Get-AssignmentSnapshot $item
            $current = Invoke-AssignmentRead $Move {
                Invoke-MgGraphRequest -Method GET -Uri $uri -ErrorAction Stop
            } -BeforeRetry {
                Assert-DestinationAssignments -NewAppId $NewAppId -Expected $AssignmentsToRemove -Move $Move
            }
            if ($current.id -ne $item.id) { throw 'Unexpected assignment ID in response.' }
            if (![string]::Equals($copied, (Get-AssignmentSnapshot $current), [StringComparison]::Ordinal)) {
                if ($item.target.'@odata.type' -eq $exclusionType -and $current.target.'@odata.type' -ne $exclusionType) {
                    $noLongerExcluded.Add($item.id)
                }
                $issues.Add("Assignment $($item.id) changed after the copy and was not deleted.")
                return $false
            }
        }
        catch {
            if (!$Move.Verified) {
                $issues.Add("Could not verify destination assignments. $($_.Exception.Message) Cleanup stopped. Review both apps manually in Intune.")
                return $false
            }
            if ($_.Exception.Response.StatusCode -eq 404 -or $_.Exception.StatusCode -eq 404 -or $_.Exception.ResponseStatusCode -eq 404) {
                $alreadyGone.Add($item.id)
                $issues.Add("Assignment $($item.id) was already removed from the old app. The new app still has the copy.")
            }
            else {
                $issues.Add("Could not verify assignment $($item.id). $($_.Exception.Message)")
            }
            return $false
        }
        return $true
    }

    function Remove-VerifiedAssignment {
        param($Item)

        $uri = "https://graph.microsoft.com/beta/deviceAppManagement/mobileApps/$OldAppId/assignments/$($item.id)"
        try {
            Invoke-MgGraphRequest -Method DELETE -Uri $uri -ErrorAction Stop | Out-Null
            $removedIds.Add($item.id)
        }
        catch {
            $code = $_.Exception.Response.StatusCode
            if (!$code) { $code = $_.Exception.StatusCode }
            if (!$code) { $code = $_.Exception.ResponseStatusCode }
            if ($code -and [int]$code -ge 400 -and [int]$code -lt 500 -and [int]$code -notin 404, 408) {
                $issues.Add("Could not remove assignment $($item.id). $($_.Exception.Message)")
            }
            else {
                $uncertainDeletes.Add($item.id)
                $issues.Add("DELETE response uncertain for assignment $($item.id). $($_.Exception.Message)")
            }
        }
    }

    $exclusionType = '#microsoft.graph.exclusionGroupAssignmentTarget'
    $inclusions = @($AssignmentsToRemove | Where-Object { $_.target.'@odata.type' -ne $exclusionType })
    $exclusions = @($AssignmentsToRemove | Where-Object { $_.target.'@odata.type' -eq $exclusionType })
    $noLongerExcluded = [System.Collections.Generic.List[string]]::new()
    foreach ($inclusion in $inclusions) {
        if (!(Test-DestinationCopy)) { break }
        if (Test-CopiedAssignment $inclusion) { Remove-VerifiedAssignment $inclusion }
        if (!$Move.Verified) { break }
    }
    $inclusionsRemoved = $removedIds.Count -eq $inclusions.Count

    # Check after inclusions even if no exclusions were copied. For each
    # exclusion, follow its individual check with a fresh list before DELETE.
    # A failed read must leave the last confirmed counts intact.
    $remaining = $null
    $exclusion = $null
    $deletedExclusions = 0
    $uncopiedCount = 0
    do {
        try {
            $live = @(Invoke-AssignmentRead $Move { Get-IntuneAppAssignments -AppId $OldAppId } -BeforeRetry {
                if ($null -ne $exclusion) {
                    Assert-DestinationAssignments -NewAppId $NewAppId -Expected $AssignmentsToRemove -Move $Move
                    if (!(Test-CopiedAssignment $exclusion)) { throw $args[0] }
                }
            })
        }
        catch {
            $issues.Add("Could not verify remaining assignments. $($_.Exception.Message)")
            break
        }

        $remaining = $live
        $uncopied = @($live | Where-Object { [string]::IsNullOrWhiteSpace($_.id) -or $_.id -notin $AssignmentsToRemove.id })
        $uncopiedCount = [Math]::Max($uncopiedCount, $uncopied.Count)
        if (!$inclusionsRemoved) { break }
        $liveInclusions = @($live | Where-Object { $_.target.'@odata.type' -ne $exclusionType })
        if ($liveInclusions.Count) {
            $issues.Add('Intune still lists an inclusion on the old app. Exclusion cleanup stopped.')
            break
        }
        if ($null -ne $exclusion) {
            $listed = $live | Where-Object { $_.id -eq $exclusion.id }
            if (!$listed) {
                $issues.Add("Assignment $($exclusion.id) was already removed from the old app. The new app still has the copy.")
                break
            }
            if (![string]::Equals((Get-AssignmentSnapshot $exclusion), (Get-AssignmentSnapshot $listed), [StringComparison]::Ordinal)) {
                $issues.Add("Assignment $($exclusion.id) changed after the copy and was not deleted.")
                break
            }
            Remove-VerifiedAssignment $exclusion
            if (!$removedIds.Contains($exclusion.id)) { break }
            $deletedExclusions++
            $remaining = @($live | Where-Object { $_.id -ne $exclusion.id })
        }

        if ($deletedExclusions -eq $exclusions.Count) { break }
        if (!(Test-DestinationCopy)) { break }
        $exclusion = $exclusions[$deletedExclusions]
        if (!(Test-CopiedAssignment $exclusion)) {
            if ($alreadyGone.Contains($exclusion.id)) {
                $remaining = @($remaining | Where-Object { $_.id -ne $exclusion.id })
            }
            break
        }
    } while ($true)

    # The mandatory read after inclusions already checks their DELETE results.
    # An exclusion DELETE happens after that read and needs its own check.
    if ($uncertainDeletes.Count -and $inclusionsRemoved) {
        try {
            $remaining = @(Invoke-AssignmentRead $Move { Get-IntuneAppAssignments -AppId $OldAppId })
        }
        catch {
            $remaining = $null
            $issues.Add("Could not verify remaining assignments. $($_.Exception.Message)")
        }
    }
    foreach ($id in $uncertainDeletes) {
        if ($null -eq $remaining) { $issues.Add("Assignment ${id}: state unknown.") }
        elseif ($id -in $remaining.id) { $issues.Add("Assignment ${id}: still present.") }
        else {
            $issues.Add("Assignment ${id}: confirmed absent.")
            if ($id -in $exclusions.id) { $deletedExclusions++ }
        }
    }

    if ($uncopiedCount) {
        $issues.Add("$uncopiedCount assignment(s) were not copied. Set missing assignments manually in Intune. The next run will not retry because the new version is current.")
    }
    if ($removedIds.Count) {
        Write-Log "Intune accepted $($removedIds.Count) assignment deletion(s) on the old app." -Type "Info"
    }
    if ($issues.Count) {
        $script:assignmentWarnings += $AppName
        $status = "Review the old app ($OldAppId) in Intune."
        if ($null -ne $remaining) {
            $count = $remaining.Count
            $status = if ($count -eq 1) { '1 assignment remains' } else { "$count assignments remain" }
            $status += " on the old app ($OldAppId). Review both apps in Intune."
            if ($exclusions.Count -and ($count -or $deletedExclusions)) {
                $kept = @($remaining | Where-Object {
                    $_.target.'@odata.type' -eq $exclusionType -and $_.id -notin $noLongerExcluded
                }).Count
                if ($count) { $issues.Add("Exclusions kept: $kept, deleted: $deletedExclusions.") }
                else { $issues.Add("Exclusions deleted: $deletedExclusions.") }
                if ($deletedExclusions) { $issues.Add('Check whether the deleted exclusions need to be restored.') }
            }
        }
        elseif ($uncertainDeletes.Count -and $inclusionsRemoved) {
            $issues.Add('Exclusion cleanup stopped. Check which exclusions need to be restored.')
        }
        elseif ($exclusions.Count -eq 1) {
            $issues.Add('Skipped the copied exclusion. No exclusions were deleted.')
        }
        elseif ($exclusions.Count) {
            $issues.Add("Skipped all $($exclusions.Count) copied exclusions. No exclusions were deleted.")
        }
        Write-Warning "${AppName}: $status $($issues -join ' ')"
        Write-AssignmentMoveDetails $AppName $Move $NewAppId
    }
}

function Add-IntuneAppLogo {
    param (
        [string]$appId,
        [string]$appName,
        [string]$appType,
        [string]$localLogoPath = $null,
        [string]$workingDirectory
    )

    Write-Log "Adding app logo..." -Type "Info"
    
    try {
        $tempLogoPath = $null

        if ($localLogoPath -and (Test-Path -LiteralPath $localLogoPath)) {
            # Use the provided local logo file
            $tempLogoPath = $localLogoPath
            Write-Log "Using local logo file: $localLogoPath" -Type "Info"
        }
        else {
            # Try to download from repository
            $logoFileName = $appName.ToLower().Replace(" ", "_") + ".png"
            $logoUrl = "https://raw.githubusercontent.com/ugurkocde/IntuneBrew/main/Logos/$logoFileName"
            Write-Log "Downloading logo from: $logoUrl" -Type "Info"
            
            # Download the logo
            $tempLogoPath = Join-Path $workingDirectory "temp_logo.png"
            try {
                New-AppDownload $tempLogoPath
                Invoke-WebRequest -Uri $logoUrl -OutFile $tempLogoPath -ErrorAction Stop
            }
            catch {
                Write-Log "⚠️ Could not download logo from repository. Error: $_" -Type "Warning"
                return
            }
        }

        if (-not $tempLogoPath -or -not (Test-Path -LiteralPath $tempLogoPath)) {
            Write-Log "⚠️ No valid logo file available" -Type "Warning"
            return
        }

        # Convert the logo to base64
        $logoContent = [System.Convert]::ToBase64String([System.IO.File]::ReadAllBytes($tempLogoPath))

        # Prepare the request body
        $logoBody = @{
            "@odata.type" = "#microsoft.graph.mimeContent"
            "type"        = "image/png"
            "value"       = $logoContent
        }

        # Update the app with the logo
        $logoUri = "https://graph.microsoft.com/beta/deviceAppManagement/mobileApps/$appId"
        $updateBody = @{
            "@odata.type" = "#microsoft.graph.$appType"
            "largeIcon"   = $logoBody
        }

        Invoke-MgGraphRequest -Method PATCH -Uri $logoUri -Body ($updateBody | ConvertTo-Json -Depth 10) -ErrorAction Stop
        Write-Log "✅ Logo added successfully" -Type "Info"
    }
    catch {
        Write-Log "⚠️ Warning: Could not add app logo. Error: $_" -Type "Warning"
    }
}

# Fetch supported apps from GitHub repository
$supportedAppsUrl = "https://raw.githubusercontent.com/ugurkocde/IntuneBrew/refs/heads/main/supported_apps.json"
$githubJsonUrls = @()

try {
    # Fetch the supported apps JSON
    $supportedApps = Invoke-RestMethod -Uri $supportedAppsUrl -Method Get
    
    # Get all apps for checking updates
    Write-Log "Checking existing Intune applications for available updates..." -Type "Info"
    $githubJsonUrls = $supportedApps.PSObject.Properties.Value
    
    if ($githubJsonUrls.Count -eq 0) {
        Write-Log "No applications found to check. Exiting..." -Type "Error"
        exit
    }
}
catch {
    Write-Log "Error fetching supported apps list: $_" -Type "Error"
    exit
}

# Core Functions

# Fetches app information from GitHub JSON file
function Get-GitHubAppInfo {
    param(
        [string]$jsonUrl
    )

    if ([string]::IsNullOrEmpty($jsonUrl)) {
        Write-Log "Error: Empty or null JSON URL provided." -Type "Verbose"
        return $null
    }

    try {
        $timeouts = @{ TimeoutSec = 30 }
        if ($PSVersionTable.PSVersion -ge [version]'7.4') { $timeouts.OperationTimeoutSeconds = 30 }
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            try {
                $response = Invoke-RestMethod -Uri $jsonUrl -Method Get @timeouts -ErrorAction Stop
                break
            }
            catch {
                $status = [int]$_.Exception.Response.StatusCode
                if ($attempt -eq 3 -or ($status -and $status -notin 408,429 -and $status -lt 500)) { throw }
                Start-Sleep -Seconds $attempt
            }
        }
        return @{
            name        = $response.name
            description = $response.description
            version     = $response.version
            url         = $response.url
            bundleId    = $response.bundleId
            homepage    = $response.homepage
            fileName    = $response.fileName
            sha         = $response.sha
        }
    }
    catch {
        Write-Log "Error fetching app info from GitHub URL: $jsonUrl" -Type "Verbose"
        Write-Log "Error details: $_" -Type "Verbose"
        return $null
    }
}

# Downloads app installer file with progress indication
function Download-AppFile($url, $fileName, $expectedHash, $workingDirectory) {
    # Flatten catalog names such as Eclipse C/C++, but reject paths and traversal.
    if ($fileName -isnot [string] -or $fileName -match '(^|/)\.{0,2}(/|$)') {
        throw 'The installer filename must be a basename.'
    }
    $leaf = $fileName.Replace('/', '-')
    if ([string]::IsNullOrWhiteSpace($leaf) -or $leaf -match '[\\*?"<>|\x00-\x1f]|[. ]$' -or
        $leaf.Contains('::') -or ([IO.Path]::DirectorySeparatorChar -eq '\' -and
            ($leaf.Contains(':') -or $leaf -match '^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\.|$)'))) {
        throw 'The installer filename must be a basename.'
    }
    $outputPath = [IO.Path]::Combine($workingDirectory, $leaf)
    
    # Get file size before downloading
    try {
        $response = Invoke-WebRequest -Uri $url -Method Head
        $fileSize = [math]::Round(($response.Headers.'Content-Length' / 1MB), 2)
        Write-Log "Downloading the app file ($fileSize MB) to $outputPath..." -Type "Verbose"
    }
    catch {
        Write-Log "Downloading the app file to $outputPath..." -Type "Verbose"
    }
    
    $ProgressPreference = 'SilentlyContinue'
    New-AppDownload $outputPath
    Invoke-WebRequest -Uri $url -OutFile $outputPath -ErrorAction Stop

    Write-Log "✅ Download complete" -Type "Verbose"
    
    # Validate file integrity using SHA256 hash
    Write-Log "`n🔐 Validating file integrity..." -Type "Verbose"
    
    # Validate expected hash format
    if ([string]::IsNullOrWhiteSpace($expectedHash)) {
        Write-Log "❌ Error: No SHA256 hash provided in the app manifest" -Type "Verbose"
        throw "SHA256 hash validation failed - No hash provided in app manifest"
    }
    
    Write-Log "   • Verifying the downloaded file matches the expected SHA256 hash" -Type "Verbose"
    Write-Log "   • This ensures the file hasn't been corrupted or tampered with" -Type "Verbose"
    Write-Log "   " -Type "Verbose"
    Write-Log "   • Expected hash: $expectedHash" -Type "Verbose"
    Write-Log "   • Calculating file hash..." -Type "Verbose"
    $fileHash = Get-FileHash -LiteralPath $outputPath -Algorithm SHA256
    Write-Log "   • Actual hash: $($fileHash.Hash)" -Type "Verbose"
    
    # Case-insensitive comparison of the hashes
    $expectedHashNormalized = $expectedHash.Trim().ToLower()
    $actualHashNormalized = $fileHash.Hash.Trim().ToLower()
    
    if ($actualHashNormalized -eq $expectedHashNormalized) {
        Write-Log "`n✅ Security check passed - File integrity verified" -Type "Verbose"
        Write-Log "   • The SHA256 hash of the downloaded file matches the expected value" -Type "Verbose"
        Write-Log "   • This confirms the file is authentic and hasn't been modified" -Type "Verbose"
        return $outputPath
    }
    else {
        Write-Log "`n❌ Security check failed - File integrity validation error!" -Type "Verbose"
        Write-Log "`n" -Type "Verbose"
        throw "Security validation failed - SHA256 hash of the downloaded file does not match the expected value"
    }
}

# Validates GitHub URL format for security
function Is-ValidUrl {
    param (
        [string]$url
    )

    if ($url -match "^https://raw.githubusercontent.com/ugurkocde/IntuneBrew/main/Apps/.*\.json$") {
        return $true
    }
    else {
        Write-Log "Invalid URL format: $url" -Type "Verbose"
        return $false
    }
}

# Retrieves and compares app versions between Intune and GitHub
# Compares two dotted version strings segment by segment. PowerShell's [Version] type
# only supports four segments, which breaks five-part versions like Corretto's
# 21.0.8.9.1 (Issue #168). Returns a negative number, zero, or a positive number.
function Compare-VersionSegments {
    param(
        [string]$VersionA,
        [string]$VersionB
    )

    $partsA = $VersionA -split '\.'
    $partsB = $VersionB -split '\.'
    $maxLength = [Math]::Max($partsA.Length, $partsB.Length)

    for ($i = 0; $i -lt $maxLength; $i++) {
        $segmentA = if ($i -lt $partsA.Length) { $partsA[$i].Trim() } else { "0" }
        $segmentB = if ($i -lt $partsB.Length) { $partsB[$i].Trim() } else { "0" }

        $numA = [int64]0
        $numB = [int64]0
        $isNumA = [int64]::TryParse($segmentA, [ref]$numA)
        $isNumB = [int64]::TryParse($segmentB, [ref]$numB)

        if ($isNumA -and $isNumB) {
            if ($numA -gt $numB) { return 1 }
            if ($numA -lt $numB) { return -1 }
        }
        else {
            $stringComparison = [string]::Compare($segmentA, $segmentB, $true)
            if ($stringComparison -ne 0) { return $stringComparison }
        }
    }
    return 0
}

# Parse only canonical Unraid release/revision detection text.
function ConvertTo-UnraidRevisionVersion {
    param([string]$Version)

    $match = [regex]::Match($Version, '^v((?:0|[1-9][0-9]{0,8})(?:\.(?:0|[1-9][0-9]{0,8})){3})-unraid\.((?:0|[1-9][0-9]{0,8}))\z')
    if (-not $match.Success) { return $null }
    # Windows PowerShell may not have loaded the built-in numeric assembly yet.
    if (-not ('System.Numerics.BigInteger' -as [type])) {
        Add-Type -AssemblyName 'System.Numerics, Version=4.0.0.0, Culture=neutral, PublicKeyToken=b77a5c561934e089' -ErrorAction Stop
    }
    $release = [System.Numerics.BigInteger[]]@(
        foreach ($part in ($match.Groups[1].Value -split '\.')) {
            [System.Numerics.BigInteger]::Parse($part, [Globalization.NumberStyles]::None, [Globalization.CultureInfo]::InvariantCulture)
        }
    )
    $build = [System.Numerics.BigInteger]::Zero
    if ($match.Groups[2].Success) {
        $build = [System.Numerics.BigInteger]::Parse($match.Groups[2].Value, [Globalization.NumberStyles]::None, [Globalization.CultureInfo]::InvariantCulture)
    }
    return [pscustomobject]@{ Release = $release; Build = $build; HasBuild = $true }
}

# Parse only plain numeric releases and optional Apple bundle builds.
function ConvertTo-NumericBundleVersion {
    param([string]$Version)

    $match = [regex]::Match($Version, '^([0-9]+(?:\.[0-9]+)+)(?:\+([0-9]+))?\z')
    if (-not $match.Success) { return $null }
    # Windows PowerShell may not have loaded the built-in numeric assembly yet.
    if (-not ('System.Numerics.BigInteger' -as [type])) {
        Add-Type -AssemblyName 'System.Numerics, Version=4.0.0.0, Culture=neutral, PublicKeyToken=b77a5c561934e089' -ErrorAction Stop
    }
    $release = [System.Numerics.BigInteger[]]@(
        foreach ($part in ($match.Groups[1].Value -split '\.')) {
            [System.Numerics.BigInteger]::Parse($part, [Globalization.NumberStyles]::None, [Globalization.CultureInfo]::InvariantCulture)
        }
    )
    $build = [System.Numerics.BigInteger]::Zero
    if ($match.Groups[2].Success) {
        $build = [System.Numerics.BigInteger]::Parse($match.Groups[2].Value, [Globalization.NumberStyles]::None, [Globalization.CultureInfo]::InvariantCulture)
    }
    return [pscustomobject]@{ Release = $release; Build = $build; HasBuild = $match.Groups[2].Success }
}

# Arguments are parsed numeric release/build records; policy opt-outs stay in the updater.
function Compare-NumericBundleVersion {
    param($Left, $Right)

    for ($i = 0; $i -lt [Math]::Max($Left.Release.Count, $Right.Release.Count); $i++) {
        $a = if ($i -lt $Left.Release.Count) { $Left.Release[$i] } else { [System.Numerics.BigInteger]::Zero }
        $b = if ($i -lt $Right.Release.Count) { $Right.Release[$i] } else { [System.Numerics.BigInteger]::Zero }
        $comparison = $a.CompareTo($b)
        if ($comparison -ne 0) { return $comparison }
    }
    return $Left.Build.CompareTo($Right.Build)
}

# Numeric +N groups use exact updater order; canonical stable.N groups refine only legacy ties.
function Select-LatestAppRecord {
    param([object[]]$Apps, [switch]$RequireUnique)

    if ($null -eq $Apps -or $Apps.Count -eq 0) { return $null }
    # Never use Graph order, IDs or a lossy display sort to select a mutation target.
    # All competing publications must share a proven version ordering.
    if ($RequireUnique -and $Apps.Count -gt 1) {
        $family = $null; $best = $null; $tied = $false
        foreach ($app in $Apps) {
            $raw = [string]$app.primaryBundleVersion
            if ($raw -notmatch '[1-9]') { return $null }
            $version = ConvertTo-UnraidRevisionVersion $raw
            if ($version) { $kind = 'unraid' }
            elseif ($raw -cmatch '^([0-9]+\.[0-9]+\.[0-9]+)-stable\.([0-9]+)\z') {
                $kind = 'stable'
                $version = ConvertTo-NumericBundleVersion ($Matches[1] + '+' + $Matches[2])
            }
            else {
                $kind = 'numeric'
                if ($raw -cmatch '^[0-9]+\z') { $raw += '.0' }
                $version = ConvertTo-NumericBundleVersion $raw
            }
            if (!$version -or ($family -and $kind -ne $family)) { return $null }
            $family = $kind
            $order = if ($best) { Compare-NumericBundleVersion $version $best } else { 1 }
            if ($order -gt 0) {
                $best = $version; $winner = $app; $tied = $false
            }
            elseif ($order -eq 0) { $tied = $true }
        }
        if ($tied) { return $null }
        return $winner
    }
    $Apps = @($Apps | Where-Object {
        $_.primaryBundleVersion -match '[1-9]' -and $_.primaryBundleVersion -match '^\s*[vV]?\d'
    })
    if (!$Apps.Count) { return $null }
    # Only a wholly canonical Unraid group changes the legacy selection path.
    $unraidVersions = [Collections.Generic.List[object]]::new()
    foreach ($app in $Apps) {
        $version = ConvertTo-UnraidRevisionVersion $app.primaryBundleVersion
        if ($null -eq $version) { break }
        $unraidVersions.Add($version)
    }
    if ($unraidVersions.Count -eq $Apps.Count) {
        $best = 0
        for ($i = 1; $i -lt $Apps.Count; $i++) {
            if ((Compare-NumericBundleVersion $unraidVersions[$i] $unraidVersions[$best]) -gt 0) { $best = $i }
        }
        return $Apps[$best]
    }
    $versions = [Collections.Generic.List[object]]::new()
    $hasBuild = $false
    foreach ($app in $Apps) {
        $version = ConvertTo-NumericBundleVersion $app.primaryBundleVersion
        if ($null -eq $version) { break }
        $versions.Add($version)
        $hasBuild = $hasBuild -or $version.HasBuild
    }
    if ($versions.Count -eq $Apps.Count -and $hasBuild) {
        $best = 0
        for ($i = 1; $i -lt $Apps.Count; $i++) {
            if ((Compare-NumericBundleVersion $versions[$i] $versions[$best]) -gt 0) { $best = $i }
        }
        return $Apps[$best]
    }
    $latest = $Apps | Sort-Object -Property @{Expression = { Convert-VersionToSortable $_.primaryBundleVersion } } -Descending | Select-Object -First 1
    # Only a wholly canonical stable.N group may refine a legacy sortable-key tie.
    $component = '(?:0|[1-9][0-9]{0,8})'
    $stablePattern = '^' + $component + '\.' + $component + '\.' + $component + '-stable\.(' + $component + ')\z'
    if ([string]$latest.primaryBundleVersion -cnotmatch $stablePattern) { return $latest }
    $best = $latest; $bestOrdinal = [int]$Matches[1]
    $latestKey = Convert-VersionToSortable $latest.primaryBundleVersion
    foreach ($app in $Apps) {
        if ((Convert-VersionToSortable $app.primaryBundleVersion) -cne $latestKey) { continue }
        if ([string]$app.primaryBundleVersion -cnotmatch $stablePattern) { return $latest }
        $ordinal = [int]$Matches[1]
        if ($ordinal -gt $bestOrdinal) { $best = $app; $bestOrdinal = $ordinal }
    }
    return $best
}

# Converts a version string into a zero-padded form so string sorting matches
# numeric version ordering regardless of segment count (Issue #168)
function Convert-VersionToSortable {
    param([string]$Version)

    $segments = ($Version -replace '-.*$' -replace '\s*\(.*\)$', '') -split '[.,]'
    $padded = foreach ($segment in $segments) {
        $num = [int64]0
        if ([int64]::TryParse($segment.Trim(), [ref]$num)) { $num.ToString("D12") } else { $segment }
    }
    return ($padded -join '.')
}

# Only proven release decorations map to the numeric CVE release; ranges remain numeric.
function Get-CveComparableVersion {
    param([string]$Version)
    if ($Version -cmatch '^[0-9]+(?:\.[0-9]+)*\z') { return $Version }
    $component = '(?:0|[1-9][0-9]{0,8})'
    if ($Version -cmatch ('^(' + $component + '(?:\.' + $component + ')+)\(([0-9A-F]{4})\)\z')) {
        $release = $Matches[1]; $build = $Matches[2]
        if ($build -cmatch '[A-F]') { return $release }
        return $null
    }
    if ($Version -cmatch ('^(' + $component + '\.' + $component + '\.' + $component + ')-stable\.' + $component + '\z')) {
        return $Matches[1]
    }
    return $null
}

# Shared schema validation; missing datasets are handled by each caller's data source.
function ConvertTo-CveDataset {
    param($Dataset)
    if (($Dataset -isnot [System.Collections.IDictionary] -and $Dataset -isnot [pscustomobject]) -or
        $Dataset.vulnerabilities -isnot [array]) { throw 'Malformed CVE dataset.' }
    foreach ($item in $Dataset.vulnerabilities) {
        if (($item -isnot [System.Collections.IDictionary] -and $item -isnot [pscustomobject]) -or
            $item.cve_id -isnot [string] -or [string]::IsNullOrWhiteSpace($item.cve_id)) {
            throw 'Malformed CVE record.'
        }
        if ($null -ne $item.severity -and ($item.severity -isnot [string] -or
            $item.severity -cnotin @('', 'LOW', 'MEDIUM', 'HIGH', 'CRITICAL'))) { throw 'Malformed CVE severity.' }
        $hasKev = if ($item -is [System.Collections.IDictionary]) { $item.Contains('is_kev') }
            else { $null -ne $item.PSObject.Properties['is_kev'] }
        if ($hasKev -and $item.is_kev -isnot [bool]) { throw 'Malformed CVE KEV flag.' }
    }
    return $Dataset
}

function Test-CveVersionAffected {
    param([string]$Version, $Vulnerability)
    $Version = Get-CveComparableVersion $Version
    $start = [string]$Vulnerability.affected_version_start
    $end = [string]$Vulnerability.affected_version_end
    $fixed = [string]$Vulnerability.fixed_version
    if (-not ($start -or $end -or $fixed) -or [string]::IsNullOrEmpty($Version)) { return $null }
    foreach ($bound in @($start, $end, $fixed)) {
        if ($bound -and $bound -notmatch '^\d+(\.\d+)*$') { return $null }
    }
    if ($start -and $Vulnerability.affected_version_start_type -notin @('including', 'excluding')) { return $null }
    if ($end -and $Vulnerability.affected_version_end_type -notin @('including', 'excluding')) { return $null }
    $upper = if ($end) { $end } else { $fixed }
    if ($start -and $upper) {
        $rangeOrder = Compare-VersionSegments $start $upper
        if ($rangeOrder -gt 0 -or ($rangeOrder -eq 0 -and
            (-not $end -or $Vulnerability.affected_version_start_type -ne 'including' -or $Vulnerability.affected_version_end_type -ne 'including'))) { return $null }
    }
    if ($start) {
        $comparison = Compare-VersionSegments $Version $start
        if ($comparison -lt 0 -or ($comparison -eq 0 -and $Vulnerability.affected_version_start_type -eq 'excluding')) { return $false }
    }
    if ($upper) {
        $comparison = Compare-VersionSegments $Version $upper
        $exclusive = -not $end -or $Vulnerability.affected_version_end_type -eq 'excluding'
        if ($comparison -gt 0 -or ($comparison -eq 0 -and $exclusive)) { return $false }
    }
    return $true
}

function Get-CveUpdateImpact {
    param([string]$CurrentVersion, [string]$TargetVersion, [object[]]$Vulnerabilities,
        [ValidateSet('None', 'Medium', 'High', 'Critical')][string]$HoldLevel = 'None', [switch]$IgnoreHold)
    $severityRanks = @{ LOW = 1; MEDIUM = 2; HIGH = 3; CRITICAL = 4 }
    $records = @($Vulnerabilities | Where-Object { $null -ne $_ } | ForEach-Object {
        $current = Test-CveVersionAffected -Version $CurrentVersion -Vulnerability $_
        $target = Test-CveVersionAffected -Version $TargetVersion -Vulnerability $_
        $classification = if ($null -eq $current -or $null -eq $target) { 'Indeterminate' }
            elseif ($current -and -not $target) { 'Fixed' }
            elseif ($current -and $target) { 'Persists' }
            elseif (-not $current -and $target) { 'Introduced' }
            else { 'NotRelevant' }
        $hold = $classification -eq 'Introduced' -and $HoldLevel -ne 'None' -and -not $IgnoreHold -and
            ($_.is_kev -eq $true -or $severityRanks[[string]$_.severity] -ge $severityRanks[$HoldLevel])
        [PSCustomObject]@{ Classification = $classification; Vulnerability = $_; Hold = [bool]$hold }
    })
    return [PSCustomObject]@{ Records = $records; Held = [bool]@($records | Where-Object Hold).Count }
}

# The stream reader is independently testable without making a network request.
function Read-BoundedCveContent {
    param([IO.Stream]$Stream, [Threading.CancellationToken]$CancellationToken,
        [ValidateRange(1, 2147483647)][int]$TimeoutMilliseconds = 20000,
        [Diagnostics.Stopwatch]$RequestTimer = [Diagnostics.Stopwatch]::StartNew())
    $body = [IO.MemoryStream]::new()
    try {
        $buffer = [byte[]]::new(8192)
        while ($true) {
            $read = $Stream.ReadAsync($buffer, 0, $buffer.Length, $CancellationToken)
            $remaining = $TimeoutMilliseconds - $RequestTimer.ElapsedMilliseconds
            # .NET Framework can leave an in-flight read pending after token cancellation.
            if ($remaining -le 0 -or -not $read.Wait([int]$remaining)) {
                # The transport disposes the stream and response. Observe any late fault with
                # a managed delegate so completion does not need a PowerShell runspace.
                $task = [Linq.Expressions.Expression]::Parameter([Threading.Tasks.Task], 'task')
                $fault = [Linq.Expressions.Expression]::Property($task, 'Exception')
                $observeFault = [Linq.Expressions.Expression]::Lambda([Action[Threading.Tasks.Task]], $fault, $task).Compile()
                $null = $read.ContinueWith($observeFault, [Threading.CancellationToken]::None,
                    [Threading.Tasks.TaskContinuationOptions]'OnlyOnFaulted, ExecuteSynchronously', [Threading.Tasks.TaskScheduler]::Default)
                throw [TimeoutException]::new('CVE response body read timed out.')
            }
            $count = $read.GetAwaiter().GetResult()
            if ($count -eq 0) { break }
            if ($body.Length + $count -gt 16MB) { throw 'CVE response exceeds size limit.' }
            $body.Write($buffer, 0, $count)
        }
        return [Text.UTF8Encoding]::new($false, $true).GetString($body.ToArray())
    }
    finally { $body.Dispose() }
}

# Fixed public trust root, redirects disabled, and a bounded streaming read (16 MiB/20 seconds).
# Kept separate so offline tests never need a network or Graph connection.
function Invoke-CveDataRequest {
    param([string]$Uri, [ValidateRange(1, 2147483647)][int]$TimeoutMilliseconds = 20000)
    if ($Uri -cnotmatch '^https://raw\.githubusercontent\.com/ugurkocde/IntuneBrew/main/CVE-Holds/[a-z0-9][a-z0-9._-]*\.json\z' -or
        $Uri.Contains('..')) { throw 'Invalid CVE feed URL.' }
    $handler = $null; $client = $null; $deadline = $null; $response = $null; $stream = $null
    try {
        $handler = [Net.Http.HttpClientHandler]::new()
        $handler.AllowAutoRedirect = $false
        $client = [Net.Http.HttpClient]::new($handler)
        $deadline = [Threading.CancellationTokenSource]::new()
        $requestTimer = [Diagnostics.Stopwatch]::StartNew()
        $deadline.CancelAfter($TimeoutMilliseconds)
        $response = $client.GetAsync($Uri, [Net.Http.HttpCompletionOption]::ResponseHeadersRead, $deadline.Token).GetAwaiter().GetResult()
        $status = [int]$response.StatusCode
        if ($status -ne 200) { return [pscustomobject]@{ StatusCode = $status; Content = $null } }
        $limit = 16MB
        if ($response.Content.Headers.ContentLength -gt $limit) { throw 'CVE response exceeds size limit.' }
        $stream = $response.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
        return [pscustomobject]@{ StatusCode = 200; Content = (Read-BoundedCveContent $stream $deadline.Token $TimeoutMilliseconds $requestTimer) }
    }
    finally {
        foreach ($resource in @($stream, $response, $client, $handler, $deadline)) {
            if ($null -ne $resource) { $resource.Dispose() }
        }
    }
}

function Get-RunbookCveAssessment {
    param([string]$JsonUrl, [string]$CurrentVersion, [string]$TargetVersion, [string]$AssignmentVersion)
    if ($SecurityHoldLevel -eq 'None') {
        return [pscustomobject]@{ Held = $false; WouldHold = $false; Reason = 'disabled'; Impact = $null }
    }
    $checkSource = $PSBoundParameters.ContainsKey('AssignmentVersion')
    if ($checkSource -and ($AssignmentVersion -notmatch '[1-9]' -or !(Get-CveComparableVersion $AssignmentVersion))) {
        return [pscustomobject]@{ Held = !$IgnoreSecurityHold; WouldHold = $true; Reason = 'unknown assignment source version'; Impact = $null }
    }
    $impact = $null; $reason = 'data-error'; $wouldHold = $true; $sourceDigest = $null
    try {
        if ($JsonUrl -cnotmatch '^https://raw\.githubusercontent\.com/ugurkocde/IntuneBrew/main/Apps/([a-z0-9][a-z0-9._-]*)\.json\z') {
            throw 'Invalid CVE app key.'
        }
        $key = $Matches[1]
        if ($key.Contains('..')) { throw 'Invalid CVE app key.' }
        $response = Invoke-CveDataRequest ('https://raw.githubusercontent.com/ugurkocde/IntuneBrew/main/CVE-Holds/' + $key + '.json')
        if ($response.StatusCode -eq 404) { $reason = 'unavailable'; $wouldHold = $false }
        elseif ($response.StatusCode -eq 200) {
            if ($response.Content -isnot [string] -or [Text.Encoding]::UTF8.GetByteCount($response.Content) -gt 16MB) {
                throw 'Invalid CVE response body.'
            }
            $compact = $response.Content | ConvertFrom-Json -ErrorAction Stop
            if ($null -eq $compact -or $compact -isnot [pscustomobject]) { throw 'Malformed compact CVE dataset.' }
            $keys = @($compact.PSObject.Properties.Name)
            if ($keys.Count -ne 4 -or @($keys | Where-Object { $_ -cnotin @('schema_version', 'app_key', 'source_sha256', 'vulnerabilities') }).Count -ne 0 -or
                ($compact.schema_version -isnot [int] -and $compact.schema_version -isnot [long]) -or $compact.schema_version -ne 1 -or
                $compact.app_key -isnot [string] -or $compact.app_key -cne $key -or
                $compact.source_sha256 -isnot [string] -or $compact.source_sha256 -cnotmatch '^[0-9a-f]{64}\z') {
                throw 'Malformed compact CVE envelope.'
            }
            $sourceDigest = $compact.source_sha256
            $dataset = ConvertTo-CveDataset $compact
            $compact = $null; $response = $null
            $impact = Get-CveUpdateImpact -CurrentVersion $CurrentVersion -TargetVersion $TargetVersion `
                -Vulnerabilities @($dataset.vulnerabilities) -HoldLevel $SecurityHoldLevel
            $wouldHold = $impact.Held; $reason = 'assessed'
            # The groups may still be on an older release. Evaluate both moves
            # against the same snapshot before reserving an upload slot.
            if ($checkSource -and !$wouldHold) {
                $sourceImpact = Get-CveUpdateImpact -CurrentVersion $AssignmentVersion -TargetVersion $TargetVersion -Vulnerabilities @($dataset.vulnerabilities) -HoldLevel $SecurityHoldLevel
                if ($sourceImpact.Held) {
                    $impact = $sourceImpact; $wouldHold = $true; $reason = 'assignment source'
                }
            }
        }
    }
    catch { $reason = 'data-error'; $wouldHold = $true }
    return [pscustomobject]@{ Held = ($wouldHold -and -not $IgnoreSecurityHold); WouldHold = $wouldHold; Reason = $reason; Impact = $impact; SourceDigest = $sourceDigest }
}

# Both display-name and bundle-ID discovery paths use this gate and retain the assessed manifest.
function New-RunbookAppCandidate {
    param([hashtable]$Manifest, [string]$JsonUrl, [string]$IntuneVersion, [string]$IntuneAppId, [string]$LatestAppId, [string]$AssignmentVersion)
    $assessment = $null
    if (Is-NewerVersion $Manifest.version $IntuneVersion) {
        $transfer = @{}
        if ($IntuneAppId -and $LatestAppId -and $IntuneAppId -ne $LatestAppId) { $transfer.AssignmentVersion = $AssignmentVersion }
        $assessment = Get-RunbookCveAssessment -JsonUrl $JsonUrl -CurrentVersion $IntuneVersion -TargetVersion $Manifest.version @transfer
        if ($assessment.WouldHold) {
            $ids = @($assessment.Impact.Records | Where-Object Hold | ForEach-Object { $_.Vulnerability.cve_id } |
                Where-Object { $_ -cmatch '^CVE-[0-9]{4}-(?:[0-9]{4}|[1-9][0-9]{4,})\z' } | Select-Object -First 10)
            $action = if ($assessment.Held) { 'Skipping held update' } else { 'Security hold explicitly overridden' }
            Write-Log "$action for $($Manifest.name): $($assessment.Reason); $($ids -join ', ')" -Type 'Warning' | Out-Host
        }
        elseif ($assessment.Reason -eq 'unavailable') {
            Write-Log "CVE data unavailable for $($Manifest.name) (404); exposure could not be confirmed. No automatic hold applied." -Type 'Warning' | Out-Host
        }
    }
    return [pscustomobject]@{
        Name = $Manifest.name
        IntuneVersion = $IntuneVersion
        IntuneAppId = $IntuneAppId
        AssignmentSourceVersion = if ($IntuneAppId -eq $LatestAppId) { $IntuneVersion } else { $AssignmentVersion }
        LatestAppId = $LatestAppId
        GitHubVersion = $Manifest.version
        JsonUrl = $JsonUrl
        Manifest = $Manifest.Clone()
        SecurityHeld = [bool]$assessment.Held
        SecurityReason = $assessment.Reason
    }
}

function Get-IntuneAppCollection {
    param([string]$Uri)
    # A failed request must stop the loop before it can reuse the previous page.
    $ErrorActionPreference = 'Stop'
    $items = @()
    while ($Uri) {
        if (-not $Uri.StartsWith('https://graph.microsoft.com/beta/')) { throw 'Unexpected Graph paging URL.' }
        $page = Invoke-MgGraphRequest -Uri $Uri -Method Get -ErrorAction Stop
        if ($page.value -isnot [System.Collections.IList]) { throw 'Invalid Graph collection page.' }
        $items += @($page.value)
        $Uri = $page.'@odata.nextLink'
    }
    return @{ value = $items }
}

# Use one paged inventory for named and renamed copies (Issue #217).
$script:allMacOsAppsCache = $null
function Get-AllMacOsApps {
    if ($null -ne $script:allMacOsAppsCache) {
        return $script:allMacOsAppsCache
    }

    $uri = "https://graph.microsoft.com/beta/deviceAppManagement/mobileApps?`$filter=(isof('microsoft.graph.macOSDmgApp') or isof('microsoft.graph.macOSPkgApp'))"
    $allApps = (Get-IntuneAppCollection -Uri $uri).value
    $script:allMacOsAppsCache = $allApps
    return $allApps
}

# Use canonical composition only. Compatibility folding would merge distinct deployments.
function Get-AppNameKey {
    param([string]$Name, [string]$Source)
    try { return $Name.Normalize([Text.NormalizationForm]::FormC) }
    catch [ArgumentException] {
        Write-Warning "Skipping invalid Unicode app name in $Source."
        return $null
    }
}

# Only an exact, unique catalog name can account for a historical collision.
# Never add these records to another product's update or assignment candidates.
function Get-FormerBundleOwner {
    param($Manifest, $CatalogNames)
    $key = Get-AppNameKey $Manifest.name 'catalog'
    $nameComparer = [StringComparer]::OrdinalIgnoreCase
    if ($Manifest.bundleId -eq 'com.microsoft.autoupdate2' -and $nameComparer.Equals($key, 'Microsoft Office BusinessPro')) {
        $former = 'Microsoft Teams'
        $corrected = 'com.microsoft.teams2'
    }
    elseif ($Manifest.bundleId -eq 'com.github.CopilotForXcode' -and $nameComparer.Equals($key, 'GitHub Copilot for Xcode')) {
        $former = 'Copilot for Xcode'
        $corrected = 'com.intii.CopilotForXcode'
    }
    else { return }
    $owners = $CatalogNames[$former]
    if ($owners.Count -eq 1 -and $owners[0] -eq $corrected -and $CatalogNames[$key].Count -eq 1) {
        return $former
    }
}

function Get-IntuneApps {
    param($CatalogTimer = [Diagnostics.Stopwatch]::StartNew())
    $script:changedBundleApps = @()
    $script:bundleCommands = @()
    $reportedNameless = [Collections.Generic.HashSet[string]]::new()
    $intuneApps = @()
    $isPublished = { $_.publishingState -eq 'published' }
    # Pin every manifest before eligibility, holds or the per-run limit can hide a channel.
    $catalog = [ordered]@{}
    $channels = @{}
    # Append-only historical collisions, shared with shared-bundles.mjs.
    $sharedBundles = @(
        'cisco-systems.spark', 'com.1password.1password', 'com.ableton.live',
        'com.cmushroom.redis-pro', 'com.electron.multiviewer-for-f1', 'com.formagrid.airtable',
        'com.github.copilotforxcode', 'com.microsoft.autoupdate2', 'com.openai.chat',
        'com.openai.codex', 'org.chromium.chromium', 'org.mozilla.firefox', 'org.qgis.qgis3'
    )
    $nameComparer = [StringComparer]::OrdinalIgnoreCase
    $catalogNames = [hashtable]::new($nameComparer)
    $catalogKeys = @{}
    # Cache NFC keys once per inventory without changing the Graph records.
    $inventoryNames = [hashtable]::new([StringComparer]::Ordinal)
    $complete = $true
    $totalApps = $githubJsonUrls.Count
    $currentApp = 0
    foreach ($url in $githubJsonUrls) {
        # Reserve time for the rest of the job during a catalog outage.
        # Finish the current lookup but do not start another after the limit.
        if ($CatalogTimer.Elapsed.TotalMinutes -ge 15) {
            $complete = $false
            $script:unpublishedWarnings += "Catalog discovery reached 15 minutes. Skipping the remaining $($totalApps - $currentApp) entries until the next run."
            break
        }
        $currentApp++
        if (!(Is-ValidUrl $url)) {
            $complete = $false
            $script:unpublishedWarnings += "[$currentApp/$totalApps] Invalid URL format. Skipping catalog entry."
            continue
        }
        $manifest = Get-GitHubAppInfo $url
        if (!$manifest) {
            $complete = $false
            $script:unpublishedWarnings += "[$currentApp/$totalApps] Failed to fetch app info for $url. Skipping."
            continue
        }
        if ([string]::IsNullOrWhiteSpace($manifest.name) -or [string]::IsNullOrWhiteSpace($manifest.version)) {
            $complete = $false
            $script:unpublishedWarnings += "[$currentApp/$totalApps] Missing name or version in $url. Skipping."
            continue
        }
        $key = Get-AppNameKey $manifest.name $url
        if ($null -eq $key) { $complete = $false; continue }
        $catalog[$url] = $manifest
        $catalogKeys[$url] = $key
        $catalogNames[$key] += @($manifest.bundleId)
        if ($manifest.bundleId) { $channels[$manifest.bundleId] += @($key) }
    }

    Write-Log "Checking app versions in Intune..."
    if (!$catalog.Count) { return $intuneApps }
    # The inventory is shared. A failed read must not be retried for every
    # manifest or treated as an empty inventory.
    try {
        $inventory = @(Get-AllMacOsApps)
        $inventory = @(foreach ($item in $inventory) {
            $key = Get-AppNameKey $item.displayName "Intune entry $($item.id)"
            if ($null -eq $key) { continue }
            $inventoryNames[[string]$item.displayName] = $key
            $item
        })
    }
    catch {
        $status = $_.Exception.Response.StatusCode
        if (!$status) { $status = $_.Exception.ResponseStatusCode }
        $cause = if ($status) { "HTTP $([int]$status)" } else { $_.Exception.Message }
        $script:unpublishedWarnings += "Unable to read the Intune app inventory ($cause). Skipping all app checks."
        return $intuneApps
    }
    $totalApps = $catalog.Count
    $currentApp = 0
    $vppNames = $null
    $vppUnavailable = $false
    foreach ($jsonUrl in $catalog.Keys) {
        $currentApp++
        $appInfo = $catalog[$jsonUrl]
        $appName = $appInfo.name
        $appKey = $catalogKeys[$jsonUrl]
        Write-Log "[$currentApp/$totalApps] Checking: $appName"

        try {
            $named = @($inventory | Where-Object { $nameComparer.Equals($inventoryNames[[string]$_.displayName], $appKey) })
            $bundleMatches = @()
            if ($appInfo.bundleId) {
                $bundleMatches = @($inventory | Where-Object {
                    $_.primaryBundleId -eq $appInfo.bundleId -and !$nameComparer.Equals($inventoryNames[[string]$_.displayName], $appKey)
                })
            }

            foreach ($entry in $bundleMatches) {
                if (!$entry.displayName -and $reportedNameless.Add($entry.id)) {
                    Write-Warning "Entry $($entry.id) has no name in Intune. It matches $appName by bundle ID '$($appInfo.bundleId)'."
                }
            }
            if (!$named.Count -and $bundleMatches.Count -and $complete -and $appInfo.bundleId -in $sharedBundles) {
                $former = Get-FormerBundleOwner $appInfo $catalogNames
                if ($former) {
                    $bundleMatches = @($bundleMatches | Where-Object {
                        !$nameComparer.Equals($inventoryNames[[string]$_.displayName], $former) -or $_.publishingState -ne 'published'
                    })
                }
            }

            if ($bundleMatches.Count) {
                # Null names do not count as distinct names, but their entries still count and block an ambiguous channel.
                $otherNames = [Collections.Generic.HashSet[string]]::new($nameComparer)
                $hasNullName = $false
                foreach ($entry in $bundleMatches) {
                    if ($null -eq $entry.displayName) { $hasNullName = $true }
                    else { [void]$otherNames.Add($inventoryNames[[string]$entry.displayName]) }
                }
                $otherNames.ExceptWith([string[]]@($channels[$appInfo.bundleId]))
            }
            # An exact publication owns its deployment. Keep the existing draft-only
            # diagnostics and use bundle fallback only when the name is absent.
            if ($bundleMatches.Count -and @($named | Where-Object $isPublished).Count) {
                if ($otherNames.Count) {
                    Write-Warning "For '$appName', ignoring other names with bundle ID '$($appInfo.bundleId)': $($otherNames -join ', '). Their versions and assignments will not be used for '$appName'."
                }
                $bundleMatches = @()
            }
            if ($bundleMatches.Count -and (!$complete -or $channels[$appInfo.bundleId].Count -ne 1 -or
                $appInfo.bundleId -in $sharedBundles -or
                @($bundleMatches | Where-Object { $catalogNames.ContainsKey($inventoryNames[[string]$_.displayName]) }).Count)) {
                if ($otherNames.Count -or $hasNullName) {
                    $script:unpublishedWarnings += "$appName is NOT updated. Ambiguous bundle ID '$($appInfo.bundleId)' for $($otherNames -join ', '). Use an exact catalog channel name and verify the full catalog is available."
                    continue
                }
                # Exact names belong exclusively to their own catalog channels.
                $bundleMatches = @()
            }

            if (!$named.Count -and $bundleMatches.Count -gt 1) {
                $wait = ''
                $details = foreach ($entry in $bundleMatches) {
                    $label = if ($entry.displayName) { "'$($entry.displayName)'" } else { 'no name' }
                    $version = if ($entry.primaryBundleVersion) { $entry.primaryBundleVersion } else { 'unknown' }
                    $state = if ($entry.publishingState) { $entry.publishingState } else { 'unknown' }
                    if ($state -ne 'published') { $wait = 'Wait for any uploads to finish. ' }
                    "$label (entry $($entry.id), version $version, state $state)"
                }
                $script:unpublishedWarnings += "$appName is NOT updated. Multiple entries share bundle ID '$($appInfo.bundleId)' and none has the exact name: $($details -join ', '). ${wait}Check the assignments of each entry first. Then rename the entry you want to keep updated to '$appName', or remove the entries you no longer need so that only one is left. Until then, every run skips this app."
                continue
            }

            # A bundle ID alone cannot identify the intended app when a draft is involved.
            if ($bundleMatches.Count -and (($named.Count -and !@($named | Where-Object $isPublished).Count) -or
                @($bundleMatches | Where-Object $isPublished).Count -lt $bundleMatches.Count)) {
                $reason = if ($named.Count) { "Other entries have the same bundle ID '$($appInfo.bundleId)'." }
                          else { "Found a match by bundle ID '$($appInfo.bundleId)' only." }
                $entries = $named + $bundleMatches
                $details = foreach ($entry in $entries) {
                    $state = if ($entry.publishingState) { $entry.publishingState } else { 'unknown' }
                    "'$($entry.displayName)' (entry $($entry.id), version $($entry.primaryBundleVersion), state $state)"
                }
                $script:unpublishedWarnings += "$appName is NOT updated. An entry is unpublished. $reason Entries: $($details -join ', '). The Runbook cannot tell which entry to use. Check the entries and assignments in Intune. Wait for any uploads to finish and verify the intended app before making changes."
                continue
            }

            $records = $named + $bundleMatches
            # A corrected bundle can coexist with older same-name publications.
            # Keep drafts for the safety checks, but never transfer from a stale ID.
            if ($appInfo.bundleId -and @($records | Where-Object {
                $_.primaryBundleId -and $_.primaryBundleId -ne $appInfo.bundleId
            }).Count) {
                $conflicts = @($records | Where-Object { $_.primaryBundleId -and $_.primaryBundleId -ne $appInfo.bundleId })
                $records = @($records | Where-Object {
                    $_.publishingState -ne 'published' -or $_.primaryBundleId -eq $appInfo.bundleId
                })
                if (!@($records | Where-Object publishingState -eq 'published').Count) {
                    if ($records.Count) {
                        if ($conflicts.Count) {
                            $script:unpublishedWarnings += "$appName - The bundle ID also differs from the catalog (entries: $($conflicts.id -join ', '))."
                        }
                        foreach ($draft in $records) {
                            $script:unpublishedWarnings += "$appName is NOT updated. Check unresolved entry $($draft.id), state '$($draft.publishingState)', in Intune before uploading."
                        }
                    }
                    else {
                        $uploadKey = [IO.Path]::GetFileNameWithoutExtension($jsonUrl)
                        Write-Warning "$appName skipped. The display name matches but the bundle ID differs from the catalog (entries: $($named.id -join ', ')). Verify the product and release channel first. Catalog key: $uploadKey."
                        $script:changedBundleApps += $appName
                        $script:bundleCommands += "$appName (./IntuneBrew.ps1 -Upload $uploadKey)"
                    }
                    continue
                }
            }
            if ($records.Count) {
                $published = @($records | Where-Object $isPublished)
                $latestAppEntry = Select-LatestAppRecord @($published | Sort-Object id) -RequireUnique:([bool]$UseExistingIntuneApp)
                if ($UseExistingIntuneApp -and $published.Count -gt 1 -and !$latestAppEntry) {
                    $script:unpublishedWarnings += "$appName is NOT updated. Cannot identify a unique latest publication for an in-place update."
                    continue
                }
                if ($published.Count -and !$latestAppEntry) {
                    $script:unpublishedWarnings += "$appName is NOT updated. No comparable published version."
                    continue
                }
                if (!$published.Count -or (Is-NewerVersion $appInfo.version $latestAppEntry.primaryBundleVersion)) {
                    $blocking = @($records | Where-Object {
                        $_.id -notin $published.id -and (
                            !$published.Count -or $_.primaryBundleVersion -notmatch '[1-9]' -or $_.primaryBundleVersion -notmatch '^\s*[vV]?\d' -or
                            !(Is-NewerVersion $appInfo.version $_.primaryBundleVersion)
                        )
                    })
                    if ($blocking.Count) {
                        foreach ($entry in $blocking) {
                            $message = "$appName is NOT updated. Version $($entry.primaryBundleVersion), entry $($entry.id), state $($entry.publishingState)."
                            if ($entry.publishingState -eq 'processing') { $message += " Please wait for the next run first." }
                            if (!$published.Count) { $message += " No published entry was found. The Runbook only updates apps that are already in Intune." }
                            $message += " Check the entry in Intune. If no other upload of this app is running and the entry is not needed, delete it"
                            if ($published.Count) { $message += ". The next run will upload again." }
                            else { $message += " and upload the app again with IntuneBrew.ps1." }
                            $script:unpublishedWarnings += $message
                        }
                        continue
                    }
                }
                $intuneVersion = $latestAppEntry.primaryBundleVersion

                # Reuse the newest publication in place. A different publication
                # may be the only one with assignments to transfer to a new app.
                $githubVersion = $appInfo.version
                $needsUpdate = Is-NewerVersion $githubVersion $intuneVersion
                $intuneAppId = $null
                $assignmentVersion = $null
                $resolveSource = $CopyAssignments -eq $true -and !$UseExistingIntuneApp
                if ($resolveSource -and $published.Count -eq 1) {
                    # The assignment overview will read the only candidate directly.
                    $intuneAppId = $latestAppEntry.id
                }
                elseif ($resolveSource -and $needsUpdate) {
                    try {
                        # The inventory's isAssigned flag can lag a ring change.
                        $assignmentLists = @{}
                        $assigned = @($published | Where-Object {
                            $assignmentLists[$_.id] = @(Get-IntuneAppAssignments -AppId $_.id)
                            $assignmentLists[$_.id].Count -gt 0
                        })
                    }
                    catch {
                        $script:unpublishedWarnings += "$appName is NOT updated. Could not resolve assignments. $($_.Exception.Message)"
                        continue
                    }
                    if ($assigned.Count -gt 1) {
                        $script:unpublishedWarnings += "$appName is NOT updated. Multiple published copies have assignments. Check assignments in Intune."
                        $warning = Get-AssignedVersionWarning $appName $assigned $latestAppEntry $assignmentLists
                        if ($warning) { $script:assignedVersionWarnings += $warning }
                        continue
                    }
                    if ($assigned.Count) {
                        $intuneAppId = $assigned[0].id
                        $assignmentVersion = $assigned[0].primaryBundleVersion
                    }
                }
                elseif ($resolveSource) {
                    $marked = @($published | Where-Object { $_.isAssigned -is [bool] -and $_.isAssigned })
                    if ($marked.Count -gt 1) {
                        $warning = Get-AssignedVersionWarning $appName $marked $latestAppEntry @{}
                        if ($warning) { $script:assignedVersionWarnings += $warning }
                    }
                }

                if ($needsUpdate) {
                    Write-Log "Update available for $appName ($intuneVersion → $githubVersion)"
                }
                else {
                    Write-Log "$appName is up to date (Version: $intuneVersion)"
                }

                $intuneApps += New-RunbookAppCandidate -Manifest $appInfo -JsonUrl $jsonUrl `
                    -IntuneVersion $intuneVersion -IntuneAppId $intuneAppId -LatestAppId $latestAppEntry.id -AssignmentVersion $assignmentVersion
            }
            else {
                # Before treating the app as missing, check whether it is managed through
                # Apple VPP, so a duplicate PKG/DMG entry is not created (Issue #204)
                # Read names once instead of interpolating each name into a
                # URL. An incomplete page must never imply an app is missing.
                if ($vppUnavailable) { continue }
                if ($null -eq $vppNames) {
                    try {
                        $vppUri = 'https://graph.microsoft.com/beta/deviceAppManagement/mobileApps?$filter=(isof(''microsoft.graph.macOsVppApp''))&$select=displayName'
                        $vppApps = (Get-IntuneAppCollection -Uri $vppUri).value
                        $vppNames = [hashtable]::new($nameComparer)
                        foreach ($vpp in $vppApps) {
                            if ($vpp.displayName) { $vppNames[$vpp.displayName] = $true }
                        }
                    }
                    catch {
                        $vppUnavailable = $true
                        $script:unpublishedWarnings += "Unable to read the Apple VPP inventory. Skipping apps with no matching PKG or DMG. $($_.Exception.Message)"
                        continue
                    }
                }
                if ($vppNames.ContainsKey($appName)) {
                    Write-Log "$appName is managed via Apple VPP - skipping"
                    $intuneApps += [PSCustomObject]@{
                        Name          = $appName
                        IntuneVersion = 'Managed via VPP'
                        IntuneAppId   = $null
                        GitHubVersion = $appInfo.version
                    }
                }
                else {
                    Write-Log "$appName not found in Intune"
                    $intuneApps += [PSCustomObject]@{
                        Name          = $appName
                        IntuneVersion = 'Not in Intune'
                        IntuneAppId   = $null
                        GitHubVersion = $appInfo.version
                    }
                }
            }
        }
        catch {
            $script:unpublishedWarnings += "Error fetching Intune app info for '$appName'. Skipping this app. $($_.Exception.Message)"
        }
    }

    return $intuneApps
}

# Compares version strings accounting for build numbers
function Is-NewerVersion($githubVersion, $intuneVersion) {
    if ($intuneVersion -eq 'Not in Intune') {
        return $true
    }

    # Apps managed through Apple VPP are never updated by IntuneBrew (Issue #204)
    if ($intuneVersion -eq 'Managed via VPP') {
        return $false
    }

    try {
        $ghUnraid = ConvertTo-UnraidRevisionVersion $githubVersion
        $itUnraid = ConvertTo-UnraidRevisionVersion $intuneVersion
        if ($null -ne $ghUnraid -and $null -ne $itUnraid) {
            return (Compare-NumericBundleVersion $ghUnraid $itUnraid) -gt 0
        }

        # Use one strict parser for the gate and exact release-then-build comparison.
        $ghBundle = ConvertTo-NumericBundleVersion $githubVersion
        $itBundle = ConvertTo-NumericBundleVersion $intuneVersion
        if ($null -ne $ghBundle -and $null -ne $itBundle -and
            ($ghBundle.HasBuild -or $itBundle.HasBuild)) {
            return (Compare-NumericBundleVersion $ghBundle $itBundle) -gt 0
        }

        # Remove hyphens and everything after them for comparison
        $ghVersion = $githubVersion -replace '-.*$'
        $itVersion = $intuneVersion -replace '-.*$'

        # Handle versions with commas (e.g., "3.5.1,16101")
        $ghVersionParts = $ghVersion -split ','
        $itVersionParts = $itVersion -split ','

        # Compare main version numbers first (strip parenthetical content like "build 6300").
        # Segment-wise comparison supports versions with five or more parts (Issue #168).
        $mainComparison = Compare-VersionSegments ($ghVersionParts[0] -replace '\s*\(.*\)$', '') ($itVersionParts[0] -replace '\s*\(.*\)$', '')

        if ($mainComparison -ne 0) {
            return ($mainComparison -gt 0)
        }

        # If main versions are equal and there are build numbers
        if ($ghVersionParts.Length -gt 1 -and $itVersionParts.Length -gt 1) {
            $ghBuild = [int]$ghVersionParts[1]
            $itBuild = [int]$itVersionParts[1]
            if ($ghBuild -ne $itBuild) { return $ghBuild -gt $itBuild }
        }

        # A release sorts after its prereleases. Formatting differences alone
        # (such as 1.2 versus 1.2.0) do not make an update newer.
        $ghPre = if ($githubVersion -match '-([^+]+)') { $matches[1] } else { '' }
        $itPre = if ($intuneVersion -match '-([^+]+)') { $matches[1] } else { '' }
        if ($ghPre -and -not $itPre) { return $false }
        if ($itPre -and -not $ghPre) { return $true }
        if ($ghPre -and $itPre) {
            $left = $ghPre -split '\.'
            $right = $itPre -split '\.'
            for ($i = 0; $i -lt [Math]::Min($left.Count, $right.Count); $i++) {
                $leftNumeric = $left[$i] -match '^\d+$'
                $rightNumeric = $right[$i] -match '^\d+$'
                if ($leftNumeric -and $rightNumeric) { $comparison = Compare-VersionSegments $left[$i] $right[$i] }
                elseif ($leftNumeric -ne $rightNumeric) { $comparison = if ($leftNumeric) { -1 } else { 1 } }
                else { $comparison = [string]::CompareOrdinal($left[$i], $right[$i]) }
                if ($comparison -ne 0) { return $comparison -gt 0 }
            }
            return $left.Count -gt $right.Count
        }
        return $false
    }
    catch {
        # silence spammy log message for not installed apps
        if ($githubVersion -eq $intuneVersion -and -not [string]::IsNullOrEmpty($githubVersion)) {
            Write-Log "Version comparison failed: GitHubVersion='$githubVersion', IntuneVersion='$intuneVersion'. Assuming versions are equal." -Type "Verbose"
        }
        return $false
    }
}

# Retrieve Intune app versions
Write-Log "Fetching current Intune app versions..."
$script:unpublishedWarnings = @()
$script:assignedVersionWarnings = @()
$intuneAppVersions = Get-IntuneApps
foreach ($message in $script:unpublishedWarnings) { Write-Log $message -Type "Warning" }
foreach ($message in $script:assignedVersionWarnings) { Write-Log $message -Type "Warning" }

if ($script:changedBundleApps.Count) {
    $script:unpublishedWarnings += "Skipped because the bundle ID differs from the catalog: $($script:changedBundleApps.Count) app$(if ($script:changedBundleApps.Count -gt 1) { 's' }) ($($script:changedBundleApps -join ', ')). Verify the product and release channel first. Use $($script:bundleCommands -join ' | ') or the Intune portal to publish the new app next to the old one."
}

function Write-SkippedUpdateSummary {
    if ($script:unpublishedWarnings.Count) {
        Write-Log "Apps skipped during discovery:" -Type "Warning"
        foreach ($message in $script:unpublishedWarnings) { Write-Log $message -Type "Warning" }
    }
}

# Show the overview table using Write-Log
Write-Log "----------------------------------------"
Write-Log "Available Updates Overview:"
Write-Log "----------------------------------------"

$updatesAvailable = $intuneAppVersions | Where-Object {
    $_.IntuneVersion -ne 'Not in Intune' -and (Is-NewerVersion $_.GitHubVersion $_.IntuneVersion)
}

if ($updatesAvailable.Count -eq 0) {
    if ($script:unpublishedWarnings.Count) { Write-SkippedUpdateSummary }
    else { Write-Log "No updates available for any installed applications." }
    Write-Log "Exiting..."
    Disconnect-MgGraph > $null 2>&1
    exit 0
}
else {
    # Create table header
    Write-Log "+--------------------------+--------------------+--------------------+"
    Write-Log "| App Name                | Current Version    | Available Version  |"
    Write-Log "+--------------------------+--------------------+--------------------+"
    
    # Add table rows
    foreach ($app in $updatesAvailable) {
        $appName = $app.Name.PadRight(24)[0..23] -join ''
        $currentVersion = $app.IntuneVersion.PadRight(18)[0..17] -join ''
        $availableVersion = $app.GitHubVersion.PadRight(18)[0..17] -join ''
        Write-Log "| $appName | $currentVersion | $availableVersion |"
        Write-Log "+--------------------------+--------------------+--------------------+"
    }
    
    Write-Log "Found $($updatesAvailable.Count) update$(if($updatesAvailable.Count -ne 1){'s'}) available."
    Write-Log "Starting update process in 10 seconds..."
    Start-Sleep -Seconds 10
}

# Filter apps that need to be uploaded (only updates, no new apps)
$heldApps = @($intuneAppVersions | Where-Object SecurityHeld)
if ($heldApps.Count) { Write-Log "Skipping $($heldApps.Count) security-held update(s); they will be checked next run." -Type 'Warning' }
$appsToUpload = @($intuneAppVersions | Where-Object {
    -not $_.SecurityHeld -and $_.IntuneVersion -ne 'Not in Intune' -and (Is-NewerVersion $_.GitHubVersion $_.IntuneVersion)
})

if ($appsToUpload.Count -eq 0) {
    if ($script:unpublishedWarnings.Count) { Write-SkippedUpdateSummary }
    else { Write-Log "`nAll apps are up-to-date. No uploads necessary." -Type "Info" }
    Disconnect-MgGraph > $null 2>&1
    Write-Log "Disconnected from Microsoft Graph." -Type "Info"
    exit 0
}

# Limit apps per run to prevent memory exhaustion in Azure Automation sandbox (Issue #45)
if ($appsToUpload.Count -gt $MaxAppsPerRun) {
    Write-Log "Limiting to $MaxAppsPerRun apps per run (out of $($appsToUpload.Count) available) to prevent memory issues." -Type "Warning"
    Write-Log "Remaining apps will be processed in next scheduled run." -Type "Warning"
    $appsToUpload = $appsToUpload | Select-Object -First $MaxAppsPerRun
}

# Check if there are apps to process
if (($appsToUpload.Count) -eq 0) {
    Write-Log "`nNo new or updatable apps found. Exiting..." -Type "Info"
    Disconnect-MgGraph > $null 2>&1
    Write-Log "Disconnected from Microsoft Graph." -Type "Info"
    exit 0
}

# Determine if assignments should be copied based on the -CopyAssignments switch
$copyAssignments = $CopyAssignments -eq $true -and !$UseExistingIntuneApp

# Define variables needed for assignment checking/copying regardless of mode
$updatableApps = @($appsToUpload | Where-Object { $_.IntuneVersion -ne 'Not in Intune' -and (Is-NewerVersion $_.GitHubVersion $_.IntuneVersion) })
$script:assignmentWarnings = @()
$sharedAssignmentSources = @{}
$fetchedAssignments = @{} # Hashtable to store fetched assignments [AppID -> AssignmentsArray]
$assignmentsFound = $false # Flag to track if any assignments were found

# --- Non-Interactive Assignment Check/Display ---
# Pre-fetch and display assignments if running non-interactively (-Upload or -UpdateAll) AND copying is requested (-CopyAssignments) AND updates exist
if ($copyAssignments -and $updatableApps.Length -gt 0) {
    Write-Log "`nChecking assignments for apps to be updated..." -Type "Info"
    foreach ($updApp in $updatableApps) {
        if (!$updApp.IntuneAppId) { continue }
        try {
            $assignments = @(Get-IntuneAppAssignments -AppId $updApp.IntuneAppId)
        }
        catch {
            Write-Warning "$($updApp.Name): Could not display assignments. $($_.Exception.Message) If copying proceeds, the script will read assignments again after upload."
            continue
        }
        $fetchedAssignments[$updApp.IntuneAppId] = $assignments
        if ($assignments -ne $null -and $assignments.Count -gt 0) {
            # $assignmentsFound = $true # Not needed for non-interactive prompt logic
            # Display summary for this app
            $assignmentSummaries = @()
            foreach ($assignment in $assignments) {
                $rawTargetType = ([string]$assignment.target.'@odata.type').Replace("#microsoft.graph.", "")
                $groupId = $assignment.target.groupId
                $displayType = ""
                $targetDetail = ""
                switch ($rawTargetType) {
                    { $_ -in "groupAssignmentTarget", "exclusionGroupAssignmentTarget" } {
                        $displayType = if ($_ -eq "exclusionGroupAssignmentTarget") { "Excluded Group" } else { "Group" }
                        if ($groupId) {
                            try {
                                $groupUri = "https://graph.microsoft.com/v1.0/groups/$groupId`?`$select=displayName"
                                $groupInfo = Invoke-MgGraphRequest -Method GET -Uri $groupUri
                                if ($groupInfo.displayName) { $targetDetail = "('$($groupInfo.displayName)')" }
                                else { $targetDetail = "(ID: $groupId)" }
                            }
                            catch {
                                Write-Log "⚠️ Warning: Could not fetch display name for Group ID $groupId. Error: $($_.Exception.Message)" -Type "Warning"
                                $targetDetail = "(ID: $groupId)"
                            }
                        }
                        else { $targetDetail = "(Unknown Group ID)" }
                    }
                    "allLicensedUsersAssignmentTarget" { $displayType = "All Users" }
                    "allDevicesAssignmentTarget" { $displayType = "All Devices" }
                    default { $displayType = $rawTargetType }
                }
                $summaryPart = "$($assignment.intent): $displayType"
                if (-not [string]::IsNullOrWhiteSpace($targetDetail)) { $summaryPart += " $targetDetail" }
                $assignmentSummaries += $summaryPart
            }
            Write-Log "  - $($updApp.Name): Found $($assignments.Count) assignment(s): $($assignmentSummaries -join ', ')" -Type "Info"
        }
        else {
            Write-Log "  - $($updApp.Name): No assignments found." -Type "Info"
        }
    }
    Write-Log "   " -Type "Info"
}

# Only the final upload selection matters. Multiple catalog entries can
# resolve to the same old app, so there is no unambiguous destination.
if ($copyAssignments) {
    $sources = $appsToUpload | Where-Object { $_.IntuneAppId } | Group-Object IntuneAppId
    foreach ($source in $sources) {
        if ($source.Count -lt 2) { continue }
        $sharedAssignmentSources[$source.Name] = $true
        $names = @($source.Group | ForEach-Object { $_.Name })
        $script:assignmentWarnings += $names
        Write-Warning "$($names -join ', ') share the same old app ($($source.Name)). Assignments will not be copied or removed. Set assignments manually in Intune. The next run will not retry for versions that are already current."
    }
}

# Main script for uploading only newer apps
$uploadFailures = @()
$runDirectory = $null
$pendingDirectories = @{}
$remainingApps = @($appsToUpload).Count

function New-AppDownload($path) {
    # Reserve the name before the download can truncate an existing file.
    $stream = [IO.File]::Open($path, 'CreateNew')
    $appFiles[$path] = $true
    $stream.Dispose()
}

function Remove-AppFile($files, $path) {
    if (!$files.ContainsKey($path)) { return }
    $item = [IO.FileInfo]::new($path)
    if ($item.Exists -and !($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        Remove-Item -LiteralPath $path -Force -ErrorAction Stop
    }
    $files.Remove($path)
}

function Remove-PendingAppDirectories {
    param([string[]]$Directories = @($pendingDirectories.Keys), [switch]$FinalAttempt)
    foreach ($directory in $Directories) {
        $files = $pendingDirectories[$directory]
        $failure = $null
        foreach ($path in @($files.Keys)) {
            try { Remove-AppFile $files $path }
            catch { $failure = $_ }
        }
        if (!$failure) {
            try {
                [IO.Directory]::Delete($directory)
                $pendingDirectories.Remove($directory)
            }
            catch { $failure = $_ }
        }
        if ($failure -and $FinalAttempt) {
            Write-Log "Warning: Could not remove $directory. Remaining items were left in place. Error: $failure" -Type "Warning"
        }
    }
}

# Keep the error boundary inside foreach so a reporting error under Continue
# cannot skip the rest of the apps.
foreach ($app in $appsToUpload) {
    $remainingApps--
    $appHandled = $false
    $createdAppId = $null
    $publicationConfirmed = $false
    $safeToDelete = $true
    $appDirectory = $null
    try {
        # Clear memory before processing each app to prevent Azure sandbox suspension (Issue #45)
        Clear-MemoryAggressively
        Remove-PendingAppDirectories

        Write-Log "Processing application: $($app.Name)"
        Write-Log "Current version in Intune: $($app.IntuneVersion)"
        Write-Log "Available version: $($app.GitHubVersion)"
        
        # Upload exactly the metadata/version assessed during discovery; never refetch by name.
        $jsonUrl = $app.JsonUrl
        $appInfo = $app.Manifest
        if (-not $appInfo -or -not (Is-ValidUrl $jsonUrl) -or
            $appInfo.version -cne $app.GitHubVersion -or $appInfo.name -cne $app.Name) {
            throw 'The assessed manifest is missing or changed; upload refused.'
        }

        # Check if this is an update and fetch existing assignments only after upload.
        # Keep the preview solely to report changes since the overview.
        $overview = $null
        if ($copyAssignments -and $app.IntuneAppId) { $overview = $fetchedAssignments[$app.IntuneAppId] }

        # Force garbage collection before starting new app
        [System.GC]::Collect()
        [System.GC]::WaitForPendingFinalizers()

        Write-Log "Starting upload process for: $($appInfo.name)"
        Write-Log "Downloading application from: $($appInfo.url)"
        
        # Check available space before downloading
        $drive = Get-PSDrive -Name $PWD.Drive.Name
        $availableSpace = $drive.Free
        $requiredSpace = 0
        
        try {
            $response = Invoke-WebRequest -Uri $appInfo.url -Method Head
            $fileSize = [long]$response.Headers.'Content-Length'
            # We need space for both the original and encrypted file, plus some buffer
            $requiredSpace = $fileSize * 2.5
        }
        catch {
            Write-Log "Warning: Could not determine file size before download" -Type "Warning"
            $requiredSpace = 1GB  # Assume 1GB as safety measure
        }

        if ($availableSpace -lt $requiredSpace) {
            throw "Error: Not enough space to process $($appInfo.name). Required: $([math]::Round($requiredSpace/1GB, 2))GB, Available: $([math]::Round($availableSpace/1GB, 2))GB"
        }

        # Register only directories we created. Never reuse an existing job's folder.
        if (!$runDirectory) {
            $runDirectory = (New-Item -ItemType Directory -Path (Join-Path $PWD ('IntuneBrew-' + [guid]::NewGuid())) -ErrorAction Stop).FullName
        }
        $appDirectory = (New-Item -ItemType Directory -Path (Join-Path $runDirectory ([guid]::NewGuid().ToString())) -ErrorAction Stop).FullName
        $appFiles = @{}
        $appFilePath = Download-AppFile $appInfo.url $appInfo.fileName $appInfo.sha $appDirectory

        Write-Log "Application Details:"
        Write-Log "• Display Name: $($appInfo.name)"
        Write-Log "• Version: $($appInfo.version)"
        Write-Log "• Bundle ID: $($appInfo.bundleId)"
        Write-Log "• File: $(Split-Path $appFilePath -Leaf)"

        $appDisplayName = $appInfo.name
        $appDescription = $appInfo.description
        $appPublisher = $appInfo.name
        $appHomepage = $appInfo.homepage
        $appBundleId = $appInfo.bundleId
        $appBundleVersion = $appInfo.version

        # Determine app type based on file extension
        $appType = if ($appInfo.fileName -match '\.dmg$') {
            "macOSDmgApp"
        }
        elseif ($appInfo.fileName -match '\.pkg$') {
            "macOSPkgApp"
        }
        else {
            throw "Unsupported file type. Only .dmg and .pkg files are supported."
        }

        # Initialize the Intune app ID variable (Issue #141 - UseExistingIntuneApp support)
        $intuneAppId = $null

        # Check if we should update existing app or create new one
        if ($UseExistingIntuneApp -and $app.LatestAppId) {
            # Use existing app ID - preserves assignments and other settings
            $intuneAppId = $app.LatestAppId
            Write-Log "🔄 Updating Existing Intune App (ID: $intuneAppId)"
            Write-Log "Note: Existing app settings (assignments, logo, etc.) will be preserved"
        }
        else {
            # Create new app in Intune
            Write-Log "🔄 Creating new app in Intune..."

            $newAppPayload = @{
                "@odata.type"                   = "#microsoft.graph.$appType"
                displayName                     = $appDisplayName
                description                     = $appDescription
                publisher                       = $appPublisher
                fileName                        = (Split-Path $appFilePath -Leaf)
                informationUrl                  = $appHomepage
                packageIdentifier               = $appBundleId
                bundleId                        = $appBundleId
                versionNumber                   = $appBundleVersion
                minimumSupportedOperatingSystem = @{
                    "@odata.type" = "#microsoft.graph.macOSMinimumOperatingSystem"
                    v11_0         = $true
                }
            }

            if ($appType -eq "macOSDmgApp" -or $appType -eq "macOSPkgApp") {
                $newAppPayload["primaryBundleId"] = $appBundleId
                $newAppPayload["primaryBundleVersion"] = $appBundleVersion
                $newAppPayload["includedApps"] = @(
                    @{
                        "@odata.type" = "#microsoft.graph.macOSIncludedApp"
                        bundleId      = $appBundleId
                        bundleVersion = $appBundleVersion
                    }
                )
            }

            $createAppUri = "https://graph.microsoft.com/beta/deviceAppManagement/mobileApps"
            try {
                $newApp = Invoke-MgGraphRequest -Method POST -Uri $createAppUri -Body ($newAppPayload | ConvertTo-Json -Depth 10) -ErrorAction Stop
                if ([string]::IsNullOrWhiteSpace([string]$newApp.id)) { throw "App creation returned no app ID." }
            }
            catch {
                if (!(Test-UploadFailure $_ -Creation)) { throw }
                throw "$_ An unfinished app '$appDisplayName' (version $appBundleVersion) may be in Intune. Check Intune before trying again."
            }
            $intuneAppId = $newApp.id
            $createdAppId = $newApp.id
            Write-Log "App created successfully (ID: $intuneAppId)"
        }

        Write-Log "🔒 Processing content version..."
        $contentVersionUri = "https://graph.microsoft.com/beta/deviceAppManagement/mobileApps/$($intuneAppId)/microsoft.graph.$appType/contentVersions"
        $contentVersion = Invoke-MgGraphRequest -Method POST -Uri $contentVersionUri -Body "{}" -ErrorAction Stop
        Write-Log "Content version created (ID: $($contentVersion.id))"

        Write-Log "🔐 Encrypting application file..."
        # Store original file size before encryption (needed later for content file entry)
        $originalFileSize = (Get-Item -LiteralPath $appFilePath -ErrorAction Stop).Length
        $originalFileName = [System.IO.Path]::GetFileName($appFilePath)

        $fileEncryptionInfo = EncryptFile $appFilePath
        Write-Log "File encryption complete"

        # Store encrypted file size
        $encryptedFileSize = (Get-Item -LiteralPath "$appFilePath.bin" -ErrorAction Stop).Length

        # Delete original file immediately after encryption to free disk space and memory (Issue #45)
        # The encrypted .bin file is all we need for upload
        if (Test-Path -LiteralPath $appFilePath) {
            try {
                Remove-AppFile $appFiles $appFilePath
                Write-Log "Original file removed to free resources"
            }
            catch {
                Write-Log "Warning: Could not remove original file immediately: $_" -Type "Warning"
            }
        }
        Clear-MemoryAggressively

        try {
            Write-Log "⬆️ Uploading to Azure Storage..."
            $fileContent = @{
                "@odata.type" = "#microsoft.graph.mobileAppContentFile"
                name          = $originalFileName
                size          = $originalFileSize
                sizeEncrypted = $encryptedFileSize
                isDependency  = $false
            }

            Write-Log "Creating content file entry in Intune..."
            $contentFileUri = "https://graph.microsoft.com/beta/deviceAppManagement/mobileApps/$($intuneAppId)/microsoft.graph.$appType/contentVersions/$($contentVersion.id)/files"  
            $contentFile = Invoke-MgGraphRequest -Method POST -Uri $contentFileUri -Body ($fileContent | ConvertTo-Json) -ErrorAction Stop
            Write-Log "Content file entry created successfully"

            Write-Log "Waiting for Azure Storage URI..."
            $fileStatusUri = "$contentFileUri/$($contentFile.id)"
            $fileStatus = Wait-IntuneUpload $fileStatusUri Storage

            Write-Log "Received Azure Storage URI, starting upload..."
            UploadFileToAzureStorage $fileStatus.azureStorageUri "$appFilePath.bin"
            Write-Log "Upload to Azure Storage complete"
        }
        catch {
            Write-Log "Failed during upload process: $_" -Type "Error"
            throw
        }

        Write-Log "🔄 Committing file to Intune..."
        $commitData = @{
            fileEncryptionInfo = $fileEncryptionInfo
        }
        $commitUri = "https://graph.microsoft.com/beta/deviceAppManagement/mobileApps/$($intuneAppId)/microsoft.graph.$appType/contentVersions/$($contentVersion.id)/files/$($contentFile.id)/commit"
        # Once a commit is sent, only an explicit final refusal permits cleanup.
        $safeToDelete = $false
        Invoke-MgGraphRequest -Method POST -Uri $commitUri -Body ($commitData | ConvertTo-Json) -ErrorAction Stop

        $fileStatus = Wait-IntuneUpload $fileStatusUri Commit -CommitBody ($commitData | ConvertTo-Json)
        if ($fileStatus.uploadState -ne 'commitFileSuccess') {
            $safeToDelete = $true
            throw 'Latest observed status failed and the file is not committed.'
        }

        $updateAppUri = "https://graph.microsoft.com/beta/deviceAppManagement/mobileApps/$($intuneAppId)"
        $updateData = @{
            "@odata.type"           = "#microsoft.graph.$appType"
            committedContentVersion = $contentVersion.id
        }

        # The version fields must be updated together with the committed content version.
        # Without them an existing app keeps reporting the old version, so the same update
        # is re-applied on every run (Issue #216).
        if ($appType -eq "macOSDmgApp" -or $appType -eq "macOSPkgApp") {
            $updateData["versionNumber"] = $appBundleVersion
            $updateData["primaryBundleId"] = $appBundleId
            $updateData["primaryBundleVersion"] = $appBundleVersion
            $updateData["includedApps"] = @(
                @{
                    "@odata.type" = "#microsoft.graph.macOSIncludedApp"
                    bundleId      = $appBundleId
                    bundleVersion = $appBundleVersion
                }
            )
        }

        Invoke-MgGraphRequest -Method PATCH -Uri $updateAppUri -Body ($updateData | ConvertTo-Json -Depth 10) -ErrorAction Stop
        Wait-IntuneUpload $updateAppUri Publication -ExpectedVersion $contentVersion.id
        $publicationConfirmed = $true

        if ($copyAssignments -and $app.IntuneAppId -and $app.IntuneAppId -ne $intuneAppId -and !$sharedAssignmentSources.ContainsKey($app.IntuneAppId)) {
            # The overview can be stale by the time the upload finishes.
            $move = @{ Pauses = 15; Source = $app; NewVersion = $appBundleVersion }
            $existingAssignments = $null
            try {
                $existingAssignments = @(Invoke-AssignmentRead $move { Get-IntuneAppAssignments -AppId $app.IntuneAppId })
            }
            catch {
                $script:assignmentWarnings += $appDisplayName
                Write-Warning "${appDisplayName}: Could not read current assignments. $($_.Exception.Message) Nothing copied or removed. The next run will not retry because the new version is current. Set assignments manually in Intune."
                Write-AssignmentMoveDetails $appDisplayName $move $intuneAppId
            }
            if ($null -ne $existingAssignments) {
                if ($null -eq $overview) {
                    Write-Log "${appDisplayName}: Read assignments again after upload." -Type "Info"
                }
                elseif ($existingAssignments.Count -and (ConvertTo-Json -InputObject $overview -Depth 100 -Compress) -cne (ConvertTo-Json -InputObject $existingAssignments -Depth 100 -Compress)) {
                    Write-Log "${appDisplayName}: Assignments changed since the overview. Using current assignments." -Type "Info"
                }
                if (!$existingAssignments.Count -and ($null -eq $overview -or $overview.Count)) {
                    $script:assignmentWarnings += $appDisplayName
                    $reason = if ($null -eq $overview) {
                        'Could not verify the starting assignments because the overview was unavailable. The old app has none now.'
                    }
                    else {
                        "The old app had $($overview.Count) assignments at the start and has none now."
                    }
                    Write-Warning "${appDisplayName}: $reason Nothing was copied. Set assignments manually in Intune. The next run will not retry because the new version is current."
                    Write-AssignmentMoveDetails $appDisplayName $move $intuneAppId
                }
                elseif (!$existingAssignments.Count) {
                    Write-Log "${appDisplayName}: No assignments to copy." -Type "Info"
                }
                elseif (Set-IntuneAppAssignments -NewAppId $intuneAppId -Assignments $existingAssignments -AppType $appType -AppName $appDisplayName -Move $move) {
                    $count = $existingAssignments.Count
                    $label = if ($count -eq 1) { 'assignment' } else { 'assignments' }
                    $details = @()
                    if ($existingAssignments.target.deviceAndAppManagementAssignmentFilterType -match '^(include|exclude)$') { $details += 'filters' }
                    if ($existingAssignments.target.'@odata.type' -contains '#microsoft.graph.exclusionGroupAssignmentTarget') { $details += 'exclusions' }
                    $message = "Copied $count $label to $appDisplayName"
                    if ($details.Count) { $message += " including $($details -join ' and ')" }
                    Write-Log "$message." -Type "Info"
                    Remove-IntuneAppAssignments -OldAppId $app.IntuneAppId -AssignmentsToRemove $existingAssignments -AppName $appDisplayName -NewAppId $intuneAppId -Move $move
                }
                else {
                    $script:assignmentWarnings += $appDisplayName
                    Write-AssignmentMoveDetails $appDisplayName $move $intuneAppId $move.PostFailure $move.Sent
                }
            }
        }

        Add-IntuneAppLogo -appId $intuneAppId -appName $appDisplayName -appType $appType -workingDirectory $appDirectory

        Write-Log "🧹 Cleaning up temporary files..."
        if (Test-Path -LiteralPath $appFilePath) {
            try {
                [System.GC]::Collect()
                [System.GC]::WaitForPendingFinalizers()
                Remove-AppFile $appFiles $appFilePath
            }
            catch {
                Write-Log "Warning: Could not remove $appFilePath. Error: $_" -Type "Warning"
            }
        }
        if (Test-Path -LiteralPath "$appFilePath.bin") {
            $maxAttempts = 3
            $attempt = 0
            $success = $false
            
            while (-not $success -and $attempt -lt $maxAttempts) {
                try {
                    [System.GC]::Collect()
                    [System.GC]::WaitForPendingFinalizers()
                    Start-Sleep -Seconds 2  # Give processes time to release handles
                    Remove-AppFile $appFiles "$appFilePath.bin"
                    $success = $true
                }
                catch {
                    $attempt++
                    if ($attempt -lt $maxAttempts) {
                        Write-Log "Retry $attempt of $maxAttempts to remove encrypted file..." -Type "Warning"
                        Start-Sleep -Seconds 2
                    }
                    else {
                        Write-Log "Warning: Could not remove encrypted file. Error: $_" -Type "Warning"
                    }
                }
            }
        }
        Write-Log "✅ Cleanup complete" -Type "Info"

        Write-Log "Successfully processed $($appInfo.name)"
        Write-Log "App is now available in Intune Portal: https://intune.microsoft.com/#view/Microsoft_Intune_Apps/SettingsMenu/~/0/appId/$($intuneAppId)"
        Write-Log " " -Type "Info"
        $appHandled = $true
    }
    catch {
        $uploadFailures += $app.Name
        Write-Log "Critical error processing $($app.Name): $_" -Type "Error"
        if ($createdAppId -and !$UseExistingIntuneApp -and $safeToDelete) {
            try {
                Invoke-MgGraphRequest -Method DELETE -Uri "https://graph.microsoft.com/beta/deviceAppManagement/mobileApps/$createdAppId" -ErrorAction Stop
                Write-Log "Deleted incomplete entry $createdAppId for $($app.Name)."
            }
            catch {
                Write-Log "Failed to delete entry $createdAppId for $($app.Name). The entry may still be in Intune. $_" -Type "Warning"
            }
        }
        elseif ($createdAppId -and !$UseExistingIntuneApp) {
            Write-Log "Kept entry $createdAppId for $($app.Name) (version $($app.GitHubVersion)). Intune may already have accepted the file." -Type "Warning"
            if (!$publicationConfirmed) {
                Write-Log "Assignments were not moved. If this app publishes later, you may need to set assignments manually in Intune. The next run will not move them." -Type "Warning"
            }
        }
        Write-Log "Moving to next application..." -Type "Info"
        $appHandled = $true
        continue
    }
    finally {
        if ($appDirectory) {
            [System.GC]::Collect()
            [System.GC]::WaitForPendingFinalizers()
            $pendingDirectories[$appDirectory] = $appFiles
            Remove-PendingAppDirectories -Directories $appDirectory
        }
        # An error escaping the app handler may terminate the run immediately.
        if ($runDirectory -and (!$appHandled -or $remainingApps -eq 0)) {
            Remove-PendingAppDirectories -FinalAttempt
            if (!$pendingDirectories.Count) {
                # Delete only an empty parent. Never sweep unknown children.
                try { [IO.Directory]::Delete($runDirectory) }
                catch { Write-Log "Warning: Could not remove $runDirectory. Error: $_" -Type "Warning" }
            }
            $runDirectory = $null
            $pendingDirectories = @{}
        }
    }
}

if ($script:assignmentWarnings.Count) {
    Write-Log "Completed with assignment warnings for $(($script:assignmentWarnings | Select-Object -Unique) -join ', '). Set missing assignments manually in Intune. The next run will not retry for versions that are already current." -Type "Warning"
}
if ($uploadFailures.Count) {
    Write-Log "Failed uploads: $($uploadFailures -join ', ')." -Type "Error"
}
if ($script:unpublishedWarnings.Count) { Write-SkippedUpdateSummary }
elseif (!$uploadFailures.Count -and !$script:assignmentWarnings.Count) {
    Write-Log "All operations completed successfully!"
}
Write-Log "Disconnecting from Microsoft Graph"
Disconnect-MgGraph > $null 2>&1


