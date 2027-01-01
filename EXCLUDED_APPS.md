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
| 4K Slideshow Maker, 4K Stogram, 4K Video Downloader, 4K Video to MP3, ABBYY FineReader PDF, Ableton Live Lite, Ableton Live Suite, Android File Transfer | Temporarily withdrawn. Intune detection fails because the catalog version differs from the app version in the published file. |
| Axure RP, Binary Ninja, Bitrix24, Boom 3D, Brave, CapCut, DataGraph, Defold | Temporarily withdrawn. Intune detection fails because the catalog version differs from the app version in the published file. |
| Disk Drill, DOSBox, Eclipse Installer, Eudic, FileMaker Pro, Floorp browser, Fontlab, Free Download Manager | Temporarily withdrawn. Intune detection fails because the catalog version differs from the app version in the published file. |
| Google Ads Editor, Google Web Designer, Guilded, Hopper Disassembler, Hoppscotch, Keybase, Kodi, Lark | Temporarily withdrawn. Intune detection fails because the catalog version differs from the app version in the published file. |
| Meld for macOS, Mozilla Firefox Developer Edition, muCommander, Opal Composer, PrusaSlicer, Qobuz, Raspberry Pi Imager, REAPER | Temporarily withdrawn. Intune detection fails because the catalog version differs from the app version in the published file. |
| Resilio Sync, Rhinoceros, RoboForm, Royal TSX, Screaming Frog SEO Spider, ShurePlus MOTIV, SigmaOS, SiliconMotion InstantView | Temporarily withdrawn. Intune detection fails because the catalog version differs from the app version in the published file. |
| Sonos S2, Stoplight Studio, TeamViewer QuickSupport, Trae, Ungoogled Chromium, Waterfox, WeChat for Mac, XMind | Temporarily withdrawn. Intune detection fails because the catalog version differs from the app version in the published file. |
| AppGate SDP Client for macOS, Chrome Remote Desktop, ClickShare, CrossOver, DevToys, ELAN, EtreCheck, FreeMacSoft AppCleaner | Temporarily withdrawn. Intune detection fails because the catalog version differs from the app version in the published file. |
| GitHub Desktop, Google Drive, iStats Menus, Jump Desktop, MailMate, Malwarebytes for Mac, Mimecast for Mac, mitmproxy | Temporarily withdrawn. Intune detection fails because the catalog version differs from the app version in the published file. |
| Paintbrush, Parallels Client, Philips Hue Sync, Plex, Plex HTPC, Plex Media Server, PlistEdit Pro, Positron | Temporarily withdrawn. Intune detection fails because the catalog version differs from the app version in the published file. |
| Stellarium, Sublime Merge, Sublime Text, SyncMate, Tabula, Twingate, VPN Tracker 365, WezTerm | Temporarily withdrawn. Intune detection fails because the catalog version differs from the app version in the published file. |
| Android NDK, Calmly Writer, CloudCompare, CnCNet: Classic Command & Conquer, Eclipse IDE for Java and DSL Developers, Eclipse IDE for Java EE Developers, Eclipse IDE for PHP Developers, Eclipse Modeling Tools | Temporarily withdrawn. The catalog bundle ID does not belong to the app in the published file. |
| Jellyfin, KiCad, Kobo, Nektony MacCleaner Pro, Oka Unarchiver, OpenShot Video Editor, Orca Slicer, QuickLook Video | Temporarily withdrawn. The catalog bundle ID does not belong to the app in the published file. |
| SketchUp, SoundAnchor, Starface | Temporarily withdrawn. The catalog bundle ID does not belong to the app in the published file. |
| Adobe Creative Cloud, Amazon Music, Backblaze, Box Tools, HMA! VPN, OpenWebStart, SmartBear SoapUI | Temporarily withdrawn. The published file contains an installer but no copy of the app itself. |
| Logitech G HUB, OverSight, Private Internet Access | Temporarily withdrawn. The published file contains an installer but no copy of the app itself. |
| cardPresso | Temporarily withdrawn. The vendor ZIP does not match the Homebrew checksum. The app has no version for Intune to compare. |
| Claude Code, Steam | Temporarily withdrawn. The published file is not a disk image. |
| ExpressVPN | Temporarily withdrawn. The published file is an installer app that must run with administrator rights. |
| Contexts | Vendor installer fails TLS validation. |
| jamovi | Vendor installer redirects to an HTML error page. |
| BusyContacts | Published artifact contains AppleDouble metadata instead of a macOS installer. |
| Postbox | Vendor installer host cannot be reached. |
| Real VNC Viewer, CHIRP, Dynalist, fig, Nocturnal, Yubikey Manager, Swifty, Cleartext, Debookee, NotchNook | Homebrew casks were removed; historical records remain deprecated. |
| SuperDuper! | Excluded from catalog at owner request. |

To re-enable an app, resolve its blocker and validate the package and detection metadata. For temporary withdrawals, remove the token from `WITHDRAWN_CASKS` so successful collection clears the deprecation flags. For the retired rhino, cncnet and qlvideo casks, also restore a working source. For other exclusions, restore any removed collector URL and clear applicable exclusion flags before publication. Apps excluded at owner request are listed in `EXCLUDED_CASKS` in `.github/scripts/request_sources.py` and stay excluded. No license agreement is accepted automatically.
