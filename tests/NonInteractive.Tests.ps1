$ErrorActionPreference = 'Stop'
$source = (Resolve-Path "$PSScriptRoot/../IntuneBrew.ps1").Path
$tokens = $errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($source,[ref]$tokens,[ref]$errors)
if ($errors.Count) { throw ($errors | Out-String) }

# Inventory by assignment target and picker title, independent of line numbers.
$sites = $ast.FindAll({ param($n)
    ($n -is [System.Management.Automation.Language.CommandAst] -and
        $n.GetCommandName() -match '(^|[\\/])(Read-Host|Show-FilePickerDialog|Get-Credential|Out-GridView|osascript)$') -or
    ($n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and (
        $n.Member.Value -in 'ShowDialog','Show','PromptForChoice','PromptForCredential','Prompt','ReadKey' -or
        ($n.Member.Value -in 'ReadLine','Read' -and $n.Expression.Extent.Text -match '^\[(System\.)?Console\]$')
    ))
}, $true)
$inventory = foreach ($site in $sites) {
    if ($site -is [System.Management.Automation.Language.InvokeMemberExpressionAst]) { $site.Extent.Text }
    elseif ($site.GetCommandName() -like '*Read-Host') { $site.Parent.Parent.Left.VariablePath.UserPath }
    elseif ($site.GetCommandName() -like '*Show-FilePickerDialog') { $site.CommandElements[2].Value }
    else { $site.Extent.Text }
}
$expected = @(
    '$form.Show()', '$dialog.ShowDialog($form)', 'authChoice', 'Select Certificate Configuration JSON File',
    'Select Certificate Configuration JSON File', 'Select Client Secret Configuration JSON File',
    'continueWithoutPermissions', 'Select PKG or DMG File', 'originalAppDisplayName', 'appVersion',
    'appBundleId', 'appDescription', 'uploadLogo', 'Select PNG Logo File', 'selectedApps',
    'continueWithoutHash', 'continueAnyway', 'continue', 'copyConfirm', 'addPreInstallScript',
    'Select Pre-Install Script File', 'addPostInstallScript', 'Select Post-Install Script File'
)
if ($sites.Count -ne $expected.Count -or (Compare-Object $expected $inventory)) {
    throw "Update prompt coverage for these sites: $inventory"
}

