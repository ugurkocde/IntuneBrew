# Deploy to multiple tenants

Use PowerShell 7 and `Invoke-IntuneBrewBatch.ps1` from a checkout of this repository. Install the Microsoft.Graph.Authentication module first. Each tenant needs its own app registration and an existing IntuneBrew certificate or client-secret configuration with an explicit tenant GUID. Protect those files with filesystem permissions and keep them out of source control.

Create a manifest containing friendly names and configuration paths (relative to the manifest):

```json
{
  "tenants": [
    { "name": "Customer One", "configFile": "credentials/customer-one.json" },
    { "name": "Customer Two", "configFile": "credentials/customer-two.json" }
  ]
}
```

Validate the complete plan without authenticating or deploying:

```powershell
./Invoke-IntuneBrewBatch.ps1 -TenantManifest ./tenants.json -Upload google_chrome,slack -WhatIf
```

Run the same command without `-WhatIf` to deploy. Use `-UpdateAll` instead of `-Upload` to update existing catalog apps. `-UseExistingIntuneApp` and `-PreserveAssignments` are forwarded to each deployment. Existing IntuneBrew assignment behavior still applies; uploading an app does not automatically assign it to devices.

Each tenant runs in a separate PowerShell process with a separate working directory and process-scoped Graph authentication. The authenticated tenant must match its configuration. The default concurrency is three tenants; `-ThrottleLimit` accepts 1–10. Duplicate tenants are rejected before any deployment starts.

The command writes `intunebrew-batch-summary.json` (or `-SummaryPath`) with each tenant's name, status, exit code and duration. The batch exits with code 1 if any tenant failed. Other tenants still finish. Check the affected tenant before retrying because some uploads may have completed. The batch does not retry or roll back deployments. Detailed child output stays out of shared logs.

Check the summary even when the batch exits with code 0. A tenant that completed with code 0 but skipped unresolved apps shows `Incomplete`. Missing manifests, a discovery cutoff, ambiguous matches or a bundle ID that differs from the catalog can cause skips. Run `IntuneBrew -UpdateAll -DryRun -ConfigFile <path>` for that tenant to inspect discovery. If you start it as `./IntuneBrew.ps1` from the current repository, the same command also names apps where it finds more than one assigned version. The batch does not show these details. The JSON flags `SkippedApps` and `AssignmentWarning` record both conditions independently, including for failed tenants.

A tenant that exceeds `-TenantTimeoutSeconds` (default 14400) shows `Failed` with code 124. On macOS and Linux, exit codes 139 or 134 usually indicate that PowerShell itself crashed. Check the affected tenant in Intune before running the deployment again.

Do not change assignments while an app is updating. The script rechecks assignments before removal, but it can miss edits made in those same seconds.

Publishing a corrected app beside the old entry with `-Upload` leaves the new entry without assignments. The batch sets `AssignmentWarning` at the end of the tenant's run, so the flag stays false if the run times out or crashes before that. The tenant status shows `Assignment warning` only if nothing was skipped or failed. If a tenant shows `Assignment warning` or its `AssignmentWarning` flag is true, check its app assignments manually in Intune because rerunning the batch does not repeat the copy for an app that is already current.

This first release provides batch automation, not website tenant switching. Automated tests exercise isolated child processes and failure handling. Graph reads were verified against the lab tenant; no live cross-tenant deployments were performed as part of validation.
