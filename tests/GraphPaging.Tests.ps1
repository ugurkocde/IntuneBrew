$ErrorActionPreference = 'Stop'
$tokens = $null; $errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '../IntuneBrew.ps1'), [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw ($errors | Out-String) }
$definition = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-IntuneAppCollection' }, $true)
Invoke-Expression $definition.Extent.Text
$script:calls = 0
function Invoke-MgGraphRequest {
    param($Uri, $Method)
    $script:calls++
    if ($script:calls -eq 1) {
        if ($Uri -notmatch '%26') { throw 'Filter was not URL-encoded.' }
        return @{ value = @(); '@odata.nextLink' = 'https://graph.microsoft.com/beta/deviceAppManagement/mobileApps?$skiptoken=fixture' }
    }
    return @{ value = @(@{ id = 'fixture' }) }
}
$result = Get-IntuneAppCollection -Filter "displayName eq 'App & Co'"
if ($script:calls -ne 2 -or $result.value.Count -ne 1 -or $result.value[0].id -ne 'fixture') { throw 'Empty-page pagination failed.' }
# A surrounding try/catch can mask the interactive caller's Continue preference.
# Run each real pager in a child with a statement-terminating Graph error.
foreach ($file in 'IntuneBrew.ps1','IntuneBrew_Runbook.ps1') {
    $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot "../$file"), [ref]$tokens, [ref]$errors)
    if ($errors.Count) { throw ($errors | Out-String) }
    $pager = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-IntuneAppCollection' }, $true)
    $command = $pager.Extent.Text + "`n" + @'
$ErrorActionPreference = 'Continue'
$script:calls = 0
function Invoke-MgGraphRequest {
    [CmdletBinding()]param($Method, $Uri)
    $script:calls++
    Write-Host "PAGE $script:calls"
    if ($script:calls -eq 1) {
        return @{ value = @(@{ id='first' }); '@odata.nextLink' = 'https://graph.microsoft.com/beta/deviceAppManagement/mobileApps?$skiptoken=second' }
    }
    if ($script:calls -eq 2) {
        $PSCmdlet.ThrowTerminatingError([System.Management.Automation.ErrorRecord]::new(
            [Exception]::new('Second page denied'), 'PageDenied', 'PermissionDenied', $Uri))
    }
    # Bound a regression that would otherwise keep reading the stale next link.
    return @{ value = @() }
}
$result = Get-IntuneAppCollection -Uri 'https://graph.microsoft.com/beta/deviceAppManagement/mobileApps'
Write-Host "INCOMPLETE_RESULT $($result.value.Count)"
'@
    $output = & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -OutputFormat Text -Command $command 2>&1 | Out-String
    if ($LASTEXITCODE -eq 0 -or $output -notmatch 'Second page denied' -or
        $output -notmatch 'PAGE 2' -or $output -match 'PAGE 3|INCOMPLETE_RESULT') {
        throw "$file failed to abort after a failed second page: $output"
    }
}
Write-Host 'Graph paging tests passed.'
