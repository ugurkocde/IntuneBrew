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
| AdLock, Packages, Tenable Nessus Agent, Oracle VirtualBox | Temporarily withdrawn. Our packaging treats a PKG installer in a DMG as a drag-and-drop app. |
| Adobe Digital Editions | Temporarily withdrawn. The installer refuses to run on Macs with Apple silicon and macOS 27 or later. |
| AdGuard, Adobe DNG Converter, Piriform CCleaner, Dorico, Google Earth Pro, Synology Drive, TeamViewer Host | Temporarily withdrawn. Our packaging treats a PKG installer in a DMG as a drag-and-drop app. The catalog version also differs from the app version. |
| Azul Zulu Java Standard Edition Development Kit | Temporarily withdrawn. Our packaging treats a PKG installer in a DMG as a drag-and-drop app. The PKG installs no app. |
| ChronoSync | Temporarily withdrawn. Our packaging treats a PKG installer in a DMG as a drag-and-drop app. The DMG also contains an uninstaller PKG that our packaging could select. |
| GPG Suite, Omnissa Horizon Client, SimplySign Desktop | Temporarily withdrawn. Our packaging uses a bundle ID and version that do not belong to the app. |
| Garmin Express | Temporarily withdrawn. Our packaging treats a PKG installer in a DMG as a drag-and-drop app. Our packaging would select a background service for detection. |
| Insta360 Studio | Temporarily withdrawn. Our published package does not contain the app. |
| Oracle Java Standard Edition Development Kit, Orka CLI | Temporarily withdrawn. Our packaging targets a bundle ID absent from the package, which installs no app. |
| Santa | Temporarily withdrawn. The installer can delay moving the app to its final place, so Intune may not detect it after the installation. |
| VeraCrypt | Temporarily withdrawn. Our packaging treats a PKG installer in a DMG as a drag-and-drop app. A folder on the DMG also blocks packaging. |
| macFUSE | Temporarily withdrawn. Our packaging treats a PKG installer in a DMG as a drag-and-drop app. There is no app with a usable bundle ID or version for detection. |
| Contexts | Vendor installer fails TLS validation. |
| jamovi | Vendor installer redirects to an HTML error page. |
| BusyContacts | Published artifact contains AppleDouble metadata instead of a macOS installer. |
| Postbox | Vendor installer host cannot be reached. |
| Real VNC Viewer, CHIRP, Dynalist, fig, Nocturnal, Yubikey Manager, Swifty, Cleartext, Debookee, NotchNook | Homebrew casks were removed; historical records remain deprecated. |

To re-enable an app, resolve its blocker and validate the package and detection metadata. For temporary withdrawals, remove the token from `WITHDRAWN_CASKS` so successful collection clears the deprecation flags. For other exclusions, restore any removed collector URL and clear applicable exclusion flags before publication. No license agreement is accepted automatically.