$root = Join-Path ([IO.Path]::GetTempPath()) "brew-$([guid]::NewGuid())"
# Module discovery must never scan working directories while downloads are removed.
$modules = Join-Path $root 'modules'
$module = 'Microsoft.Graph.Authentication'
$cases = [Collections.Generic.List[object]]::new()
function Add-Scenario {
    param($Name, $Options, $Code, $Expected, $Forbidden = 'CREATE|FINAL', $Scenario = '', [switch]$Interactive)
    if (!$Interactive) { $Options.NonInteractive = $true }
    if (!$Options.ContainsKey('ConfigFile')) { $Options.ConfigFile = 'auth.json' }
    $start = [Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
    # Concurrent uploads must never overwrite another scenario's installer.
    $start.WorkingDirectory = (New-Item -ItemType Directory "$root/case-$($cases.Count)").FullName
    Copy-Item "$root/*.json","$root/test.pkg","$root/test.sh" -Destination $start.WorkingDirectory
    $start.Environment['PSModulePath'] = $modules + [IO.Path]::PathSeparator + (Join-Path $PSHOME Modules)
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $start.RedirectStandardError = $true
    foreach ($arg in '-NoProfile','-NonInteractive','-File',"$root/child.ps1",$source,$Name) { $start.ArgumentList.Add($arg) }
    $start.Environment['AUTHJSON'] = Get-Content -LiteralPath "$root/auth.json" -Raw
    $start.Environment['BREW_OPTIONS'] = ConvertTo-Json $Options -Compress
    $start.Environment['BREW_SCENARIO'] = $Scenario
    if (!$Interactive) { $Forbidden += '|PROMPT|DIALOG|DELEGATED' }
    $cases.Add(@{ Name=$Name; Start=$start; Code=$Code; Expected=$Expected; Forbidden=$Forbidden })
}

try {
    New-Item -ItemType Directory "$modules/$module" -Force | Out-Null
    @'
function Connect-MgGraph {
    param($TenantId,$ClientSecretCredential,$ClientId,$CertificateThumbprint,[switch]$NoWelcome,$ContextScope)
    Write-Host CONNECT
    if (!$ClientSecretCredential -and !$CertificateThumbprint) { Write-Host DELEGATED; throw 'Interactive login' }
}
function Disconnect-MgGraph {}
function Get-MgContext {
    $scopes = @('DeviceManagementApps.ReadWrite.All','Group.Read.All')
    if ($env:BREW_SCENARIO -eq 'permissions') { $scopes = @() }
    @{TenantId='11111111-1111-1111-1111-111111111111'; Scopes=$scopes}
}
function Invoke-MgGraphRequest {
    param($Uri,$Method,$Body)
    if ($Uri -match '/assignments$') {
        Write-Host ASSIGNMENTS
        return @{value=@(@{id='a';intent='required';target=@{'@odata.type'='#microsoft.graph.allDevicesAssignmentTarget'}})}
    }
    if ($Method -eq 'PATCH') {
        $data = $Body | ConvertFrom-Json
        Write-Host "FINAL $($data.displayName) pre=$([bool]$data.preInstallScript) post=$([bool]$data.postInstallScript)"
    } elseif ($Method -eq 'POST') {
        if ($Uri -match '/mobileApps$') { Write-Host CREATE; $script:state='azureStorageUriRequestSuccess' }
        if ($Uri -match '/commit$') { $script:state='commitFileSuccess' }
        return @{id='new'}
    } elseif ($Uri -match '/files/') {
        return @{uploadState=$script:state;azureStorageUri='https://example.invalid/'}
    } else {
        return @{value=@(@{id='old';primaryBundleVersion='1.0'})}
    }
}
'@ | Set-Content "$modules/$module/$module.psm1"
    @'
param($Source,$CaseName)
$ErrorActionPreference = 'Stop'
$modules = Join-Path $PSScriptRoot 'modules'
$env:PSModulePath = $modules + [IO.Path]::PathSeparator + (Join-Path $PSHOME Modules)
$module = 'Microsoft.Graph.Authentication'
# PowerShell can prepend user module directories during startup. Check the
# restricted path again here, including the later import by name in the script.
if (Get-Module -Name $module -All) { throw 'Graph module already loaded' }
$fixture = (Resolve-Path -LiteralPath "$modules/$module/$module.psm1").Path
$available = @(Get-Module -Name $module -ListAvailable -All)
if ($available.Count -ne 1 -or $available[0].Path -ne $fixture) { throw 'Unsafe Graph module search path' }
Import-Module -Name $fixture
foreach ($command in 'Connect-MgGraph','Get-MgContext','Invoke-MgGraphRequest','Disconnect-MgGraph') {
    if ((Get-Command $command).Module.Path -ne $fixture) { throw 'Wrong module' }
}
Write-Host 'FAKE READY'
$options = $env:BREW_OPTIONS | ConvertFrom-Json -AsHashtable
if ($null -eq $options.ConfigFile) { $options.Remove('ConfigFile') }
function Read-Host {
    param($Prompt)
    Write-Host "PROMPT $Prompt"
    if ($options.NonInteractive) { throw 'Unexpected question' }
    if ($CaseName -eq 'interactive local' -and !$Prompt) { return 'y' }
    if ($CaseName -eq 'interactive bulk' -and $Prompt -like '*continue*') { return 'y' }
    return 'n'
}
function Invoke-TestDialog {
    param($Title)
    Write-Host "DIALOG $Title"
    if ($CaseName -eq 'interactive local' -and $Title -like '*PKG*') { return 'test.pkg' }
    throw 'Picker opened'
}
function Invoke-TestCopy { Write-Host COPIED; return $true }
function Invoke-TestStub {}
Set-Alias Show-FilePickerDialog Invoke-TestDialog
Set-Alias Set-IntuneAppAssignment Invoke-TestCopy
foreach ($name in 'UploadFileToAzureStorage','Add-IntuneAppLogo','Get-AppCveInfo','Remove-IntuneAppAssignment','Start-Sleep') {
    Set-Alias $name Invoke-TestStub
}
function Invoke-RestMethod {
    param($Uri,$Method)
    $base = 'https://raw.githubusercontent.com/ugurkocde/IntuneBrew/main/Apps'
    if ($Uri -like '*/supported_apps.json') { return [pscustomobject]@{beta="$base/beta.json";alpha="$base/alpha.json"} }
    $key = [IO.Path]::GetFileNameWithoutExtension($Uri)
    $sha = (Get-FileHash 'test.pkg').Hash
    if ($env:BREW_SCENARIO -eq 'missing') { $sha = $null }
    if ($env:BREW_SCENARIO -eq 'mismatch') { $sha = '0'*64 }
    @{name=$key;version='2.0';bundleId="example.$key";fileName="$key.pkg";url="https://example.invalid/$key.pkg";sha=$sha}
}
function Invoke-WebRequest { param($Uri,$OutFile); Copy-Item test.pkg $OutFile -Force }
& $Source @options
exit $LASTEXITCODE
'@ | Set-Content "$root/child.ps1"
    $auth = @{tenantId='11111111-1111-1111-1111-111111111111';clientId='fixture';clientSecret='fixture'}
    $auth | ConvertTo-Json | Set-Content "$root/auth.json"
    $auth | ConvertTo-Json | ForEach-Object { $_ -replace $auth.tenantId,'invalid' } | Set-Content "$root/tenant.json"
    $auth | ConvertTo-Json | Set-Content -LiteralPath "$root/conf[1].json"
    $auth.clientSecret = 123456
    $auth | ConvertTo-Json | Set-Content "$root/numeric.json"
    '{' | Set-Content "$root/broken.json"
    $auth.Remove('clientSecret')
    $auth.certificateThumbprint = 'fixture'
    $auth | ConvertTo-Json | Set-Content "$root/cert.json"
    $auth.certificateThumbprint = ' '
    $auth | ConvertTo-Json | Set-Content "$root/blank.json"
    $auth.Remove('certificateThumbprint')
    $auth.clientSecret = 'fixture'
    $auth.Remove('clientId')
    $auth | ConvertTo-Json | Set-Content "$root/incomplete.json"
    '{}' | Set-Content "$root/empty.json"
    'fixture' | Set-Content "$root/test.pkg","$root/test.sh"
    '{"name":"local","bundleId":"test.local","version":"2.0"}' | Set-Content "$root/meta.json"

    Add-Scenario 'bulk' @{BulkUpload='1,2'} 0 '(?s)FINAL alpha pre=False post=False.*FINAL beta pre=False post=False' 'COPIED|ASSIGNMENTS'
    Add-Scenario 'opt in' @{BulkUpload='1';CopyAssignments=$true;PreInstallScriptPath='test.sh';PostInstallScriptPath='test.sh'} 0 '(?s)ASSIGNMENTS.*CREATE.*FINAL alpha pre=True post=True.*ASSIGNMENTS.*COPIED' 'FINAL beta'
    foreach ($bad in '0','3','2-1','1-3','bad','999999999999','') {
        Add-Scenario "invalid [$bad]" @{BulkUpload="1,$bad"} 1 "Invalid -BulkUpload.*'$bad'"
    }
    $early = 'CONNECT|CREATE|FINAL'
    Add-Scenario 'empty bulk' @{BulkUpload='';Upload='alpha'} 1 '-BulkUpload' $early
    Add-Scenario 'absent installer' @{LocalFilePath='absent.pkg'} 1 '-LocalFilePath' $early
    Add-Scenario 'selection' @{} 1 '-Upload' $early
    Add-Scenario 'local picker' @{LocalFile=$true} 1 '-LocalFilePath' $early
    Add-Scenario 'metadata' @{LocalFile=$true;LocalFilePath='test.pkg'} 1 '-LocalFileAppName' $early
    Add-Scenario 'version' @{LocalFilePath='test.pkg';LocalFileAppName='local'} 1 '-LocalFileVersion' $early
    Add-Scenario 'bundle' @{LocalFilePath='test.pkg';LocalFileAppName='local';LocalFileVersion='2'} 1 '-LocalFileBundleID' $early
    Add-Scenario 'missing metadata file' @{LocalFilePath='test.pkg';LocalFileConfig='absent.json'} 1 '-LocalFileConfig' $early
    Add-Scenario 'local parameters' @{LocalFile=$true;LocalFilePath='test.pkg';LocalFileAppName='local';LocalFileVersion='2';LocalFileBundleID='test.local'} 0 'FINAL local' 'COPIED'
    Add-Scenario 'local config' @{LocalFile=$true;LocalFilePath='test.pkg';LocalFileConfig='meta.json'} 0 'FINAL local' 'COPIED'
    foreach ($config in 'env:AUTHJSON','conf*.json','conf`[1`].json','conf[1].json','numeric.json') {
        Add-Scenario "auth [$config]" @{Upload='alpha';ConfigFile=$config} 0 'FINAL alpha' 'COPIED'
    }
    foreach ($config in $null,'broken.json','empty.json','incomplete.json','absent.json','blank.json','tenant.json') {
        Add-Scenario "auth [$config]" @{Upload='alpha';ConfigFile=$config} 1 '-ConfigFile' $early
    }
    Add-Scenario 'certificate and range' @{BulkUpload='1-2';ConfigFile='cert.json'} 0 '(?s)FINAL alpha.*FINAL beta' 'COPIED'
    Add-Scenario 'permissions' @{Upload='alpha'} 1 'permissions are missing' 'CREATE|FINAL' 'permissions'
    foreach ($hash in 'missing','mismatch') {
        Add-Scenario $hash @{Upload='alpha'} 1 'Aborting' 'CREATE|FINAL' $hash
        Add-Scenario "interactive $hash" @{Upload='alpha'} 1 'PROMPT' 'CREATE|FINAL' $hash -Interactive
    }
    Add-Scenario 'search' @{Search='alpha';ConfigFile=$null} 0 '1. alpha' $early
    Add-Scenario 'interactive bulk' @{BulkUpload='1,2'} 0 '(?s)PROMPT.*PROMPT.*copy the listed.*pre-install script.*PROMPT.*post-install script.*PROMPT.*FINAL beta' 'COPIED' -Interactive
    Add-Scenario 'interactive selection' @{} 0 'PROMPT' -Interactive
    Add-Scenario 'interactive local' @{LocalFile=$true} 1 '(?s)DIALOG.*PROMPT Display Name.*PROMPT Version.*PROMPT Bundle ID.*PROMPT Description.*logo.*PROMPT.*DIALOG Select PNG' -Interactive
    Add-Scenario 'interactive auth' @{Upload='alpha';ConfigFile=$null} 0 '(?s)PROMPT.*Enter your choice' -Interactive
    $failures = @($cases | ForEach-Object -ThrottleLimit 4 -Parallel {
        $case = $_
        $proc = $null
        try {
            $proc = [Diagnostics.Process]::Start($case.Start)
            $stdout = $proc.StandardOutput.ReadToEndAsync()
            $stderr = $proc.StandardError.ReadToEndAsync()
            if (!$proc.WaitForExit(60000)) { $proc.Kill($true); $proc.WaitForExit(); throw 'Timed out' }
            $log = $stdout.Result + $stderr.Result
            if ($proc.ExitCode -ne $case.Code -or $log -notmatch $case.Expected -or
                $log -cmatch $case.Forbidden -or $log -notmatch 'FAKE READY') {
                throw "Exit $($proc.ExitCode) $($log.Substring([Math]::Max(0,$log.Length-580)))"
            }
            Write-Host "PASS $($case.Name)"
        } catch {
            Write-Host "FAIL $($case.Name) $_"
            $case.Name
        } finally { if ($proc) { $proc.Dispose() } }
    })
    if ($failures.Count) { throw "Failed $($failures.Count): $failures" }
} finally { Remove-Item -LiteralPath $root -Recurse -Force }
