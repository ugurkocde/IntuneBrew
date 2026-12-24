# Excluded applications

The following apps are intentionally excluded from collection, packaging, and the supported catalog. Where historical metadata exists, it is retained with the existing `deprecated` flag; this does not mean the vendor discontinued them.

| Application | Reason |
|---|---|
| Mendeley Reference Manager | Explicitly excluded after persistent HTTP 403 from GitHub-hosted download checks. The vendor file remains valid locally; historical metadata is retained. |
| Visual Paradigm | Homebrew-pinned vendor build was deleted (HTTP 404); current vendor builds have no supported catalog source. Historical metadata is retained. |
| Antigen | Deprecated Homebrew formula with no supported IntuneBrew packaging recipe; never published as a catalog app. Historical logo is retained. |
| FileZilla | Explicitly excluded. The submitted download URL expires and is unsuitable for unattended daily synchronization. |
| Murus Firewall | Disk image requires explicit vendor license acceptance. |
| Switch Audio Converter | Disk image requires explicit vendor license acceptance. |
| RawTherapee | Disk image requires explicit license acceptance. |
| Autodesk Fusion 360 | Public download is a bootstrap app, not the required deployable installer. |
| Send to Kindle | Vendor download returns HTTP 403. |
| Avast Secure Browser | Vendor installer returns HTTP 404. |
| Android Studio | Temporarily withdrawn. Intune detection fails because the catalog version differs from the version in the app bundle. Historical metadata is retained. |
| Contexts | Vendor installer fails TLS validation. |
| jamovi | Vendor installer redirects to an HTML error page. |
| BusyContacts | Published artifact contains AppleDouble metadata instead of a macOS installer. |
| Postbox | Vendor installer host cannot be reached. |
| Real VNC Viewer, CHIRP, Dynalist, fig, Nocturnal, Yubikey Manager, Swifty, Cleartext, Debookee, NotchNook | Homebrew casks were removed; historical records remain deprecated. |

Re-enabling an app requires resolving its blocker, restoring its collector URL, clearing its exclusion flags, and validating its package before publication. No license agreement is accepted automatically.

