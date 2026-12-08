# Version-aware vulnerability reports

When the PowerShell CLI finds an update to an existing app, it compares both the installed and target versions with the CVE dataset. The report separates vulnerabilities fixed by the update, persisting after it, newly introduced by it, and indeterminate records. CVEs affecting neither version are hidden unless `-ShowAllCves` is set.

Numeric dotted versions, including more than four segments, are supported. Two proven bundle decorations also use their numeric release core for CVE evaluation: canonical `release(AB12)` with exactly four uppercase hexadecimal characters including A–F, and canonical three-component `release-stable.N`. Decorated components have at most nine digits and no leading zeros. This applies to both installed and target versions; CVE range bounds must remain numeric. Other suffixes, `(build N)` and `+N` remain indeterminate. Explicit inclusive/exclusive range boundaries are respected; `fixed_version` supplies an exclusive upper bound when no end is present. A start-only range remains assessable. Missing, malformed, contradictory, or nonnumeric ranges are indeterminate. The report does not infer ranges from vulnerability descriptions or establish exposure beyond the supplied dataset.

High/critical or KEV-listed indeterminate records are shown individually as “unable to confirm exposure.” Lower-severity indeterminate records are collapsed into a count. Missing CVE data is reported as unavailable, not as evidence of safety.

## Optional update holds

No updates are held by default. Enable an explicit policy:

```powershell
./IntuneBrew.ps1 -UpdateAll -SecurityHoldLevel High -ConfigFile ./credentials.json -NonInteractive
```

`-SecurityHoldLevel` accepts `None`, `Medium`, `High`, or `Critical`. A hold applies only if an update introduces a newly assessable vulnerability at or above that level. An introduced KEV vulnerability also triggers a hold whenever a level other than `None` is selected. A vulnerability already affecting the installed version does not hold the update. Unknown ranges never trigger a hold.

Held apps are removed from upload selection and reported by name. Other selected apps continue. Exit code 2 indicates one or more held updates, including when every selected update is held. `-IgnoreSecurityHold` explicitly overrides the policy for that run. `-ShowAllCves` changes display only and does not alter hold decisions.

The CLI and Azure Automation Runbook use identical CVE range and hold evaluators, checked by regression tests. The website does not enforce this hold policy. The CLI uses `CVE/<key>.json` in the current working directory whenever that file exists. If it is absent for a catalog manifest, including in an `Install-Script` installation, the CLI reads the compact `CVE-Holds/<key>.json` feed from the fixed public trust root `https://raw.githubusercontent.com/ugurkocde/IntuneBrew/main/` used by the catalog. Requests disallow redirects and share a 20-second deadline across headers and body. The response is limited to 16 MiB of UTF-8 JSON. For installers selected with `-LocalFilePath` and manifests loaded through `-LocalJsonDirectory`, CVE lookup uses only the local file. If that file is absent, CVE data is reported as unavailable.

The CLI lowercases the key and replaces spaces with underscores for both local and published filenames. For the published feed, the normalized key must start with an ASCII lowercase letter or digit and may contain only those characters, periods, underscores, and hyphens. Consecutive periods are disallowed. The feed's `app_key` must match the normalized key exactly.

A 404 reports CVE data as unavailable and applies no automatic hold. An invalid normalized key for the remote lookup, a malformed local file, or any other download or validation failure triggers a data-error hold when a hold level is configured. `-IgnoreSecurityHold` overrides that hold.

## Azure Automation Runbook

Set these optional Automation variables:

| Variable | Values | Default |
| --- | --- | --- |
| `SecurityHoldLevel` | `None`, `Medium`, `High`, `Critical` (case-insensitive) | `None` |
| `IgnoreSecurityHold` | Boolean, or the exact string `true`/`false` | `false` |

Invalid settings stop the run before authentication or Graph calls. No policy is enabled by default. When configured, each update candidate reads `CVE-Holds/<manifest-key>.json` from the same fixed GitHub repository/main trust root as its app manifest. Requests disallow redirects, share one 20-second deadline across the response headers and full body, and accept at most 16 MiB of strict UTF-8 JSON. A missing CVE file (404) is logged as unavailable and does not automatically hold, matching the CLI. Transport failures, non-200/non-404 responses, oversized bodies, invalid JSON and malformed dataset records hold that app. Neither missing data nor an indeterminate range establishes safety. The explicit override also bypasses a data-error hold, with a warning for each affected app.

Both display-name and bundle-ID matching paths assess the installed and target versions. Held updates are skipped and reported before `MaxAppsPerRun` and assignment reads; other updates continue. An all-held Runbook run exits successfully without an interactive prompt and rechecks holds on its next scheduled run. The CLI retains its existing exit code 2 for held updates.

The Runbook retains the manifest and its URL at discovery and uploads that exact assessed version, even if the catalog changes later or another manifest shares its display name. The feed and manifest still come from moving `main` at separate instants; this is not a transactional security-data snapshot. Review upstream data and pilot changes before enabling unattended holds; this is a version-based advisory, not a complete security assessment.

The complete CVE JSON feed is parsed in memory. The byte limit bounds the response, not peak process memory: parsing and vulnerability evaluation can use substantially more memory, alongside the Graph modules. Azure Automation cloud sandboxes have a [400 MB memory limit](https://learn.microsoft.com/en-us/azure/automation/automation-subscription-limits-faq). Measure the largest current feed with the modules loaded in the actual cloud sandbox or Hybrid Worker before enabling holds there; a local test does not establish that runtime's memory headroom.

The Runbook and the CLI remote fallback read the compact `CVE-Holds/<key>.json` feed with `ConvertFrom-Json`. The CLI reads the full dataset when using a local copy. The producer retains every vulnerability record and only the eight evaluator fields. Schema version 1 includes the exact app key and SHA256 of the full file bytes. The workflow verifies every full/compact pair before staging and again after each rebase; CI repeats that check and compares evaluator decisions across all current apps. The source digest records provenance; remote readers validate the digest format without fetching the full file.

Ambiguous keys (empty, non-ASCII, case duplicates or evaluator field spelling variants) abort compact publication, preserving previous paired data. Missing compact feeds retain the existing 404 warning with no automatic hold; malformed envelopes and other transport errors hold configured updates. Full and compact files are introduced together. The response cap remains 16 MiB, and the controlled Windows Automation acceptance bar remains 300 MiB for the larger peak working set or peak commit.
