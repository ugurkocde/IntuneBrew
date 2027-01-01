import json
import contextlib
from bisect import bisect_right
import fcntl
import io
import math
import stat
import os
import plistlib
import shutil
import sys
import signal
import threading
import time
import requests
from urllib3.util.retry import Retry
import re
import fileinput
from pathlib import Path
import subprocess
from datetime import datetime, timezone
from dataclasses import dataclass
import hashlib
import tempfile
import unicodedata
from concurrent.futures import ThreadPoolExecutor, as_completed
import urllib.error
import urllib.request
from urllib.parse import urlparse, unquote, parse_qs, urlencode, urljoin
import xml.etree.ElementTree as ET
from request_sources import (excluded_app, is_excluded, source_token, FORMULA_RECIPES,
                             FORMULA_NAMES, FORMULA_PUBLISHERS, CASK_NAMES)
from version_relation import (BundleObservation, InspectionRefusal, PriorEntry, ReconcileInput,
                              CATALOG_CONSUMER_CAPABILITIES, plan, reconcile,
                              numeric_suffix_relationship, SignedBundleObservation,
                              identity_plan, reconcile_identity, IDENTITY_INSPECTOR_VERSION, INSPECTOR_VERSION,
                              RecoveryInput, availability_recovery, versioned_dmg_url,
                              signed_mutable_dmg_version, valid_build_only_version)


def get_filename_from_url(url, app_name=None, version=None, default_ext=".dmg"):
    """
    Extract a proper filename from a URL, handling query parameters and edge cases.

    Args:
        url: The download URL
        app_name: Optional app name to use if filename cannot be determined
        version: Optional version to include in generated filename
        default_ext: Default extension if none can be determined (default: .dmg)

    Returns:
        A proper filename with extension
    """
    # Parse the URL to get just the path (without query params or fragments)
    parsed = urlparse(url)
    path = unquote(parsed.path)

    # Get the basename from the path
    filename = os.path.basename(path)

    # Check if the filename has a valid extension
    valid_extensions = ['.dmg', '.pkg', '.zip', '.app', '.tar.gz', '.tar.xz', '.tar.bz2', '.tbz']
    has_valid_ext = any(filename.lower().endswith(ext) for ext in valid_extensions)

    # If no valid extension found, try to construct a proper filename
    if not has_valid_ext or not filename or filename in ['download', 'latest']:
        if app_name:
            # Construct filename from app name and version
            safe_name = app_name.replace(' ', '-')
            if version:
                filename = f"{safe_name}-{version}{default_ext}"
            else:
                filename = f"{safe_name}{default_ext}"
        else:
            # Fallback: use the original basename but add extension if missing
            if not filename or '?' in filename or filename in ['download', 'latest']:
                filename = f"download{default_ext}"
            elif '.' not in filename:
                filename = f"{filename}{default_ext}"

    return filename


# List of apps that should preserve their fileName field (not be overwritten)
preserve_filename_apps = [
    "tenable_nessus_agent"
]


@dataclass(frozen=True)
class StableSource:
    url: str
    team_id: str
    hosts: frozenset


# Publisher/source metadata only: no release, checksum or artifact-size pins.
VENDOR_STABLE_SOURCES = {
    'rotato': StableSource('https://rotato.app/download/latest', 'UDGLB23X37',
                           frozenset({'rotato.app', 'download.rota.to'})),
}

# Spotify's official ARM64 endpoint rotates without a versioned redirect or checksum.
SPOTIFY_DMG_URL = 'https://download.scdn.co/SpotifyARM64.dmg'
SPOTIFY_BUNDLE_ID = 'com.spotify.client'
SPOTIFY_TEAM_ID = '2FNC3A47ZF'

# zip, tar etc
app_urls = [
    "https://formulae.brew.sh/api/cask/chatgpt.json",
    "https://formulae.brew.sh/api/cask/signal.json",
    "https://formulae.brew.sh/api/cask/medis.json",
    "https://formulae.brew.sh/api/cask/sourcetree.json",
    "https://formulae.brew.sh/api/cask/sequel-ace.json",
    "https://formulae.brew.sh/api/cask/textmate.json",
    "https://formulae.brew.sh/api/cask/free-ruler.json",
    "https://formulae.brew.sh/api/cask/superlist.json",
    "https://formulae.brew.sh/api/cask/viz.json",
    "https://formulae.brew.sh/api/cask/huggingchat.json",
    "https://formulae.brew.sh/api/cask/gather.json",
    "https://formulae.brew.sh/api/cask/flowvision.json",
    "https://formulae.brew.sh/api/cask/copyclip.json",
    "https://formulae.brew.sh/api/cask/batfi.json",
    "https://formulae.brew.sh/api/cask/bleunlock.json",
    "https://formulae.brew.sh/api/cask/loom.json",
    "https://formulae.brew.sh/api/cask/loop.json",
    "https://formulae.brew.sh/api/cask/elgato-capture-device-utility.json",
    "https://formulae.brew.sh/api/cask/godspeed.json",
    "https://formulae.brew.sh/api/cask/hey-desktop.json",
    "https://formulae.brew.sh/api/cask/tex-live-utility.json",
    "https://formulae.brew.sh/api/cask/deskpad.json",
    "https://formulae.brew.sh/api/cask/windowkeys.json",
    "https://formulae.brew.sh/api/cask/huly.json",
    "https://formulae.brew.sh/api/cask/asset-catalog-tinkerer.json",
    "https://formulae.brew.sh/api/cask/forecast.json",
    "https://formulae.brew.sh/api/cask/last-window-quits.json",
    "https://formulae.brew.sh/api/cask/taskbar.json",
    "https://formulae.brew.sh/api/cask/superwhisper.json",
    "https://formulae.brew.sh/api/cask/notesollama.json",
    "https://formulae.brew.sh/api/cask/oversight.json",
    "https://formulae.brew.sh/api/cask/pronotes.json",
    "https://formulae.brew.sh/api/cask/hammerspoon.json",
    "https://formulae.brew.sh/api/cask/swift-shift.json",
    "https://formulae.brew.sh/api/cask/splice.json",
    "https://formulae.brew.sh/api/cask/screenfocus.json",
    "https://formulae.brew.sh/api/cask/teacode.json",
    "https://formulae.brew.sh/api/cask/abstract.json",
    "https://formulae.brew.sh/api/cask/macpass.json",
    "https://formulae.brew.sh/api/cask/marsedit.json",
    "https://formulae.brew.sh/api/cask/neofinder.json",
    "https://formulae.brew.sh/api/cask/netiquette.json",
    "https://formulae.brew.sh/api/cask/nova.json",
    "https://formulae.brew.sh/api/cask/overflow.json",
    "https://formulae.brew.sh/api/cask/platypus.json",
    "https://formulae.brew.sh/api/cask/plistedit-pro.json",
    "https://formulae.brew.sh/api/cask/principle.json",
    "https://formulae.brew.sh/api/cask/qlab.json",
    "https://formulae.brew.sh/api/cask/rode-connect.json",
    "https://formulae.brew.sh/api/cask/rode-central.json",
    "https://formulae.brew.sh/api/cask/sqlpro-for-mssql.json",
    "https://formulae.brew.sh/api/cask/sqlpro-for-postgres.json",
    "https://formulae.brew.sh/api/cask/sqlpro-for-mysql.json",
    "https://formulae.brew.sh/api/cask/sqlpro-for-sqlite.json",
    "https://formulae.brew.sh/api/cask/sqlpro-studio.json",
    "https://formulae.brew.sh/api/cask/silentknight.json",
    "https://formulae.brew.sh/api/cask/homerow.json",
    "https://formulae.brew.sh/api/cask/paintbrush.json",
    "https://formulae.brew.sh/api/cask/mattermost.json",
    "https://formulae.brew.sh/api/cask/flycut.json",
    "https://formulae.brew.sh/api/cask/sublime-merge.json",
    "https://formulae.brew.sh/api/cask/netnewswire.json",
    "https://formulae.brew.sh/api/cask/love.json",
    "https://formulae.brew.sh/api/cask/block-goose.json",
    "https://formulae.brew.sh/api/cask/shortcat.json",
    "https://formulae.brew.sh/api/cask/copilot-for-xcode.json",
    "https://formulae.brew.sh/api/cask/macs-fan-control.json",
    "https://formulae.brew.sh/api/cask/plex.json",
    "https://formulae.brew.sh/api/cask/macwhisper.json",
    "https://formulae.brew.sh/api/cask/reactotron.json",
    "https://formulae.brew.sh/api/cask/macdown.json",
    "https://formulae.brew.sh/api/cask/middleclick.json",
    "https://formulae.brew.sh/api/cask/openmtp.json",
    "https://formulae.brew.sh/api/cask/pearcleaner.json",
    "https://formulae.brew.sh/api/cask/notunes.json",
    "https://formulae.brew.sh/api/cask/keycastr.json",
    "https://formulae.brew.sh/api/cask/itsycal.json",
    "https://formulae.brew.sh/api/cask/vimr.json",
    "https://formulae.brew.sh/api/cask/audio-hijack.json",
    "https://formulae.brew.sh/api/cask/visual-studio-code.json",
    "https://formulae.brew.sh/api/cask/microsoft-azure-storage-explorer.json",
    "https://formulae.brew.sh/api/cask/figma.json",
    "https://formulae.brew.sh/api/cask/postman.json",
    "https://formulae.brew.sh/api/cask/fantastical.json",
    "https://formulae.brew.sh/api/cask/iterm2.json",
    "https://formulae.brew.sh/api/cask/sublime-text.json",
    "https://formulae.brew.sh/api/cask/vivaldi.json",
    "https://formulae.brew.sh/api/cask/github.json",
    "https://formulae.brew.sh/api/cask/transmit.json",
    "https://formulae.brew.sh/api/cask/1password.json",
    "https://formulae.brew.sh/api/cask/alfred.json",
    "https://formulae.brew.sh/api/cask/asana.json",
    "https://formulae.brew.sh/api/cask/arc.json",
    "https://formulae.brew.sh/api/cask/azure-data-studio.json",
    "https://formulae.brew.sh/api/cask/bartender.json",
    "https://formulae.brew.sh/api/cask/basecamp.json",
    "https://formulae.brew.sh/api/cask/domzilla-caffeine.json",
    "https://formulae.brew.sh/api/cask/claude.json",
    "https://formulae.brew.sh/api/cask/cursor.json",
    "https://formulae.brew.sh/api/cask/flux-app.json",
    "https://formulae.brew.sh/api/cask/gitkraken.json",
    "https://formulae.brew.sh/api/cask/godot.json",
    "https://formulae.brew.sh/api/cask/hp-easy-admin.json",
    "https://formulae.brew.sh/api/cask/notion-calendar.json",
    "https://formulae.brew.sh/api/cask/ollama-app.json",
    "https://formulae.brew.sh/api/cask/pdf-expert.json",
    "https://formulae.brew.sh/api/cask/wine-stable.json",
    "https://formulae.brew.sh/api/cask/alt-tab.json",
    "https://formulae.brew.sh/api/cask/maccy.json",
    "https://formulae.brew.sh/api/cask/whatsapp.json",
    "https://formulae.brew.sh/api/cask/mitmproxy.json",
    "https://formulae.brew.sh/api/cask/telegram.json",
    "https://formulae.brew.sh/api/cask/jordanbaird-ice.json",
    "https://formulae.brew.sh/api/cask/appcleaner.json",
    "https://formulae.brew.sh/api/cask/cyberduck.json",
    "https://formulae.brew.sh/api/cask/logi-options+.json",
    "https://formulae.brew.sh/api/cask/mountain-duck.json",
    "https://formulae.brew.sh/api/cask/acorn.json",
    "https://formulae.brew.sh/api/cask/menubar-stats.json",
    "https://formulae.brew.sh/api/cask/sketch.json",
    "https://formulae.brew.sh/api/cask/jumpcut.json",
    "https://formulae.brew.sh/api/cask/daisydisk.json",
    "https://formulae.brew.sh/api/cask/cleanmymac.json",
    "https://formulae.brew.sh/api/cask/bettertouchtool.json",
    "https://formulae.brew.sh/api/cask/battle-net.json",
    "https://formulae.brew.sh/api/cask/betterzip.json",
    "https://formulae.brew.sh/api/cask/blip.json",
    "https://formulae.brew.sh/api/cask/boop.json",
    "https://formulae.brew.sh/api/cask/busycal.json",
    "https://formulae.brew.sh/api/cask/beeper.json",
    "https://formulae.brew.sh/api/cask/airfoil.json",
    "https://formulae.brew.sh/api/cask/angry-ip-scanner.json",
    "https://formulae.brew.sh/api/cask/home-assistant.json",
    "https://formulae.brew.sh/api/cask/hyper.json",
    "https://formulae.brew.sh/api/cask/fsmonitor.json",
    "https://formulae.brew.sh/api/cask/fission.json",
    "https://formulae.brew.sh/api/cask/geekbench.json",
    "https://formulae.brew.sh/api/cask/geekbench-ai.json",
    "https://formulae.brew.sh/api/cask/gemini.json",
    "https://formulae.brew.sh/api/cask/coderunner.json",
    "https://formulae.brew.sh/api/cask/devtoys.json",
    "https://formulae.brew.sh/api/cask/drivedx.json",
    "https://formulae.brew.sh/api/cask/dropshare.json",
    "https://formulae.brew.sh/api/cask/easyfind.json",
    "https://formulae.brew.sh/api/cask/beyond-compare.json",
    "https://formulae.brew.sh/api/cask/bettermouse.json",
    "https://formulae.brew.sh/api/cask/logitech-g-hub.json",
    "https://formulae.brew.sh/api/cask/jumpshare.json",
    "https://formulae.brew.sh/api/cask/keyclu.json",
    "https://formulae.brew.sh/api/cask/nucleo.json",
    "https://formulae.brew.sh/api/cask/spline.json",
    "https://formulae.brew.sh/api/cask/mac-mouse-fix.json",
    "https://formulae.brew.sh/api/cask/amazon-workspaces.json",
    "https://formulae.brew.sh/api/cask/propresenter.json",
    # New ZIP/Archive apps (batch 1 - 37 apps)
    "https://formulae.brew.sh/api/cask/affinity-designer.json",
    "https://formulae.brew.sh/api/cask/affinity-photo.json",
    "https://formulae.brew.sh/api/cask/affinity-publisher.json",
    "https://formulae.brew.sh/api/cask/carbon-copy-cloner.json",
    "https://formulae.brew.sh/api/cask/coconutbattery.json",
    "https://formulae.brew.sh/api/cask/dash.json",
    "https://formulae.brew.sh/api/cask/devonthink.json",
    "https://formulae.brew.sh/api/cask/element.json",
    "https://formulae.brew.sh/api/cask/forklift.json",
    "https://formulae.brew.sh/api/cask/front.json",
    "https://formulae.brew.sh/api/cask/fsnotes.json",
    "https://formulae.brew.sh/api/cask/gitbutler.json",
    "https://formulae.brew.sh/api/cask/glyphs.json",
    "https://formulae.brew.sh/api/cask/iconjar.json",
    "https://formulae.brew.sh/api/cask/imageoptim.json",
    "https://formulae.brew.sh/api/cask/jump-desktop.json",
    "https://formulae.brew.sh/api/cask/kaleidoscope.json",
    "https://formulae.brew.sh/api/cask/keyboard-maestro.json",
    "https://formulae.brew.sh/api/cask/knockknock.json",
    "https://formulae.brew.sh/api/cask/loopback.json",
    "https://formulae.brew.sh/api/cask/min.json",
    "https://formulae.brew.sh/api/cask/monodraw.json",
    "https://formulae.brew.sh/api/cask/orion.json",
    "https://formulae.brew.sh/api/cask/paste.json",
    "https://formulae.brew.sh/api/cask/popclip.json",
    "https://formulae.brew.sh/api/cask/rightfont.json",
    "https://formulae.brew.sh/api/cask/soundsource.json",
    "https://formulae.brew.sh/api/cask/swinsian.json",
    "https://formulae.brew.sh/api/cask/the-unarchiver.json",
    "https://formulae.brew.sh/api/cask/tower.json",
    "https://formulae.brew.sh/api/cask/tripmode.json",
    "https://formulae.brew.sh/api/cask/tunnelbear.json",
    "https://formulae.brew.sh/api/cask/workflowy.json",
    "https://formulae.brew.sh/api/cask/yattee.json",
    "https://formulae.brew.sh/api/cask/yoink.json",
    # New ZIP/Archive apps (batch 2 - 33 apps)
    "https://formulae.brew.sh/api/cask/altair-graphql-client.json",
    "https://formulae.brew.sh/api/cask/castr.json",
    "https://formulae.brew.sh/api/cask/chromium.json",
    "https://formulae.brew.sh/api/cask/coherence-x.json",
    "https://formulae.brew.sh/api/cask/dockview.json",
    "https://formulae.brew.sh/api/cask/dropzone.json",
    "https://formulae.brew.sh/api/cask/ecamm-live.json",
    "https://formulae.brew.sh/api/cask/fastscripts.json",
    "https://formulae.brew.sh/api/cask/fluid.json",
    "https://formulae.brew.sh/api/cask/framer.json",
    "https://formulae.brew.sh/api/cask/guitar-pro.json",
    "https://formulae.brew.sh/api/cask/heptabase.json",
    "https://formulae.brew.sh/api/cask/iconset.json",
    "https://formulae.brew.sh/api/cask/mailmate.json",
    "https://formulae.brew.sh/api/cask/mailspring.json",
    "https://formulae.brew.sh/api/cask/openinterminal.json",
    "https://formulae.brew.sh/api/cask/rambox.json",
    "https://formulae.brew.sh/api/cask/reflect.json",
    "https://formulae.brew.sh/api/cask/remnote.json",
    "https://formulae.brew.sh/api/cask/scrivener.json",
    "https://formulae.brew.sh/api/cask/scroll-reverser.json",
    "https://formulae.brew.sh/api/cask/superhuman.json",
    "https://formulae.brew.sh/api/cask/tabby.json",
    "https://formulae.brew.sh/api/cask/tidal.json",
    "https://formulae.brew.sh/api/cask/ubar.json",
    "https://formulae.brew.sh/api/cask/unclutter.json",
    "https://formulae.brew.sh/api/cask/unite.json",
    "https://formulae.brew.sh/api/cask/wezterm.json",
    "https://formulae.brew.sh/api/cask/whimsical.json",
    "https://formulae.brew.sh/api/cask/workspaces.json",
    "https://formulae.brew.sh/api/cask/zeplin.json",
    # New ZIP/Archive apps (batch 3 - 35 apps)
    "https://formulae.brew.sh/api/cask/alloy.json",
    "https://formulae.brew.sh/api/cask/altserver.json",
    "https://formulae.brew.sh/api/cask/amadeus-pro.json",
    "https://formulae.brew.sh/api/cask/amie.json",
    "https://formulae.brew.sh/api/cask/android-commandlinetools.json",
    "https://formulae.brew.sh/api/cask/android-platform-tools.json",
    "https://formulae.brew.sh/api/cask/appgrid.json",
    "https://formulae.brew.sh/api/cask/apptivate.json",
    "https://formulae.brew.sh/api/cask/aurora-hdr.json",
    "https://formulae.brew.sh/api/cask/backuploupe.json",
    "https://formulae.brew.sh/api/cask/battery-buddy.json",
    "https://formulae.brew.sh/api/cask/bitbar.json",
    "https://formulae.brew.sh/api/cask/boinc.json",
    "https://formulae.brew.sh/api/cask/catch.json",
    "https://formulae.brew.sh/api/cask/choosy.json",
    "https://formulae.brew.sh/api/cask/colorsnapper.json",
    "https://formulae.brew.sh/api/cask/combine-pdfs.json",
    "https://formulae.brew.sh/api/cask/compositor.json",
    "https://formulae.brew.sh/api/cask/crossover.json",
    "https://formulae.brew.sh/api/cask/devkinsta.json",
    "https://formulae.brew.sh/api/cask/devonagent.json",
    "https://formulae.brew.sh/api/cask/elan.json",
    "https://formulae.brew.sh/api/cask/electron.json",
    "https://formulae.brew.sh/api/cask/electron-fiddle.json",
    "https://formulae.brew.sh/api/cask/elgato-control-center.json",
    "https://formulae.brew.sh/api/cask/envkey.json",
    "https://formulae.brew.sh/api/cask/evkey.json",
    "https://formulae.brew.sh/api/cask/1password-cli.json",
    "https://formulae.brew.sh/api/cask/activedock.json",
    "https://formulae.brew.sh/api/cask/amethyst.json",
    "https://formulae.brew.sh/api/cask/appium-inspector.json",
    "https://formulae.brew.sh/api/cask/bdash.json",
    "https://formulae.brew.sh/api/cask/bezel.json",
    "https://formulae.brew.sh/api/cask/blockblock.json",
    "https://formulae.brew.sh/api/cask/browserstacklocal.json",
    "https://formulae.brew.sh/api/cask/cacher.json",
    "https://formulae.brew.sh/api/cask/captin.json",
    "https://formulae.brew.sh/api/cask/cardhop.json",
    "https://formulae.brew.sh/api/cask/cellprofiler.json",
    "https://formulae.brew.sh/api/cask/chime.json",
    "https://formulae.brew.sh/api/cask/chipmunk.json",
    "https://formulae.brew.sh/api/cask/clocker.json",
    "https://formulae.brew.sh/api/cask/clockify.json",
    "https://formulae.brew.sh/api/cask/cork.json",
    "https://formulae.brew.sh/api/cask/customshortcuts.json",
    "https://formulae.brew.sh/api/cask/devonsphere-express.json",
    "https://formulae.brew.sh/api/cask/dictionaries.json",
    "https://formulae.brew.sh/api/cask/droplr.json",
    "https://formulae.brew.sh/api/cask/dupeguru.json",
    "https://formulae.brew.sh/api/cask/etrecheckpro.json",
    "https://formulae.brew.sh/api/cask/farrago.json",
    "https://formulae.brew.sh/api/cask/fastmail.json",
    "https://formulae.brew.sh/api/cask/file-juicer.json",
    "https://formulae.brew.sh/api/cask/freefilesync.json",
    "https://formulae.brew.sh/api/cask/gitfox.json",
    "https://formulae.brew.sh/api/cask/gitify.json",
    "https://formulae.brew.sh/api/cask/gpodder.json",
    "https://formulae.brew.sh/api/cask/graphicconverter.json",
    "https://formulae.brew.sh/api/cask/grids.json",
    "https://formulae.brew.sh/api/cask/helium.json",
    "https://formulae.brew.sh/api/cask/hidock.json",
    "https://formulae.brew.sh/api/cask/hot.json",
    "https://formulae.brew.sh/api/cask/imagej.json",
    "https://formulae.brew.sh/api/cask/iris.json",
    "https://formulae.brew.sh/api/cask/istat-menus.json",
    "https://formulae.brew.sh/api/cask/keepingyouawake.json",
    "https://formulae.brew.sh/api/cask/keyboardcleantool.json",
    "https://formulae.brew.sh/api/cask/latest.json",
    "https://formulae.brew.sh/api/cask/launchcontrol.json",
    "https://formulae.brew.sh/api/cask/lifesize.json",
    "https://formulae.brew.sh/api/cask/locationsimulator.json",
    "https://formulae.brew.sh/api/cask/lunasea.json",
    "https://formulae.brew.sh/api/cask/macjournal.json",
    "https://formulae.brew.sh/api/cask/macpacker.json",
    "https://formulae.brew.sh/api/cask/macsyzones.json",
    "https://formulae.brew.sh/api/cask/mactracker.json",
    "https://formulae.brew.sh/api/cask/melodics.json",
    "https://formulae.brew.sh/api/cask/memory.json",
    "https://formulae.brew.sh/api/cask/merlin-project.json",
    "https://formulae.brew.sh/api/cask/minisim.json",
    "https://formulae.brew.sh/api/cask/minstaller.json",
    "https://formulae.brew.sh/api/cask/mission-control-plus.json",
    "https://formulae.brew.sh/api/cask/mx-power-gadget.json",
    "https://formulae.brew.sh/api/cask/namechanger.json",
    "https://formulae.brew.sh/api/cask/native-access.json",
    "https://formulae.brew.sh/api/cask/netron.json",
    "https://formulae.brew.sh/api/cask/onlyoffice.json",
    "https://formulae.brew.sh/api/cask/openrct2.json",
    "https://formulae.brew.sh/api/cask/phoenix.json",
    "https://formulae.brew.sh/api/cask/photostickies.json",
    "https://formulae.brew.sh/api/cask/pibar.json",
    "https://formulae.brew.sh/api/cask/piezo.json",
    "https://formulae.brew.sh/api/cask/pingplotter.json",
    "https://formulae.brew.sh/api/cask/plex-htpc.json",
    "https://formulae.brew.sh/api/cask/plex-media-server.json",
    "https://formulae.brew.sh/api/cask/positron.json",
    "https://formulae.brew.sh/api/cask/powerphotos.json",
    "https://formulae.brew.sh/api/cask/pritunl.json",
    "https://formulae.brew.sh/api/cask/private-internet-access.json",
    "https://formulae.brew.sh/api/cask/prizmo.json",
    "https://formulae.brew.sh/api/cask/qlmarkdown.json",
    "https://formulae.brew.sh/api/cask/rapidapi.json",
    "https://formulae.brew.sh/api/cask/rapidweaver.json",
    "https://formulae.brew.sh/api/cask/reminders-menubar.json",
    "https://formulae.brew.sh/api/cask/remote-buddy.json",
    "https://formulae.brew.sh/api/cask/retrobatch.json",
    "https://formulae.brew.sh/api/cask/rewritebar.json",
    "https://formulae.brew.sh/api/cask/screen-studio.json",
    "https://formulae.brew.sh/api/cask/screenflick.json",
    "https://formulae.brew.sh/api/cask/secretive.json",
    "https://formulae.brew.sh/api/cask/selfcontrol.json",
    "https://formulae.brew.sh/api/cask/sentinel.json",
    "https://formulae.brew.sh/api/cask/setapp.json",
    "https://formulae.brew.sh/api/cask/shifty.json",
    "https://formulae.brew.sh/api/cask/sidenotes.json",
    "https://formulae.brew.sh/api/cask/simple-comic.json",
    "https://formulae.brew.sh/api/cask/simpledemviewer.json",
    "https://formulae.brew.sh/api/cask/sirimote.json",
    "https://formulae.brew.sh/api/cask/slidepad.json",
    "https://formulae.brew.sh/api/cask/sloth.json",
    "https://formulae.brew.sh/api/cask/smoothscroll.json",
    "https://formulae.brew.sh/api/cask/smultron.json",
    "https://formulae.brew.sh/api/cask/soulver.json",
    "https://formulae.brew.sh/api/cask/sparkle.json",
    "https://formulae.brew.sh/api/cask/squash.json",
    "https://formulae.brew.sh/api/cask/standard-notes.json",
    "https://formulae.brew.sh/api/cask/stellarium.json",
    "https://formulae.brew.sh/api/cask/stillcolor.json",
    "https://formulae.brew.sh/api/cask/subethaedit.json",
    "https://formulae.brew.sh/api/cask/sunsama.json",
    "https://formulae.brew.sh/api/cask/surge.json",
    "https://formulae.brew.sh/api/cask/swift-quit.json",
    "https://formulae.brew.sh/api/cask/swiftbar.json",
    "https://formulae.brew.sh/api/cask/syncmate.json",
    "https://formulae.brew.sh/api/cask/syntax-highlight.json",
    "https://formulae.brew.sh/api/cask/systhist.json",
    "https://formulae.brew.sh/api/cask/tabula.json",
    "https://formulae.brew.sh/api/cask/taccy.json",
    "https://formulae.brew.sh/api/cask/texshop.json",
    "https://formulae.brew.sh/api/cask/thumbsup.json",
    "https://formulae.brew.sh/api/cask/timescribe.json",
    "https://formulae.brew.sh/api/cask/tomatobar.json",
    "https://formulae.brew.sh/api/cask/trex.json",
    "https://formulae.brew.sh/api/cask/tuple.json",
    "https://formulae.brew.sh/api/cask/unicodechecker.json",
    "https://formulae.brew.sh/api/cask/vellum.json",
    "https://formulae.brew.sh/api/cask/versions.json",
    "https://formulae.brew.sh/api/cask/vnote.json",
    "https://formulae.brew.sh/api/cask/vpn-tracker-365.json",
    "https://formulae.brew.sh/api/cask/vysor.json",
    "https://formulae.brew.sh/api/cask/wavebox.json",
    "https://formulae.brew.sh/api/cask/whatroute.json",
    "https://formulae.brew.sh/api/cask/whisky.json",
    "https://formulae.brew.sh/api/cask/wins.json",
    "https://formulae.brew.sh/api/cask/wordservice.json",
    "https://formulae.brew.sh/api/cask/xattred.json",
    "https://formulae.brew.sh/api/cask/xmenu.json",
    "https://formulae.brew.sh/api/cask/yippy.json",
    "https://formulae.brew.sh/api/cask/zight.json",
    "https://formulae.brew.sh/api/cask/notion-mail.json",
    # codex-app is the desktop app. The plain codex CLI uses a distinct deployment
    # name and an explicit archive packaging recipe so the two cannot overwrite.
    "https://formulae.brew.sh/api/cask/codex-app.json",
    "https://formulae.brew.sh/api/cask/clickshare.json",
    "https://formulae.brew.sh/api/cask/pppc-utility.json",
    "https://formulae.brew.sh/api/cask/battery.json",
    "https://formulae.brew.sh/api/cask/music-decoy.json",
    "https://formulae.brew.sh/api/cask/thebrowsercompany-dia.json",
    "https://formulae.brew.sh/api/cask/affinity.json",
    "https://formulae.brew.sh/api/cask/meta.json",
    "https://formulae.brew.sh/api/cask/sipgate.json",
    "https://formulae.brew.sh/api/cask/support.json",
    "https://formulae.brew.sh/api/cask/thaw.json",
    "https://formulae.brew.sh/api/cask/copilot-cli.json",
    "https://formulae.brew.sh/api/cask/ddpm.json",
    "https://formulae.brew.sh/api/cask/monotype.json",
    "https://formulae.brew.sh/api/formula/azure-cli.json",
    "https://formulae.brew.sh/api/formula/git-gui.json",
    "https://formulae.brew.sh/api/cask/whatcable.json",
    "https://formulae.brew.sh/api/cask/codex.json",
    "https://formulae.brew.sh/api/cask/homebrew-app.json",
    "https://formulae.brew.sh/api/cask/github-copilot-app.json",
    "https://formulae.brew.sh/api/cask/plezy.json",
    "https://formulae.brew.sh/api/cask/font-hack-nerd-font.json",
    "https://formulae.brew.sh/api/cask/glean.json",
    "https://formulae.brew.sh/api/cask/shichizip.json",
    "https://formulae.brew.sh/api/cask/qoder.json",
    "https://formulae.brew.sh/api/cask/appflowy.json",
    "https://formulae.brew.sh/api/cask/wondershare-edrawmax.json",
    "https://formulae.brew.sh/api/cask/fing.json",
    "https://formulae.brew.sh/api/cask/hiddenbar.json",
    "https://formulae.brew.sh/api/cask/mos.json",
    "https://formulae.brew.sh/api/cask/neo-network-utility.json",
    "https://formulae.brew.sh/api/cask/one-switch.json",
    "https://formulae.brew.sh/api/cask/popchar.json",
    "https://formulae.brew.sh/api/cask/vox.json",
    "https://formulae.brew.sh/api/cask/vscodium.json",
    "https://formulae.brew.sh/api/cask/jamie.json",
    "https://formulae.brew.sh/api/cask/mimecast.json",
]

# DMG
homebrew_cask_urls = [
    "https://formulae.brew.sh/api/cask/opencode-desktop.json",
    "https://formulae.brew.sh/api/cask/getoutline.json",
    "https://formulae.brew.sh/api/cask/ok-json.json",
    "https://formulae.brew.sh/api/cask/keybase.json",
    "https://formulae.brew.sh/api/cask/houdahspot.json",
    "https://formulae.brew.sh/api/cask/antigravity.json",
    "https://formulae.brew.sh/api/cask/espanso.json",
    "https://formulae.brew.sh/api/cask/camunda-modeler.json",
    "https://formulae.brew.sh/api/cask/alcove.json",
    "https://formulae.brew.sh/api/cask/mysqlworkbench.json",
    "https://formulae.brew.sh/api/cask/recut.json",
    "https://formulae.brew.sh/api/cask/firefox@esr.json",
    "https://formulae.brew.sh/api/cask/firefox@developer-edition.json",
    "https://formulae.brew.sh/api/cask/lunatask.json",
    "https://formulae.brew.sh/api/cask/threema.json",
    "https://formulae.brew.sh/api/cask/advanced-renamer.json",
    "https://formulae.brew.sh/api/cask/phoenix-slides.json",
    "https://formulae.brew.sh/api/cask/maestral.json",
    "https://formulae.brew.sh/api/cask/mindmanager.json",
    "https://formulae.brew.sh/api/cask/retcon.json",
    "https://formulae.brew.sh/api/cask/sketchup.json",
    "https://formulae.brew.sh/api/cask/gephi.json",
    "https://formulae.brew.sh/api/cask/magicquit.json",
    "https://formulae.brew.sh/api/cask/xca.json",
    "https://formulae.brew.sh/api/cask/fathom.json",
    "https://formulae.brew.sh/api/cask/vimcal.json",
    "https://formulae.brew.sh/api/cask/studio-3t.json",
    "https://formulae.brew.sh/api/cask/proton-pass.json",
    "https://formulae.brew.sh/api/cask/bome-network.json",
    "https://formulae.brew.sh/api/cask/antinote.json",
    "https://formulae.brew.sh/api/cask/reqable.json",
    "https://formulae.brew.sh/api/cask/steermouse.json",
    "https://formulae.brew.sh/api/cask/pixelsnap.json",
    "https://formulae.brew.sh/api/cask/processspy.json",
    "https://formulae.brew.sh/api/cask/highlight-ai.json",
    "https://formulae.brew.sh/api/cask/updf.json",
    "https://formulae.brew.sh/api/cask/binary-ninja-free.json",
    "https://formulae.brew.sh/api/cask/rive.json",
    "https://formulae.brew.sh/api/cask/paletro.json",
    "https://formulae.brew.sh/api/cask/dangerzone.json",
    "https://formulae.brew.sh/api/cask/bitwig-studio.json",
    "https://formulae.brew.sh/api/cask/aircall.json",
    "https://formulae.brew.sh/api/cask/nosql-workbench.json",
    "https://formulae.brew.sh/api/cask/rocket-typist.json",
    "https://formulae.brew.sh/api/cask/clop.json",
    "https://formulae.brew.sh/api/cask/hyperkey.json",
    "https://formulae.brew.sh/api/cask/wondershare-filmora.json",
    "https://formulae.brew.sh/api/cask/xnapper.json",
    "https://formulae.brew.sh/api/cask/markedit.json",
    "https://formulae.brew.sh/api/cask/dockside.json",
    "https://formulae.brew.sh/api/cask/wave.json",
    "https://formulae.brew.sh/api/cask/ente-auth.json",
    "https://formulae.brew.sh/api/cask/ente.json",
    "https://formulae.brew.sh/api/cask/istherenet.json",
    "https://formulae.brew.sh/api/cask/name-mangler.json",
    "https://formulae.brew.sh/api/cask/witch.json",
    "https://formulae.brew.sh/api/cask/readest.json",
    "https://formulae.brew.sh/api/cask/middle.json",
    "https://formulae.brew.sh/api/cask/transnomino.json",
    "https://formulae.brew.sh/api/cask/noun-project.json",
    "https://formulae.brew.sh/api/cask/piphero.json",
    "https://formulae.brew.sh/api/cask/tofu.json",
    "https://formulae.brew.sh/api/cask/tabtab.json",
    "https://formulae.brew.sh/api/cask/sabnzbd.json",
    "https://formulae.brew.sh/api/cask/archaeology.json",
    "https://formulae.brew.sh/api/cask/a-better-finder-rename.json",
    "https://formulae.brew.sh/api/cask/airbuddy.json",
    "https://formulae.brew.sh/api/cask/airparrot.json",
    "https://formulae.brew.sh/api/cask/mural.json",
    "https://formulae.brew.sh/api/cask/mixxx.json",
    "https://formulae.brew.sh/api/cask/mobirise.json",
    "https://formulae.brew.sh/api/cask/thunderbird.json",
    "https://formulae.brew.sh/api/cask/nitro-pdf-pro.json",
    "https://formulae.brew.sh/api/cask/nordpass.json",
    "https://formulae.brew.sh/api/cask/novabench.json",
    "https://formulae.brew.sh/api/cask/omnifocus.json",
    "https://formulae.brew.sh/api/cask/omnioutliner.json",
    "https://formulae.brew.sh/api/cask/pdf-pals.json",
    "https://formulae.brew.sh/api/cask/orka-desktop.json",
    "https://formulae.brew.sh/api/cask/packages.json",
    "https://formulae.brew.sh/api/cask/postico.json",
    "https://formulae.brew.sh/api/cask/portx.json",
    "https://formulae.brew.sh/api/cask/pulsar.json",
    "https://formulae.brew.sh/api/cask/qspace-pro.json",
    "https://formulae.brew.sh/api/cask/raindropio.json",
    "https://formulae.brew.sh/api/cask/reflector.json",
    "https://formulae.brew.sh/api/cask/rectangle-pro.json",
    "https://formulae.brew.sh/api/cask/rocket-chat.json",
    "https://formulae.brew.sh/api/cask/rocket.json",
    "https://formulae.brew.sh/api/cask/rsyncui.json",
    "https://formulae.brew.sh/api/cask/pika.json",
    "https://formulae.brew.sh/api/cask/requestly.json",
    "https://formulae.brew.sh/api/cask/adguard.json",
    "https://formulae.brew.sh/api/cask/orcaslicer.json",
    "https://formulae.brew.sh/api/cask/lookaway.json",
    "https://formulae.brew.sh/api/cask/kap.json",
    "https://formulae.brew.sh/api/cask/bambu-studio.json",
    "https://formulae.brew.sh/api/cask/upscayl.json",
    "https://formulae.brew.sh/api/cask/apifox.json",
    "https://formulae.brew.sh/api/cask/nvidia-geforce-now.json",
    "https://formulae.brew.sh/api/cask/rectangle.json",
    "https://formulae.brew.sh/api/cask/dosbox.json",
    "https://formulae.brew.sh/api/cask/qview.json",
    "https://formulae.brew.sh/api/cask/rider.json",
    "https://formulae.brew.sh/api/cask/stretchly.json",
    "https://formulae.brew.sh/api/cask/proton-mail.json",
    "https://formulae.brew.sh/api/cask/proton-drive.json",
    "https://formulae.brew.sh/api/cask/cryptomator.json",
    "https://formulae.brew.sh/api/cask/veracrypt.json",
    "https://formulae.brew.sh/api/cask/dockdoor.json",
    "https://formulae.brew.sh/api/cask/yaak.json",
    "https://formulae.brew.sh/api/cask/messenger.json",
    "https://formulae.brew.sh/api/cask/meetingbar.json",
    "https://formulae.brew.sh/api/cask/zap.json",
    "https://formulae.brew.sh/api/cask/qq.json",
    "https://formulae.brew.sh/api/cask/mouseless.json",
    "https://formulae.brew.sh/api/cask/arduino-ide.json",
    "https://formulae.brew.sh/api/cask/visualvm.json",
    "https://formulae.brew.sh/api/cask/grandperspective.json",
    "https://formulae.brew.sh/api/cask/moonlight.json",
    "https://formulae.brew.sh/api/cask/freetube.json",
    "https://formulae.brew.sh/api/cask/chatwise.json",
    "https://formulae.brew.sh/api/cask/motrix.json",
    "https://formulae.brew.sh/api/cask/phpstorm.json",
    "https://formulae.brew.sh/api/cask/marta.json",
    "https://formulae.brew.sh/api/cask/mockoon.json",
    "https://formulae.brew.sh/api/cask/proxyman.json",
    "https://formulae.brew.sh/api/cask/typora.json",
    "https://formulae.brew.sh/api/cask/meld.json",
    "https://formulae.brew.sh/api/cask/freelens.json",
    "https://formulae.brew.sh/api/cask/teamviewer-host.json",
    "https://formulae.brew.sh/api/cask/teamviewer-quicksupport.json",
    "https://formulae.brew.sh/api/cask/skim.json",
    "https://formulae.brew.sh/api/cask/lens.json",
    "https://formulae.brew.sh/api/cask/coteditor.json",
    "https://formulae.brew.sh/api/cask/trae.json",
    "https://formulae.brew.sh/api/cask/tunnelblick.json",
    "https://formulae.brew.sh/api/cask/wechat.json",
    "https://formulae.brew.sh/api/cask/redis-insight.json",
    "https://formulae.brew.sh/api/cask/localsend.json",
    "https://formulae.brew.sh/api/cask/qbittorrent.json",
    "https://formulae.brew.sh/api/cask/monitorcontrol.json",
    "https://formulae.brew.sh/api/cask/lulu.json",
    "https://formulae.brew.sh/api/cask/headlamp.json",
    "https://formulae.brew.sh/api/cask/librewolf.json",
    "https://formulae.brew.sh/api/cask/dbeaver-community.json",
    "https://formulae.brew.sh/api/cask/rustdesk.json",
    "https://formulae.brew.sh/api/cask/easydict.json",
    "https://formulae.brew.sh/api/cask/unnaturalscrollwheels.json",
    "https://formulae.brew.sh/api/cask/downie.json",
    "https://formulae.brew.sh/api/cask/hazel.json",
    "https://formulae.brew.sh/api/cask/cleanshot.json",
    "https://formulae.brew.sh/api/cask/pastebot.json",
    "https://formulae.brew.sh/api/cask/zoom.json",
    "https://formulae.brew.sh/api/cask/firefox.json",
    "https://formulae.brew.sh/api/cask/slack.json",
    "https://formulae.brew.sh/api/cask/microsoft-teams.json",
    "https://formulae.brew.sh/api/cask/spotify.json",
    "https://formulae.brew.sh/api/cask/intune-company-portal.json",
    "https://formulae.brew.sh/api/cask/windows-app.json",
    "https://formulae.brew.sh/api/cask/parallels.json",
    "https://formulae.brew.sh/api/cask/keepassxc.json",
    "https://formulae.brew.sh/api/cask/synology-drive.json",
    "https://formulae.brew.sh/api/cask/grammarly-desktop.json",
    "https://formulae.brew.sh/api/cask/todoist-app.json",
    "https://formulae.brew.sh/api/cask/xmind.json",
    # Homebrew renamed the "docker" cask to "docker-desktop"; the old endpoint 404s,
    # which silently froze Docker Desktop version updates (Issue #125)
    "https://formulae.brew.sh/api/cask/docker-desktop.json",
    "https://formulae.brew.sh/api/cask/vlc.json",
    "https://formulae.brew.sh/api/cask/bitwarden.json",
    "https://formulae.brew.sh/api/cask/miro.json",
    "https://formulae.brew.sh/api/cask/snagit.json",
    "https://formulae.brew.sh/api/cask/canva.json",
    "https://formulae.brew.sh/api/cask/blender.json",
    "https://formulae.brew.sh/api/cask/webex.json",
    "https://formulae.brew.sh/api/cask/mongodb-compass.json",
    "https://formulae.brew.sh/api/cask/suspicious-package.json",
    "https://formulae.brew.sh/api/cask/notion.json",
    "https://formulae.brew.sh/api/cask/anydesk.json",
    "https://formulae.brew.sh/api/cask/android-studio.json",
    "https://formulae.brew.sh/api/cask/brave-browser.json",
    "https://formulae.brew.sh/api/cask/evernote.json",
    "https://formulae.brew.sh/api/cask/dropbox.json",
    "https://formulae.brew.sh/api/cask/krisp.json",
    "https://formulae.brew.sh/api/cask/obsidian.json",
    "https://formulae.brew.sh/api/cask/rstudio.json",
    "https://formulae.brew.sh/api/cask/utm.json",
    "https://formulae.brew.sh/api/cask/betterdisplay.json",
    "https://formulae.brew.sh/api/cask/orbstack.json",
    "https://formulae.brew.sh/api/cask/capcut.json",
    "https://formulae.brew.sh/api/cask/bbedit.json",
    "https://formulae.brew.sh/api/cask/termius.json",
    "https://formulae.brew.sh/api/cask/corretto@21.json",
    "https://formulae.brew.sh/api/cask/anki.json",
    "https://formulae.brew.sh/api/cask/netbeans.json",
    "https://formulae.brew.sh/api/cask/audacity.json",
    "https://formulae.brew.sh/api/cask/citrix-workspace.json",
    "https://formulae.brew.sh/api/cask/datagrip.json",
    "https://formulae.brew.sh/api/cask/discord.json",
    "https://formulae.brew.sh/api/cask/duckduckgo.json",
    "https://formulae.brew.sh/api/cask/elgato-wave-link.json",
    "https://formulae.brew.sh/api/cask/elgato-camera-hub.json",
    "https://formulae.brew.sh/api/cask/elgato-stream-deck.json",
    "https://formulae.brew.sh/api/cask/drawio.json",
    "https://formulae.brew.sh/api/cask/foxit-pdf-editor.json",
    "https://formulae.brew.sh/api/cask/gimp.json",
    "https://formulae.brew.sh/api/cask/geany.json",
    "https://formulae.brew.sh/api/cask/goland.json",
    "https://formulae.brew.sh/api/cask/mediainfo.json",
    "https://formulae.brew.sh/api/cask/hopper-disassembler.json",
    "https://formulae.brew.sh/api/cask/santa.json",
    "https://formulae.brew.sh/api/cask/intellij-idea-ce.json",
    "https://formulae.brew.sh/api/cask/keeper-password-manager.json",
    "https://formulae.brew.sh/api/cask/libreoffice.json",
    "https://formulae.brew.sh/api/cask/podman-desktop.json",
    "https://formulae.brew.sh/api/cask/pycharm-ce.json",
    "https://formulae.brew.sh/api/cask/webstorm.json",
    "https://formulae.brew.sh/api/cask/wireshark-app.json",
    "https://formulae.brew.sh/api/cask/imazing.json",
    "https://formulae.brew.sh/api/cask/imazing-profile-editor.json",
    "https://formulae.brew.sh/api/cask/ghostty.json",
    "https://formulae.brew.sh/api/cask/git-credential-manager.json",
    "https://formulae.brew.sh/api/cask/macfuse.json",
    "https://formulae.brew.sh/api/cask/raycast.json",
    "https://formulae.brew.sh/api/cask/zulu.json",
    "https://formulae.brew.sh/api/cask/stats.json",
    "https://formulae.brew.sh/api/cask/temurin.json",
    "https://formulae.brew.sh/api/cask/bruno.json",
    "https://formulae.brew.sh/api/cask/zed.json",
    "https://formulae.brew.sh/api/cask/virtualbox.json",
    "https://formulae.brew.sh/api/cask/kitty.json",
    "https://formulae.brew.sh/api/cask/db-browser-for-sqlite.json",
    "https://formulae.brew.sh/api/cask/alacritty.json",
    "https://formulae.brew.sh/api/cask/pgadmin4.json",
    "https://formulae.brew.sh/api/cask/iina.json",
    "https://formulae.brew.sh/api/cask/mactex.json",
    "https://formulae.brew.sh/api/cask/microsoft-edge.json",
    "https://formulae.brew.sh/api/cask/calibre.json",
    "https://formulae.brew.sh/api/cask/obs.json",
    "https://formulae.brew.sh/api/cask/keka.json",
    "https://formulae.brew.sh/api/cask/balenaetcher.json",
    "https://formulae.brew.sh/api/cask/rancher.json",
    "https://formulae.brew.sh/api/cask/mounty.json",
    "https://formulae.brew.sh/api/cask/microsoft-office.json",
    "https://formulae.brew.sh/api/cask/transmission.json",
    "https://formulae.brew.sh/api/cask/shottr.json",
    "https://formulae.brew.sh/api/cask/clipy.json",
    "https://formulae.brew.sh/api/cask/freecad.json",
    "https://formulae.brew.sh/api/cask/insomnia.json",
    "https://formulae.brew.sh/api/cask/flameshot.json",
    "https://formulae.brew.sh/api/cask/onedrive.json",
    "https://formulae.brew.sh/api/cask/lm-studio.json",
    "https://formulae.brew.sh/api/cask/privileges.json",
    "https://formulae.brew.sh/api/cask/zen.json",
    "https://formulae.brew.sh/api/cask/sync.json",
    "https://formulae.brew.sh/api/cask/opera.json",
    "https://formulae.brew.sh/api/cask/protonvpn.json",
    "https://formulae.brew.sh/api/cask/little-snitch.json",
    "https://formulae.brew.sh/api/cask/micro-snitch.json",
    "https://formulae.brew.sh/api/cask/jetbrains-toolbox.json",
    "https://formulae.brew.sh/api/cask/clion.json",
    "https://formulae.brew.sh/api/cask/krita.json",
    "https://formulae.brew.sh/api/cask/onyx.json",
    "https://formulae.brew.sh/api/cask/steam.json",
    "https://formulae.brew.sh/api/cask/gifox.json",
    "https://formulae.brew.sh/api/cask/inkscape.json",
    "https://formulae.brew.sh/api/cask/boltai.json",
    "https://formulae.brew.sh/api/cask/boxcryptor.json",
    "https://formulae.brew.sh/api/cask/breaktimer.json",
    "https://formulae.brew.sh/api/cask/anydo.json",
    "https://formulae.brew.sh/api/cask/apidog.json",
    "https://formulae.brew.sh/api/cask/apparency.json",
    "https://formulae.brew.sh/api/cask/badgeify.json",
    "https://formulae.brew.sh/api/cask/airtable.json",
    "https://formulae.brew.sh/api/cask/airy.json",
    "https://formulae.brew.sh/api/cask/amadine.json",
    "https://formulae.brew.sh/api/cask/amazon-chime.json",
    "https://formulae.brew.sh/api/cask/google-ads-editor.json",
    "https://formulae.brew.sh/api/cask/hazeover.json",
    "https://formulae.brew.sh/api/cask/jellyfin.json",
    "https://formulae.brew.sh/api/cask/gitfinder.json",
    "https://formulae.brew.sh/api/cask/codeedit.json",
    "https://formulae.brew.sh/api/cask/crystalfetch.json",
    "https://formulae.brew.sh/api/cask/dataflare.json",
    "https://formulae.brew.sh/api/cask/dataspell.json",
    "https://formulae.brew.sh/api/cask/dbgate.json",
    "https://formulae.brew.sh/api/cask/devutils.json",
    "https://formulae.brew.sh/api/cask/doughnut.json",
    "https://formulae.brew.sh/api/cask/drawbot.json",
    "https://formulae.brew.sh/api/cask/dropdmg.json",
    "https://formulae.brew.sh/api/cask/elephas.json",
    "https://formulae.brew.sh/api/cask/epic-games.json",
    "https://formulae.brew.sh/api/cask/calmly-writer.json",
    "https://formulae.brew.sh/api/cask/camtasia.json",
    "https://formulae.brew.sh/api/cask/klokki.json",
    "https://formulae.brew.sh/api/cask/langgraph-studio.json",
    "https://formulae.brew.sh/api/cask/joplin.json",
    "https://formulae.brew.sh/api/cask/remote-desktop-manager.json",
    "https://formulae.brew.sh/api/cask/rotato.json",
    "https://formulae.brew.sh/api/cask/tenable-nessus-agent.json",
    "https://formulae.brew.sh/api/cask/8x8-work.json",
    "https://formulae.brew.sh/api/cask/fork.json",
    "https://formulae.brew.sh/api/cask/box-tools.json",
    "https://formulae.brew.sh/api/cask/musescore.json",
    "https://formulae.brew.sh/api/cask/intellij-idea.json",
    "https://formulae.brew.sh/api/cask/handbrake-app.json",
    "https://formulae.brew.sh/api/cask/minecraft.json",
    "https://formulae.brew.sh/api/cask/deepl.json",
    "https://formulae.brew.sh/api/cask/warp.json",
    # New DMG apps (batch 1 - 57 apps)
    "https://formulae.brew.sh/api/cask/aldente.json",
    "https://formulae.brew.sh/api/cask/another-redis-desktop-manager.json",
    "https://formulae.brew.sh/api/cask/audirvana.json",
    "https://formulae.brew.sh/api/cask/avidemux.json",
    "https://formulae.brew.sh/api/cask/backblaze.json",
    "https://formulae.brew.sh/api/cask/beekeeper-studio.json",
    "https://formulae.brew.sh/api/cask/charles.json",
    "https://formulae.brew.sh/api/cask/cheatsheet.json",
    "https://formulae.brew.sh/api/cask/craft.json",
    "https://formulae.brew.sh/api/cask/curio.json",
    "https://formulae.brew.sh/api/cask/disk-drill.json",
    "https://formulae.brew.sh/api/cask/elmedia-player.json",
    "https://formulae.brew.sh/api/cask/expandrive.json",
    "https://formulae.brew.sh/api/cask/filen.json",
    "https://formulae.brew.sh/api/cask/floorp.json",
    "https://formulae.brew.sh/api/cask/guilded.json",
    "https://formulae.brew.sh/api/cask/hoppscotch.json",
    "https://formulae.brew.sh/api/cask/http-toolkit.json",
    "https://formulae.brew.sh/api/cask/hype.json",
    "https://formulae.brew.sh/api/cask/jitsi-meet.json",
    "https://formulae.brew.sh/api/cask/kodi.json",
    "https://formulae.brew.sh/api/cask/lapce.json",
    "https://formulae.brew.sh/api/cask/lark.json",
    "https://formulae.brew.sh/api/cask/launchbar.json",
    "https://formulae.brew.sh/api/cask/logseq.json",
    "https://formulae.brew.sh/api/cask/losslesscut.json",
    "https://formulae.brew.sh/api/cask/lunacy.json",
    "https://formulae.brew.sh/api/cask/makemkv.json",
    "https://formulae.brew.sh/api/cask/milanote.json",
    "https://formulae.brew.sh/api/cask/mimestream.json",
    "https://formulae.brew.sh/api/cask/movist-pro.json",
    "https://formulae.brew.sh/api/cask/mullvad-browser.json",
    "https://formulae.brew.sh/api/cask/path-finder.json",
    "https://formulae.brew.sh/api/cask/permute.json",
    "https://formulae.brew.sh/api/cask/plexamp.json",
    "https://formulae.brew.sh/api/cask/resilio-sync.json",
    "https://formulae.brew.sh/api/cask/responsively.json",
    "https://formulae.brew.sh/api/cask/screenflow.json",
    "https://formulae.brew.sh/api/cask/sensei.json",
    "https://formulae.brew.sh/api/cask/sigmaos.json",
    "https://formulae.brew.sh/api/cask/simplenote.json",
    "https://formulae.brew.sh/api/cask/skype.json",
    "https://formulae.brew.sh/api/cask/stremio.json",
    "https://formulae.brew.sh/api/cask/surfshark.json",
    "https://formulae.brew.sh/api/cask/tableplus.json",
    "https://formulae.brew.sh/api/cask/topnotch.json",
    "https://formulae.brew.sh/api/cask/tor-browser.json",
    "https://formulae.brew.sh/api/cask/tresorit.json",
    "https://formulae.brew.sh/api/cask/typinator.json",
    "https://formulae.brew.sh/api/cask/viscosity.json",
    "https://formulae.brew.sh/api/cask/zettlr.json",
    "https://formulae.brew.sh/api/cask/zulip.json",
    # New DMG apps (batch 2 - 65 apps)
    "https://formulae.brew.sh/api/cask/amazon-music.json",
    "https://formulae.brew.sh/api/cask/atext.json",
    "https://formulae.brew.sh/api/cask/birdfont.json",
    "https://formulae.brew.sh/api/cask/biscuit.json",
    "https://formulae.brew.sh/api/cask/bluefish.json",
    "https://formulae.brew.sh/api/cask/bunch.json",
    "https://formulae.brew.sh/api/cask/butler.json",
    "https://formulae.brew.sh/api/cask/capacities.json",
    "https://formulae.brew.sh/api/cask/clickup.json",
    "https://formulae.brew.sh/api/cask/commander-one.json",
    "https://formulae.brew.sh/api/cask/cool-retro-term.json",
    "https://formulae.brew.sh/api/cask/copyq.json",
    "https://formulae.brew.sh/api/cask/deezer.json",
    "https://formulae.brew.sh/api/cask/disk-inventory-x.json",
    "https://formulae.brew.sh/api/cask/ditto.json",
    "https://formulae.brew.sh/api/cask/double-commander.json",
    "https://formulae.brew.sh/api/cask/eclipse-ide.json",
    "https://formulae.brew.sh/api/cask/eclipse-java.json",
    "https://formulae.brew.sh/api/cask/extraterm.json",
    "https://formulae.brew.sh/api/cask/ferdium.json",
    "https://formulae.brew.sh/api/cask/firecamp.json",
    "https://formulae.brew.sh/api/cask/fleet.json",
    "https://formulae.brew.sh/api/cask/fontbase.json",
    "https://formulae.brew.sh/api/cask/fontlab.json",
    "https://formulae.brew.sh/api/cask/franz.json",
    "https://formulae.brew.sh/api/cask/ghost-browser.json",
    "https://formulae.brew.sh/api/cask/go2shell.json",
    "https://formulae.brew.sh/api/cask/linearmouse.json",
    "https://formulae.brew.sh/api/cask/marginnote.json",
    "https://formulae.brew.sh/api/cask/mem.json",
    "https://formulae.brew.sh/api/cask/missive.json",
    "https://formulae.brew.sh/api/cask/mucommander.json",
    "https://formulae.brew.sh/api/cask/notion-enhanced.json",
    "https://formulae.brew.sh/api/cask/ocenaudio.json",
    "https://formulae.brew.sh/api/cask/omnidisksweeper.json",
    "https://formulae.brew.sh/api/cask/opera-gx.json",
    "https://formulae.brew.sh/api/cask/polymail.json",
    "https://formulae.brew.sh/api/cask/protopie.json",
    "https://formulae.brew.sh/api/cask/pycharm.json",
    "https://formulae.brew.sh/api/cask/qobuz.json",
    "https://formulae.brew.sh/api/cask/quicksilver.json",
    "https://formulae.brew.sh/api/cask/reaper.json",
    "https://formulae.brew.sh/api/cask/roam-research.json",
    "https://formulae.brew.sh/api/cask/roon.json",
    "https://formulae.brew.sh/api/cask/rubymine.json",
    "https://formulae.brew.sh/api/cask/shift.json",
    "https://formulae.brew.sh/api/cask/soapui.json",
    "https://formulae.brew.sh/api/cask/sonos.json",
    "https://formulae.brew.sh/api/cask/stoplight-studio.json",
    "https://formulae.brew.sh/api/cask/streamlabs.json",
    "https://formulae.brew.sh/api/cask/superkey.json",
    "https://formulae.brew.sh/api/cask/textexpander.json",
    "https://formulae.brew.sh/api/cask/transcribe.json",
    "https://formulae.brew.sh/api/cask/typeface.json",
    "https://formulae.brew.sh/api/cask/ungoogled-chromium.json",
    "https://formulae.brew.sh/api/cask/waterfox.json",
    "https://formulae.brew.sh/api/cask/wirecast.json",
    # New DMG apps (batch 3 - 53 apps)
    "https://formulae.brew.sh/api/cask/ableton-live-lite.json",
    "https://formulae.brew.sh/api/cask/ableton-live-suite.json",
    "https://formulae.brew.sh/api/cask/actual.json",
    "https://formulae.brew.sh/api/cask/adium.json",
    "https://formulae.brew.sh/api/cask/airdroid.json",
    "https://formulae.brew.sh/api/cask/android-file-transfer.json",
    "https://formulae.brew.sh/api/cask/android-ndk.json",
    "https://formulae.brew.sh/api/cask/applite.json",
    "https://formulae.brew.sh/api/cask/balsamiq-wireframes.json",
    "https://formulae.brew.sh/api/cask/bibdesk.json",
    "https://formulae.brew.sh/api/cask/bilibili.json",
    "https://formulae.brew.sh/api/cask/bluebubbles.json",
    "https://formulae.brew.sh/api/cask/bluej.json",
    "https://formulae.brew.sh/api/cask/boost-note.json",
    "https://formulae.brew.sh/api/cask/bria.json",
    "https://formulae.brew.sh/api/cask/cerebro.json",
    "https://formulae.brew.sh/api/cask/chronosync.json",
    "https://formulae.brew.sh/api/cask/cleanmymac-zh.json",
    "https://formulae.brew.sh/api/cask/clipgrab.json",
    "https://formulae.brew.sh/api/cask/cloudcompare.json",
    "https://formulae.brew.sh/api/cask/cloudmounter.json",
    "https://formulae.brew.sh/api/cask/colorwell.json",
    "https://formulae.brew.sh/api/cask/companion.json",
    "https://formulae.brew.sh/api/cask/coolterm.json",
    "https://formulae.brew.sh/api/cask/cursr.json",
    "https://formulae.brew.sh/api/cask/datagraph.json",
    "https://formulae.brew.sh/api/cask/deckset.json",
    "https://formulae.brew.sh/api/cask/deepgit.json",
    "https://formulae.brew.sh/api/cask/defold.json",
    "https://formulae.brew.sh/api/cask/displaperture.json",
    "https://formulae.brew.sh/api/cask/djview.json",
    "https://formulae.brew.sh/api/cask/dorico.json",
    "https://formulae.brew.sh/api/cask/douyin.json",
    "https://formulae.brew.sh/api/cask/duet.json",
    "https://formulae.brew.sh/api/cask/dust3d.json",
    "https://formulae.brew.sh/api/cask/eclipse-cpp.json",
    "https://formulae.brew.sh/api/cask/eclipse-dsl.json",
    "https://formulae.brew.sh/api/cask/eclipse-installer.json",
    "https://formulae.brew.sh/api/cask/eclipse-jee.json",
    "https://formulae.brew.sh/api/cask/eclipse-modeling.json",
    "https://formulae.brew.sh/api/cask/eclipse-php.json",
    "https://formulae.brew.sh/api/cask/eclipse-rcp.json",
    "https://formulae.brew.sh/api/cask/electric-sheep.json",
    "https://formulae.brew.sh/api/cask/electron-cash.json",
    "https://formulae.brew.sh/api/cask/equinox.json",
    "https://formulae.brew.sh/api/cask/eudic.json",
    "https://formulae.brew.sh/api/cask/far2l.json",
    "https://formulae.brew.sh/api/cask/010-editor.json",
    "https://formulae.brew.sh/api/cask/4k-slideshow-maker.json",
    "https://formulae.brew.sh/api/cask/4k-stogram.json",
    "https://formulae.brew.sh/api/cask/4k-video-downloader.json",
    "https://formulae.brew.sh/api/cask/4k-video-to-mp3.json",
    "https://formulae.brew.sh/api/cask/4k-youtube-to-mp3.json",
    "https://formulae.brew.sh/api/cask/abbyy-finereader-pdf.json",
    "https://formulae.brew.sh/api/cask/activitywatch.json",
    "https://formulae.brew.sh/api/cask/adlock.json",
    "https://formulae.brew.sh/api/cask/adobe-digital-editions.json",
    "https://formulae.brew.sh/api/cask/adobe-dng-converter.json",
    "https://formulae.brew.sh/api/cask/airserver.json",
    "https://formulae.brew.sh/api/cask/airtame.json",
    "https://formulae.brew.sh/api/cask/akiflow.json",
    "https://formulae.brew.sh/api/cask/anytype.json",
    "https://formulae.brew.sh/api/cask/app-cleaner.json",
    "https://formulae.brew.sh/api/cask/archi.json",
    "https://formulae.brew.sh/api/cask/axure-rp.json",
    "https://formulae.brew.sh/api/cask/beaver-notes.json",
    "https://formulae.brew.sh/api/cask/betaflight-configurator.json",
    "https://formulae.brew.sh/api/cask/binance.json",
    "https://formulae.brew.sh/api/cask/bitbox.json",
    "https://formulae.brew.sh/api/cask/bitrix24.json",
    "https://formulae.brew.sh/api/cask/bluewallet.json",
    "https://formulae.brew.sh/api/cask/boom-3d.json",
    "https://formulae.brew.sh/api/cask/buttercup.json",
    "https://formulae.brew.sh/api/cask/buzz.json",
    "https://formulae.brew.sh/api/cask/calhash.json",
    "https://formulae.brew.sh/api/cask/calibrite-profiler.json",
    "https://formulae.brew.sh/api/cask/captain.json",
    "https://formulae.brew.sh/api/cask/capto.json",
    "https://formulae.brew.sh/api/cask/ccleaner.json",
    "https://formulae.brew.sh/api/cask/chalk.json",
    "https://formulae.brew.sh/api/cask/charmstone.json",
    "https://formulae.brew.sh/api/cask/chatwork.json",
    "https://formulae.brew.sh/api/cask/cheetah3d.json",
    "https://formulae.brew.sh/api/cask/cisco-proximity.json",
    "https://formulae.brew.sh/api/cask/cleanclip.json",
    "https://formulae.brew.sh/api/cask/clipbook.json",
    "https://formulae.brew.sh/api/cask/colour-contrast-analyser.json",
    "https://formulae.brew.sh/api/cask/connect-fonts.json",
    "https://formulae.brew.sh/api/cask/connectmenow.json",
    "https://formulae.brew.sh/api/cask/cursorsense.json",
    "https://formulae.brew.sh/api/cask/darkmodebuddy.json",
    "https://formulae.brew.sh/api/cask/darktable.json",
    "https://formulae.brew.sh/api/cask/default-folder-x.json",
    "https://formulae.brew.sh/api/cask/descript.json",
    "https://formulae.brew.sh/api/cask/desktime.json",
    "https://formulae.brew.sh/api/cask/devknife.json",
    "https://formulae.brew.sh/api/cask/diffmerge.json",
    "https://formulae.brew.sh/api/cask/diffusionbee.json",
    "https://formulae.brew.sh/api/cask/digiexam.json",
    "https://formulae.brew.sh/api/cask/dockfix.json",
    "https://formulae.brew.sh/api/cask/eaglefiler.json",
    "https://formulae.brew.sh/api/cask/electronmail.json",
    "https://formulae.brew.sh/api/cask/electrum.json",
    "https://formulae.brew.sh/api/cask/exifcleaner.json",
    "https://formulae.brew.sh/api/cask/exifrenamer.json",
    "https://formulae.brew.sh/api/cask/fellow.json",
    "https://formulae.brew.sh/api/cask/filemaker-pro.json",
    "https://formulae.brew.sh/api/cask/flexoptix.json",
    "https://formulae.brew.sh/api/cask/folx.json",
    "https://formulae.brew.sh/api/cask/free-download-manager.json",
    "https://formulae.brew.sh/api/cask/funter.json",
    "https://formulae.brew.sh/api/cask/garmin-express.json",
    "https://formulae.brew.sh/api/cask/gdevelop.json",
    "https://formulae.brew.sh/api/cask/github-copilot-for-xcode.json",
    "https://formulae.brew.sh/api/cask/goodsync.json",
    "https://formulae.brew.sh/api/cask/google-earth-pro.json",
    "https://formulae.brew.sh/api/cask/google-web-designer.json",
    "https://formulae.brew.sh/api/cask/granola.json",
    "https://formulae.brew.sh/api/cask/hex-fiend.json",
    "https://formulae.brew.sh/api/cask/hides.json",
    "https://formulae.brew.sh/api/cask/hma-vpn.json",
    "https://formulae.brew.sh/api/cask/icon-composer.json",
    "https://formulae.brew.sh/api/cask/idagio.json",
    "https://formulae.brew.sh/api/cask/iexplorer.json",
    "https://formulae.brew.sh/api/cask/imazing-converter.json",
    "https://formulae.brew.sh/api/cask/imhex.json",
    "https://formulae.brew.sh/api/cask/input-source-pro.json",
    "https://formulae.brew.sh/api/cask/integrity.json",
    "https://formulae.brew.sh/api/cask/intellidock.json",
    "https://formulae.brew.sh/api/cask/invesalius.json",
    "https://formulae.brew.sh/api/cask/jami.json",
    "https://formulae.brew.sh/api/cask/jasp.json",
    "https://formulae.brew.sh/api/cask/jiggler.json",
    "https://formulae.brew.sh/api/cask/kdenlive.json",
    "https://formulae.brew.sh/api/cask/keeweb.json",
    "https://formulae.brew.sh/api/cask/keyboard-cowboy.json",
    "https://formulae.brew.sh/api/cask/keystore-explorer.json",
    "https://formulae.brew.sh/api/cask/kicad.json",
    "https://formulae.brew.sh/api/cask/kobo.json",
    "https://formulae.brew.sh/api/cask/launchos.json",
    "https://formulae.brew.sh/api/cask/librecad.json",
    "https://formulae.brew.sh/api/cask/lightburn.json",
    "https://formulae.brew.sh/api/cask/limitless.json",
    "https://formulae.brew.sh/api/cask/lo-rain.json",
    "https://formulae.brew.sh/api/cask/local.json",
    "https://formulae.brew.sh/api/cask/lunar.json",
    "https://formulae.brew.sh/api/cask/lyx.json",
    "https://formulae.brew.sh/api/cask/maccleaner-pro.json",
    "https://formulae.brew.sh/api/cask/macpilot.json",
    "https://formulae.brew.sh/api/cask/masscode.json",
    "https://formulae.brew.sh/api/cask/megasync.json",
    "https://formulae.brew.sh/api/cask/mellel.json",
    "https://formulae.brew.sh/api/cask/memory-cleaner.json",
    "https://formulae.brew.sh/api/cask/menubarx.json",
    "https://formulae.brew.sh/api/cask/mindmac.json",
    "https://formulae.brew.sh/api/cask/modern-csv.json",
    "https://formulae.brew.sh/api/cask/moom.json",
    "https://formulae.brew.sh/api/cask/mqttx.json",
    "https://formulae.brew.sh/api/cask/multi.json",
    "https://formulae.brew.sh/api/cask/multitouch.json",
    "https://formulae.brew.sh/api/cask/museeks.json",
    "https://formulae.brew.sh/api/cask/nagstamon.json",
    "https://formulae.brew.sh/api/cask/netspot.json",
    "https://formulae.brew.sh/api/cask/nextcloud-talk.json",
    "https://formulae.brew.sh/api/cask/nightfall.json",
    "https://formulae.brew.sh/api/cask/notesnook.json",
    "https://formulae.brew.sh/api/cask/numi.json",
    "https://formulae.brew.sh/api/cask/oka-unarchiver.json",
    "https://formulae.brew.sh/api/cask/omnigraffle.json",
    "https://formulae.brew.sh/api/cask/omniplan.json",
    "https://formulae.brew.sh/api/cask/onionshare.json",
    "https://formulae.brew.sh/api/cask/only-switch.json",
    "https://formulae.brew.sh/api/cask/opal-composer.json",
    "https://formulae.brew.sh/api/cask/openaudible.json",
    "https://formulae.brew.sh/api/cask/openboard.json",
    "https://formulae.brew.sh/api/cask/openlens.json",
    "https://formulae.brew.sh/api/cask/openrefine.json",
    "https://formulae.brew.sh/api/cask/openshot-video-editor.json",
    "https://formulae.brew.sh/api/cask/optimus-player.json",
    "https://formulae.brew.sh/api/cask/pacifist.json",
    "https://formulae.brew.sh/api/cask/pale-moon.json",
    "https://formulae.brew.sh/api/cask/pdfsam-basic.json",
    "https://formulae.brew.sh/api/cask/pencil.json",
    "https://formulae.brew.sh/api/cask/picview.json",
    "https://formulae.brew.sh/api/cask/pitch.json",
    "https://formulae.brew.sh/api/cask/popsql.json",
    "https://formulae.brew.sh/api/cask/preform.json",
    "https://formulae.brew.sh/api/cask/prism.json",
    "https://formulae.brew.sh/api/cask/processing.json",
    "https://formulae.brew.sh/api/cask/proton-mail-bridge.json",
    "https://formulae.brew.sh/api/cask/qgis.json",
    "https://formulae.brew.sh/api/cask/raspberry-pi-imager.json",
    "https://formulae.brew.sh/api/cask/recents.json",
    "https://formulae.brew.sh/api/cask/redis-pro.json",
    "https://formulae.brew.sh/api/cask/retroarch.json",
    "https://formulae.brew.sh/api/cask/rewind.json",
    "https://formulae.brew.sh/api/cask/riverside-studio.json",
    "https://formulae.brew.sh/api/cask/rize.json",
    "https://formulae.brew.sh/api/cask/roboform.json",
    "https://formulae.brew.sh/api/cask/royal-tsx.json",
    "https://formulae.brew.sh/api/cask/runjs.json",
    "https://formulae.brew.sh/api/cask/rustrover.json",
    "https://formulae.brew.sh/api/cask/safe-exam-browser.json",
    "https://formulae.brew.sh/api/cask/sanesidebuttons.json",
    "https://formulae.brew.sh/api/cask/sc-menu.json",
    "https://formulae.brew.sh/api/cask/scratch.json",
    "https://formulae.brew.sh/api/cask/screaming-frog-seo-spider.json",
    "https://formulae.brew.sh/api/cask/scribus.json",
    "https://formulae.brew.sh/api/cask/session.json",
    "https://formulae.brew.sh/api/cask/shapr3d.json",
    "https://formulae.brew.sh/api/cask/shotcut.json",
    "https://formulae.brew.sh/api/cask/shureplus-motiv.json",
    "https://formulae.brew.sh/api/cask/silhouette-studio.json",
    "https://formulae.brew.sh/api/cask/slab.json",
    "https://formulae.brew.sh/api/cask/smartsheet.json",
    "https://formulae.brew.sh/api/cask/smartsvn.json",
    "https://formulae.brew.sh/api/cask/sococo.json",
    "https://formulae.brew.sh/api/cask/sonic-visualiser.json",
    "https://formulae.brew.sh/api/cask/sound-control.json",
    "https://formulae.brew.sh/api/cask/soundanchor.json",
    "https://formulae.brew.sh/api/cask/spamsieve.json",
    "https://formulae.brew.sh/api/cask/spitfire-audio.json",
    "https://formulae.brew.sh/api/cask/sqlectron.json",
    "https://formulae.brew.sh/api/cask/ssh-config-editor.json",
    "https://formulae.brew.sh/api/cask/staruml.json",
    "https://formulae.brew.sh/api/cask/supercollider.json",
    "https://formulae.brew.sh/api/cask/swish.json",
    "https://formulae.brew.sh/api/cask/taskade.json",
    "https://formulae.brew.sh/api/cask/techsmith-capture.json",
    "https://formulae.brew.sh/api/cask/ticktick.json",
    "https://formulae.brew.sh/api/cask/tiles.json",
    "https://formulae.brew.sh/api/cask/timing.json",
    "https://formulae.brew.sh/api/cask/tradingview.json",
    "https://formulae.brew.sh/api/cask/transfer.json",
    "https://formulae.brew.sh/api/cask/trezor-suite.json",
    "https://formulae.brew.sh/api/cask/tribler.json",
    "https://formulae.brew.sh/api/cask/tuta-mail.json",
    "https://formulae.brew.sh/api/cask/ukelele.json",
    "https://formulae.brew.sh/api/cask/ultimaker-cura.json",
    "https://formulae.brew.sh/api/cask/unity-hub.json",
    "https://formulae.brew.sh/api/cask/vanilla.json",
    "https://formulae.brew.sh/api/cask/via.json",
    "https://formulae.brew.sh/api/cask/virtualbuddy.json",
    "https://formulae.brew.sh/api/cask/vuescan.json",
    "https://formulae.brew.sh/api/cask/vyprvpn.json",
    "https://formulae.brew.sh/api/cask/wealthfolio.json",
    "https://formulae.brew.sh/api/cask/webcatalog.json",
    "https://formulae.brew.sh/api/cask/weektodo.json",
    "https://formulae.brew.sh/api/cask/whispering.json",
    "https://formulae.brew.sh/api/cask/xld.json",
    "https://formulae.brew.sh/api/cask/xmplify.json",
    "https://formulae.brew.sh/api/cask/xnconvert.json",
    "https://formulae.brew.sh/api/cask/xnviewmp.json",
    "https://formulae.brew.sh/api/cask/yacreader.json",
    "https://formulae.brew.sh/api/cask/yed.json",
    "https://formulae.brew.sh/api/cask/yubico-authenticator.json",
    "https://formulae.brew.sh/api/cask/zappy.json",
    "https://formulae.brew.sh/api/cask/zotero.json",
    "https://formulae.brew.sh/api/cask/egnyte.json",
    "https://formulae.brew.sh/api/cask/claude-code.json",
    "https://formulae.brew.sh/api/cask/chatgpt-atlas.json",
    "https://formulae.brew.sh/api/cask/kiro.json",
    "https://formulae.brew.sh/api/cask/cmux.json",
    "https://formulae.brew.sh/api/cask/winzip.json",
    "https://formulae.brew.sh/api/cask/finetune.json",
    "https://formulae.brew.sh/api/cask/heynote.json",
    "https://formulae.brew.sh/api/cask/morgen.json",
    "https://formulae.brew.sh/api/cask/cardpresso.json",
    "https://formulae.brew.sh/api/cask/lastpass.json",
    "https://formulae.brew.sh/api/cask/instantview.json",
    "https://formulae.brew.sh/api/cask/macshot.json",
    "https://formulae.brew.sh/api/cask/xtool-studio.json",
    "https://formulae.brew.sh/api/cask/brainfm.json",
    "https://formulae.brew.sh/api/cask/macdown-3000.json",
    "https://formulae.brew.sh/api/cask/viber.json",
    "https://formulae.brew.sh/api/cask/adobe-creative-cloud.json",
    "https://formulae.brew.sh/api/cask/fluidvoice.json",
    "https://formulae.brew.sh/api/cask/supremo.json",
    "https://formulae.brew.sh/api/cask/linphone.json",
    "https://formulae.brew.sh/api/cask/winbox.json",
    "https://formulae.brew.sh/api/cask/multiviewer.json",
    "https://formulae.brew.sh/api/cask/chatgpt-classic.json",
    "https://formulae.brew.sh/api/cask/macusb.json",
    "https://formulae.brew.sh/api/cask/vorssaint.json",
    "https://formulae.brew.sh/api/cask/cmtrace-open.json",
    "https://formulae.brew.sh/api/cask/prusaslicer.json",
    "https://formulae.brew.sh/api/cask/openwork.json",
    "https://formulae.brew.sh/api/cask/openwebstart.json",
    "https://formulae.brew.sh/api/cask/paseo.json",
    "https://formulae.brew.sh/api/cask/langdock.json",
    "https://formulae.brew.sh/api/cask/phoenix-code.json",
    "https://formulae.brew.sh/api/cask/qgis@ltr.json",
    "https://formulae.brew.sh/api/cask/nuphyio.json",
    "https://formulae.brew.sh/api/cask/unraid-usb-creator.json",
    "https://formulae.brew.sh/api/cask/quba.json",
    "https://formulae.brew.sh/api/cask/miniconda.json",
    "https://formulae.brew.sh/api/cask/openwhispr.json",
    "https://formulae.brew.sh/api/cask/nextpad++.json",
    "https://formulae.brew.sh/api/cask/unsloth.json",
    "https://formulae.brew.sh/api/cask/markdown-preview.json",
    "https://formulae.brew.sh/api/cask/grok-build.json",
    "https://formulae.brew.sh/api/cask/t3-code.json",
    "https://formulae.brew.sh/api/cask/helium-browser.json",
]

# PKG in DMG URLs
pkg_in_dmg_urls = [
    "https://formulae.brew.sh/api/cask/jabra-direct.json",
    "https://formulae.brew.sh/api/cask/tableau.json",
    "https://formulae.brew.sh/api/cask/nomachine.json",
    "https://formulae.brew.sh/api/cask/adobe-acrobat-reader.json",
    "https://formulae.brew.sh/api/cask/adobe-acrobat-pro.json",
    "https://formulae.brew.sh/api/cask/chrome-remote-desktop-host.json",
    "https://formulae.brew.sh/api/cask/crashplan.json",
    "https://formulae.brew.sh/api/cask/appgate-sdp-client.json",
    "https://formulae.brew.sh/api/cask/splashtop-streamer.json",
    # New PKG-in-DMG apps (batch 1 - 1 app)
    "https://formulae.brew.sh/api/cask/gpg-suite.json",
    "https://formulae.brew.sh/api/cask/wacom-tablet.json",
    "https://formulae.brew.sh/api/cask/zenmap.json",
    # Note: tuxera-ntfs removed - has directory-based PKG inside .mpkg that needs special handling
    # Google Drive and Omnissa Horizon ship DMGs containing a PKG installer, which
    # Intune cannot deploy as a DMG app (Issues #142, #135)
    "https://formulae.brew.sh/api/cask/google-drive.json",
    "https://formulae.brew.sh/api/cask/omnissa-horizon-client.json",
    "https://formulae.brew.sh/api/cask/vagrant.json",
    "https://formulae.brew.sh/api/cask/simplysign.json",
    "https://formulae.brew.sh/api/cask/tableau-prep.json",
    "https://formulae.brew.sh/api/cask/sharefile.json",
    "https://formulae.brew.sh/api/cask/oracle-jdk.json",
    "https://formulae.brew.sh/api/cask/sf-symbols.json",
    "https://formulae.brew.sh/api/cask/sonobus.json",
    "https://formulae.brew.sh/api/cask/acronis-true-image.json",
    "https://formulae.brew.sh/api/cask/dingtalk.json",
    "https://formulae.brew.sh/api/cask/karabiner-elements.json",
    "https://formulae.brew.sh/api/cask/loupedeck.json",
    "https://formulae.brew.sh/api/cask/splashtop-business.json",
    "https://formulae.brew.sh/api/cask/syncovery.json",
    "https://formulae.brew.sh/api/cask/zwift.json",
]

# PKG in PKG URLs (some are ZIP files containing PKG that contains inner PKGs)
pkg_in_pkg_urls = [
    "https://formulae.brew.sh/api/cask/filebot.json",
    "https://formulae.brew.sh/api/cask/dialpad.json",
    "https://formulae.brew.sh/api/cask/insta360-studio.json",
    "https://formulae.brew.sh/api/cask/blurscreen.json",
    "https://formulae.brew.sh/api/cask/topaz-gigapixel-ai.json",
    "https://formulae.brew.sh/api/cask/parallels-client.json",
    "https://formulae.brew.sh/api/cask/okta-advanced-server-access.json",
    "https://formulae.brew.sh/api/cask/wire.json",
    "https://formulae.brew.sh/api/cask/twingate.json",
    "https://formulae.brew.sh/api/cask/aws-vpn-client.json",
    "https://formulae.brew.sh/api/cask/malwarebytes.json",
    "https://formulae.brew.sh/api/cask/nordlayer.json",
    "https://formulae.brew.sh/api/cask/nordlocker.json",
    "https://formulae.brew.sh/api/cask/nudge.json",
    "https://formulae.brew.sh/api/cask/orka.json",
    "https://formulae.brew.sh/api/cask/sony-ps-remote-play.json",
    "https://formulae.brew.sh/api/cask/philips-hue-sync.json",
    "https://formulae.brew.sh/api/cask/nordvpn.json",
    "https://formulae.brew.sh/api/cask/gyazo.json",
    "https://formulae.brew.sh/api/cask/tailscale-app.json",
]

# PKG
pkg_urls = [
    "https://formulae.brew.sh/api/cask/openvpn-connect.json",
    "https://formulae.brew.sh/api/cask/filebot.json",
    "https://formulae.brew.sh/api/cask/dialpad.json",
    "https://formulae.brew.sh/api/cask/mist.json",
    "https://formulae.brew.sh/api/cask/gdisk.json",
    "https://formulae.brew.sh/api/cask/parsec.json",
    "https://formulae.brew.sh/api/cask/thonny.json",
    "https://formulae.brew.sh/api/cask/quarto.json",
    "https://formulae.brew.sh/api/cask/squirrel-app.json",
    "https://formulae.brew.sh/api/cask/displaylink.json",
    "https://formulae.brew.sh/api/cask/background-music.json",
    "https://formulae.brew.sh/api/cask/nextcloud.json",
    "https://formulae.brew.sh/api/cask/cloudflare-warp.json",
    "https://formulae.brew.sh/api/cask/cisco-jabber.json",
    "https://formulae.brew.sh/api/cask/microsoft-auto-update.json",
    "https://formulae.brew.sh/api/cask/box-drive.json",
    "https://formulae.brew.sh/api/cask/session-manager-plugin.json",
    "https://formulae.brew.sh/api/cask/microsoft-office-businesspro.json",
    # New PKG apps (batch 1 - 4 apps)
    "https://formulae.brew.sh/api/cask/arq.json",
    "https://formulae.brew.sh/api/cask/mega.json",
    "https://formulae.brew.sh/api/cask/mullvad-vpn.json",
    "https://formulae.brew.sh/api/cask/multipass.json",
    # New PKG apps (batch 2 - 1 app)
    "https://formulae.brew.sh/api/cask/whatsize.json",
    # New PKG apps (batch 3 - 12 apps)
    "https://formulae.brew.sh/api/cask/aptible.json",
    "https://formulae.brew.sh/api/cask/bankid.json",
    "https://formulae.brew.sh/api/cask/basictex.json",
    "https://formulae.brew.sh/api/cask/blackhole-16ch.json",
    "https://formulae.brew.sh/api/cask/blackhole-2ch.json",
    "https://formulae.brew.sh/api/cask/blackhole-64ch.json",
    "https://formulae.brew.sh/api/cask/clamxav.json",
    "https://formulae.brew.sh/api/cask/displaycal.json",
    "https://formulae.brew.sh/api/cask/duo-connect.json",
    "https://formulae.brew.sh/api/cask/emclient.json",
    "https://formulae.brew.sh/api/cask/enclave.json",
    "https://formulae.brew.sh/api/cask/enpass.json",
    "https://formulae.brew.sh/api/cask/bricklink-studio.json",
    "https://formulae.brew.sh/api/cask/digikam.json",
    "https://formulae.brew.sh/api/cask/dymo-connect.json",
    "https://formulae.brew.sh/api/cask/expressvpn.json",
    "https://formulae.brew.sh/api/cask/fuse-t.json",
    "https://formulae.brew.sh/api/cask/gog-galaxy.json",
    "https://formulae.brew.sh/api/cask/ibm-aspera-connect.json",
    "https://formulae.brew.sh/api/cask/low-profile.json",
    "https://formulae.brew.sh/api/cask/ltspice.json",
    "https://formulae.brew.sh/api/cask/microsoft-excel.json",
    "https://formulae.brew.sh/api/cask/microsoft-onenote.json",
    "https://formulae.brew.sh/api/cask/microsoft-openjdk.json",
    "https://formulae.brew.sh/api/cask/microsoft-outlook.json",
    "https://formulae.brew.sh/api/cask/microsoft-powerpoint.json",
    "https://formulae.brew.sh/api/cask/microsoft-word.json",
    "https://formulae.brew.sh/api/cask/naps2.json",
    "https://formulae.brew.sh/api/cask/okta-verify.json",
    "https://formulae.brew.sh/api/cask/opencloud.json",
    "https://formulae.brew.sh/api/cask/opentoonz.json",
    "https://formulae.brew.sh/api/cask/osquery.json",
    "https://formulae.brew.sh/api/cask/outset.json",
    "https://formulae.brew.sh/api/cask/owncloud.json",
    "https://formulae.brew.sh/api/cask/purevpn.json",
    "https://formulae.brew.sh/api/cask/radio-silence.json",
    "https://formulae.brew.sh/api/cask/ringcentral.json",
    "https://formulae.brew.sh/api/cask/rocketman-choices-packager.json",
    "https://formulae.brew.sh/api/cask/salesforce-cli.json",
    "https://formulae.brew.sh/api/cask/securesafe.json",
    "https://formulae.brew.sh/api/cask/shutter-encoder.json",
    "https://formulae.brew.sh/api/cask/spyder.json",
    "https://formulae.brew.sh/api/cask/supportcompanion.json",
    "https://formulae.brew.sh/api/cask/swiftdialog.json",
    "https://formulae.brew.sh/api/cask/tableau-public.json",
    "https://formulae.brew.sh/api/cask/tableau-reader.json",
    "https://formulae.brew.sh/api/cask/teamviewer.json",
    "https://formulae.brew.sh/api/cask/topaz-photo-ai.json",
    "https://formulae.brew.sh/api/cask/topaz-video-ai.json",
    "https://formulae.brew.sh/api/cask/weasis.json",
    "https://formulae.brew.sh/api/cask/xquartz.json",
    "https://formulae.brew.sh/api/cask/insta360-link-controller.json",
    "https://formulae.brew.sh/api/cask/toshiba-color-mfp.json",
    "https://formulae.brew.sh/api/cask/perimeter81.json",
    "https://formulae.brew.sh/api/cask/unifi-identity-endpoint.json",
    "https://formulae.brew.sh/api/cask/wifiman.json",
    "https://formulae.brew.sh/api/cask/r-app.json",
    "https://formulae.brew.sh/api/cask/microsoft-365-copilot.json",
    "https://formulae.brew.sh/api/cask/vnc-server.json",
    "https://formulae.brew.sh/api/cask/mamp.json",
    "https://formulae.brew.sh/api/cask/dotnet-sdk.json",
    "https://formulae.brew.sh/api/cask/powershell@preview.json",
]

@dataclass(frozen=True)
class DirectVendorDmgApp:
    slug: str
    name: str
    description: str
    manifest_url: str
    url_template: str
    bundle_id: str
    team_id: str
    file_name: str
    homepage: str
    publisher: str
    category: str


DIRECT_VENDOR_DMG_APPS = (
    DirectVendorDmgApp(
        slug="magnific_desktop",
        name="Magnific Desktop",
        description="Desktop application for Magnific AI image upscaling and editing",
        manifest_url="https://cdn.magnific.com/ait/magnific-desktop/latest.json",
        url_template="https://cdn.magnific.com/ait/magnific-desktop/{version}/Magnific_{version}_aarch64.dmg",
        bundle_id="com.freepik.magnific.desktop",
        team_id="CCAL5Z426N",
        file_name="Magnific-Desktop-arm64.dmg",
        homepage="https://www.magnific.com/desktop",
        publisher="Freepik Company",
        category="Design",
    ),
)


DIRECT_VENDOR_MANIFEST_MAX_BYTES = 256 * 1024


class _NoRedirectHandler(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def _fetch_direct_vendor_manifest(url):
    parsed = urlparse(url)
    if parsed.scheme not in {"https", "http"}:
        raise ValueError(f"Direct vendor manifest unsupported scheme: {parsed.scheme!r}")
    opener = urllib.request.build_opener(_NoRedirectHandler())
    request = urllib.request.Request(
        url,
        headers={
            "Accept": "application/json",
            "Accept-Encoding": "identity",
            "User-Agent": "IntuneBrew-Collector",
        },
    )
    try:
        with opener.open(request, timeout=20) as response:
            status = getattr(response, "status", response.getcode())
            if status != 200:
                raise ValueError(f"Direct vendor manifest returned HTTP {status}")
            raw = response.read(DIRECT_VENDOR_MANIFEST_MAX_BYTES + 1)
    except urllib.error.HTTPError as exc:
        code = exc.code
        exc.close()
        raise ValueError(f"Direct vendor manifest returned HTTP {code}") from None
    except urllib.error.URLError as exc:
        raise ValueError(f"Direct vendor manifest fetch failed: {exc.reason}") from None
    if len(raw) > DIRECT_VENDOR_MANIFEST_MAX_BYTES:
        raise ValueError(
            f"Direct vendor manifest exceeded {DIRECT_VENDOR_MANIFEST_MAX_BYTES} bytes"
        )
    def _reject_constant(token):
        raise ValueError(f"Nonstandard JSON constant {token!r}")

    try:
        payload = json.loads(raw.decode("utf-8"), parse_constant=_reject_constant)
    except (UnicodeDecodeError, json.JSONDecodeError, RecursionError, ValueError) as exc:
        raise ValueError(f"Direct vendor manifest invalid JSON: {exc}") from None
    if not isinstance(payload, dict):
        raise ValueError("Direct vendor manifest must be a JSON object")
    return payload


def _resolve_direct_vendor_versioned_url(spec, *, fetch_manifest=None):
    loader = _fetch_direct_vendor_manifest if fetch_manifest is None else fetch_manifest
    manifest = loader(spec.manifest_url)
    declared_version = manifest.get("version") if isinstance(manifest, dict) else None
    if (
        not isinstance(declared_version, str)
        or not re.fullmatch(r"[0-9A-Za-z][0-9A-Za-z._-]{0,63}", declared_version)
        or ".." in declared_version
    ):
        raise ValueError(f"Direct vendor manifest invalid version for {spec.slug}")
    return declared_version, spec.url_template.format(version=declared_version)


def _stream_direct_vendor_dmg(url, target):
    """Stream one exact immutable DMG URL via the Requests adapter without draining redirect bodies."""
    with requests.Session() as session:
        request = session.prepare_request(
            requests.Request("GET", url, headers={"User-Agent": DOWNLOAD_USER_AGENTS[0]})
        )
        settings = session.merge_environment_settings(request.url, {}, True, None, None)
        response = session.get_adapter(request.url).send(
            request, timeout=DOWNLOAD_TIMEOUT, **settings
        )
        try:
            kind = response.headers.get("content-type", "").split(";")[0].strip().lower()
            if (
                response.status_code != 200
                or response.url != url
                or kind not in {"application/octet-stream", "application/x-apple-diskimage"}
            ):
                raise CatalogVersionHold("STABLE_DOWNLOAD_REFUSED")
            length = response.headers.get("content-length")
            length = int(length) if length is not None else None
            if length is not None and not 0 < length <= WARP_MAX_DOWNLOAD_BYTES:
                raise CatalogVersionHold("STABLE_DOWNLOAD_SIZE")
            size = 0
            for chunk in response.iter_content(chunk_size=1024 * 1024):
                if not chunk:
                    continue
                if size == 0 and chunk[:64].lstrip().lower().startswith(HTML_PREFIXES):
                    raise CatalogVersionHold("STABLE_DOWNLOAD_REFUSED")
                size += len(chunk)
                if size > WARP_MAX_DOWNLOAD_BYTES:
                    raise CatalogVersionHold("STABLE_DOWNLOAD_SIZE")
                target.write(chunk)
            if size == 0 or (length is not None and size != length):
                raise CatalogVersionHold("STABLE_DOWNLOAD_SIZE")
            target.flush()
        finally:
            response.close()


def collect_direct_vendor_dmg(spec, apps_folder="Apps", *, inspect=None, fetch_manifest=None):
    """Collect a signed vendor versioned direct-DMG app not listed in Homebrew."""
    inspector = inspect_dmg_artifact if inspect is None else inspect
    try:
        with _stable_budget(WARP_DOWNLOAD_DEADLINE):
            declared_version, download_url = _resolve_direct_vendor_versioned_url(
                spec, fetch_manifest=fetch_manifest
            )
            if inspect is None:
                observation = inspector(
                    download_url,
                    spec.bundle_id,
                    team_id=spec.team_id,
                    _cleanup_deadline=lambda: signal.setitimer(signal.ITIMER_REAL, 0),
                    _stream_dmg=_stream_direct_vendor_dmg,
                )
            else:
                observation = inspector(download_url, spec.bundle_id, team_id=spec.team_id)
    except (_StableReleaseDeadline, TimeoutError, CatalogVersionHold) as exc:
        raise ValueError(f"Direct vendor DMG inspection aborted for {spec.slug}: {exc}") from None
    if not isinstance(observation, SignedBundleObservation):
        code = getattr(observation, "code", "UNVERIFIED")
        raise ValueError(f"Direct vendor DMG verification failed for {spec.slug}: {code}")
    version = observation.short_version
    if not isinstance(version, str) or not version or version != version.strip():
        raise ValueError(f"Direct vendor DMG invalid version for {spec.slug}")
    if version != declared_version:
        raise ValueError(
            f"Direct vendor DMG version mismatch for {spec.slug}: manifest={declared_version!r} signed={version!r}"
        )
    os.makedirs(apps_folder, exist_ok=True)
    dir_fd = os.open(apps_folder, os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
    file_path = os.path.join(apps_folder, f"{spec.slug}.json")
    previous = {}
    existing_fd = None
    prior_stat = None
    try:
        fcntl.flock(dir_fd, fcntl.LOCK_EX)
        has_existing = os.path.lexists(file_path)
        if has_existing:
            if os.path.islink(file_path):
                raise ValueError(
                    f"Direct vendor DMG existing catalog path is a symlink for {spec.slug} (PRIOR_ORDER_UNKNOWN)"
                )
            flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
            try:
                existing_fd = os.open(file_path, flags)
            except OSError as exc:
                raise ValueError(
                    f"Direct vendor DMG existing catalog entry unreadable for {spec.slug}: {exc} (PRIOR_ORDER_UNKNOWN)"
                ) from None
            prior_stat = os.fstat(existing_fd)
            if not stat.S_ISREG(prior_stat.st_mode):
                raise ValueError(
                    f"Direct vendor DMG existing catalog entry is not a regular file for {spec.slug} (PRIOR_ORDER_UNKNOWN)"
                )
            dup_fd = os.dup(existing_fd)
            try:
                f = os.fdopen(dup_fd, "r", encoding="utf-8")
            except Exception:
                os.close(dup_fd)
                raise

            def _no_duplicate_keys(pairs):
                obj = {}
                for key, value in pairs:
                    if key in obj:
                        raise ValueError(
                            f"Direct vendor DMG existing catalog entry has duplicate key {key!r} for {spec.slug} (PRIOR_ORDER_UNKNOWN)"
                        )
                    obj[key] = value
                return obj

            def _reject_constant(token):
                raise ValueError(
                    f"Direct vendor DMG existing catalog entry has invalid JSON constant {token!r} for {spec.slug} (PRIOR_ORDER_UNKNOWN)"
                )

            def _parse_finite_float(raw):
                value = float(raw)
                if not math.isfinite(value):
                    raise ValueError(
                        f"Direct vendor DMG existing catalog entry has non-finite float {raw!r} for {spec.slug} (PRIOR_ORDER_UNKNOWN)"
                    )
                return value

            with f:
                loaded = json.load(
                    f,
                    object_pairs_hook=_no_duplicate_keys,
                    parse_constant=_reject_constant,
                    parse_float=_parse_finite_float,
                )
            if not isinstance(loaded, dict):
                raise ValueError(
                    f"Direct vendor DMG existing catalog entry invalid for {spec.slug} (PRIOR_ORDER_UNKNOWN)"
                )
            previous = loaded
        prior_version = previous.get("version")
        if has_existing:
            if not isinstance(prior_version, str) or not prior_version or prior_version != prior_version.strip():
                raise ValueError(
                    f"Direct vendor DMG version order unknown for {spec.slug}: "
                    f"prior={prior_version!r} signed={version!r} (PRIOR_ORDER_UNKNOWN)"
                )
            if prior_version != version:
                # Mirror version_relation.reconcile() regression guards so a stale vendor
                # manifest can never downgrade or ambiguously rewrite a newer entry.
                def _numeric_tuple(raw):
                    if not re.fullmatch(r"(?:0|[1-9][0-9]{0,17})(?:\.(?:0|[1-9][0-9]{0,17}))*", raw):
                        return None
                    return tuple(int(part) for part in raw.split("."))

                new_tuple, old_tuple = _numeric_tuple(version), _numeric_tuple(prior_version)
                if new_tuple is None or old_tuple is None:
                    raise ValueError(
                        f"Direct vendor DMG version order unknown for {spec.slug}: "
                        f"prior={prior_version!r} signed={version!r} (PRIOR_ORDER_UNKNOWN)"
                    )
                width = max(len(new_tuple), len(old_tuple))
                new_pad = new_tuple + (0,) * (width - len(new_tuple))
                old_pad = old_tuple + (0,) * (width - len(old_tuple))
                if new_pad <= old_pad:
                    reason = "DETECTION_REGRESSION" if new_pad < old_pad else "EQUAL_ORDER_TEXT_DIFFERS"
                    raise ValueError(
                        f"Direct vendor DMG version regression for {spec.slug}: "
                        f"prior={prior_version!r} signed={version!r} ({reason})"
                    )
        previous_version = prior_version if has_existing else version
        app_data = {
            **previous,
            "name": spec.name,
            "description": spec.description,
            "version": version,
            "previous_version": previous_version,
            "url": download_url,
            "vendor_url": download_url,
            "sha": observation.artifact_sha256,
            "bundleId": observation.bundle_id,
            "homepage": spec.homepage,
            "fileName": spec.file_name,
            "publisher": spec.publisher,
            "category": previous.get("category") or spec.category,
            "custom_source": spec.slug,
            "bundleIdEvidence": {
                "inspector": observation.inspector,
                "artifactSha256": observation.artifact_sha256,
                "url": download_url,
                "bundleId": observation.bundle_id,
                "teamId": observation.team_id,
            },
        }
        fd, tmp_path = tempfile.mkstemp(prefix=f".{spec.slug}.", suffix=".tmp", dir=apps_folder)
        tmp_unlinked = False
        try:
            with os.fdopen(fd, "w") as f:
                os.fchmod(f.fileno(), 0o644)
                json.dump(app_data, f, indent=2, allow_nan=False)
                f.write("\n")
                f.flush()
                os.fsync(f.fileno())
            if has_existing:
                try:
                    cur_stat = os.lstat(file_path)
                except OSError as exc:
                    raise ValueError(
                        f"Direct vendor DMG destination missing after validation for {spec.slug}: {exc} (PRIOR_ORDER_UNKNOWN)"
                    ) from None
                if (
                    not stat.S_ISREG(cur_stat.st_mode)
                    or (cur_stat.st_dev, cur_stat.st_ino) != (prior_stat.st_dev, prior_stat.st_ino)
                    or cur_stat.st_size != prior_stat.st_size
                    or cur_stat.st_mtime_ns != prior_stat.st_mtime_ns
                ):
                    raise ValueError(
                        f"Direct vendor DMG destination changed after validation for {spec.slug} (PRIOR_ORDER_UNKNOWN)"
                    )
                os.replace(tmp_path, file_path)
                tmp_unlinked = True
            else:
                try:
                    os.link(tmp_path, file_path)
                except FileExistsError:
                    raise ValueError(
                        f"Direct vendor DMG destination appeared after validation for {spec.slug} (PRIOR_ORDER_UNKNOWN)"
                    ) from None
                os.unlink(tmp_path)
                tmp_unlinked = True
        except Exception:
            if not tmp_unlinked:
                try:
                    os.unlink(tmp_path)
                except OSError:
                    pass
            raise
    finally:
        if existing_fd is not None:
            os.close(existing_fd)
        try:
            fcntl.flock(dir_fd, fcntl.LOCK_UN)
        finally:
            os.close(dir_fd)
    return app_data


GOOGLE_CHROME_PKG_URL = "https://dl.google.com/dl/chrome/mac/universal/stable/gcem/GoogleChrome.pkg"
# The cask health scanner matches literal cask URLs as catalog dependencies.
GOOGLE_CHROME_CASK_URL = urljoin("https://formulae.brew.sh/api/cask/", "google-chrome.json")
GOOGLE_CHROME_BUNDLE_ID = "com.google.Chrome"
GOOGLE_CHROME_INSTALLER_SIGNER = "Developer ID Installer: Google LLC (EQHXZ8M8AV)"
GOOGLE_CHROME_VERSION_PATTERN = r"[0-9]{1,10}(?:\.[0-9]{1,10}){3}"


def _verify_google_chrome_package(package):
    verification_options = dict(
        capture_output=True, text=True, timeout=120, env={**os.environ, "LC_ALL": "C"}
    )
    signature = subprocess.run(
        ["/usr/sbin/pkgutil", "--check-signature", str(package)], **verification_options
    )
    status = "Status: signed by a developer certificate issued by Apple for distribution"
    lines = [line.strip() for line in signature.stdout.splitlines()]
    if signature.returncode != 0 or status not in lines or "Certificate Chain:" not in lines:
        raise ValueError("unexpected enterprise package signature")
    chain = lines[lines.index("Certificate Chain:") + 1:]
    leaf = next((line for line in chain if line.startswith("1. ")), None)
    if leaf != f"1. {GOOGLE_CHROME_INSTALLER_SIGNER}":
        raise ValueError("unexpected enterprise package signature")

    assessment = subprocess.run(
        ["/usr/sbin/spctl", "--assess", "--type", "install", "--verbose=2", str(package)],
        **verification_options,
    )
    sources = (assessment.stdout + "\n" + assessment.stderr).splitlines()
    if assessment.returncode != 0 or "source=Notarized Developer ID" not in sources:
        raise ValueError("enterprise package was not accepted as notarized")


def _google_chrome_package_version(expanded):
    metadata = list(expanded.rglob("PackageInfo"))
    distribution = expanded / "Distribution"
    if distribution.is_file():
        metadata.append(distribution)
    versions = {
        bundle.attrib["CFBundleShortVersionString"]
        for path in metadata
        for bundle in ET.parse(path).iter("bundle")
        if bundle.get("id") == GOOGLE_CHROME_BUNDLE_ID and "CFBundleShortVersionString" in bundle.attrib
    }
    if len(versions) != 1:
        raise ValueError("enterprise package must declare one Chrome bundle version")
    version = versions.pop()
    if not re.fullmatch(GOOGLE_CHROME_VERSION_PATTERN, version):
        raise ValueError("invalid Chrome bundle version in enterprise package")
    return version


def collect_google_chrome(apps_folder="Apps"):
    """Collect Chrome's version and SHA-256 from the same signed enterprise package."""
    catalog = Path(apps_folder) / "google_chrome.json"
    with tempfile.TemporaryDirectory(prefix=".google_chrome-", dir=catalog.parent) as directory:
        stage = Path(directory)
        package = stage / "GoogleChrome.pkg"
        with package.open("w+b") as target:
            try:
                size = _stream_to_temp_file(
                    GOOGLE_CHROME_PKG_URL, DOWNLOAD_USER_AGENTS[0], target, https_only=True
                )
            except (requests.RequestException, _OversizedDownload):
                raise ValueError("enterprise package download failed") from None
            if size is None:
                raise ValueError("enterprise package download failed")
            target.seek(0)
            digest = hashlib.sha256()
            for chunk in iter(lambda: target.read(1024 * 1024), b""):
                digest.update(chunk)

        _verify_google_chrome_package(package)
        expanded = stage / "expanded"
        subprocess.run(
            ["/usr/sbin/pkgutil", "--expand", str(package), str(expanded)],
            check=True, capture_output=True, timeout=300,
        )
        version = _google_chrome_package_version(expanded)

        try:
            cask = fetch_cask_data(GOOGLE_CHROME_CASK_URL)
        except (requests.RequestException, CaskUnavailableError, ValueError):
            cask = None
        cask_version = cask.get("version") if isinstance(cask, dict) else None
        if not isinstance(cask_version, str) or not re.fullmatch(GOOGLE_CHROME_VERSION_PATTERN, cask_version):
            print("Google Chrome Homebrew version cross-check unavailable")
        elif cask_version != version:
            print(f"Google Chrome enterprise package version {version} differs from Homebrew {cask_version}")

        app_data = {
            "name": "Google Chrome",
            "description": "Web browser",
            "version": version,
            "url": GOOGLE_CHROME_PKG_URL,
            "vendor_url": GOOGLE_CHROME_PKG_URL,
            "bundleId": GOOGLE_CHROME_BUNDLE_ID,
            "homepage": "https://www.google.com/chrome/",
            "fileName": f"GoogleChrome-{version}.pkg",
            "type": "pkg",
            "changelog": "https://chromereleases.googleblog.com/",
            "category": "Browsers",
            "publisher": "Google LLC",
            "sha": digest.hexdigest(),
        }
        pending = stage / catalog.name
        pending.write_text(json.dumps(app_data, indent=2) + "\n", encoding="utf-8")
        pending.replace(catalog)
    return app_data


# Custom scraper scripts and signed direct-vendor collectors to run
custom_scrapers = [
    ".github/scripts/scrapers/fontagent.sh",
    ".github/scripts/scrapers/aircall_workspace.sh",
    ".github/scripts/scrapers/remotehelp.sh",
    ".github/scripts/scrapers/starface.sh",
    # Chrome uses the enterprise PKG so Keystone is registered and self-updates work (Issue #203)
    collect_google_chrome,
    # Wazuh is not in Homebrew; version is tracked from GitHub releases (Issue #97)
    ".github/scripts/scrapers/wazuh_agent.sh",
    *DIRECT_VENDOR_DMG_APPS,
]

# 30s connect, 120s between reads: a hung vendor server must not stall the nightly run
DOWNLOAD_TIMEOUT = (30, 120)
WARP_MAX_DOWNLOAD_BYTES = 1024 * 1024 * 1024
# Whole Warp verification budget, including every user-agent attempt.
WARP_DOWNLOAD_DEADLINE = 15 * 60
# Runaway guard only; no catalog artifact comes close to this size
MAX_DOWNLOAD_BYTES = 10 * 1024 * 1024 * 1024
# No DMG, PKG (xar), ZIP or tarball can start with these bytes
HTML_PREFIXES = (b"<!doctype", b"<html")
# Different CDNs block different clients, so a single agent leaves apps
# permanently unhashable: existential.audio answers 406 to the default
# python-requests agent, douyin.com 444, frdic.com 429, mobirise/syncovery/
# amarsagoo 403, and hopperapp.com serves only a browser agent. Try them in
# order and give up only when every attempt fails.
#
# Keep this list in sync with ATTEMPTS in check_download_urls.py, the sibling
# script that probes these same URLs; the agent strings are deliberately
# identical so both scripts look the same to a vendor allowlist. This is
# duplicated rather than imported because collect_app_info.py is loaded by
# path (tests use importlib) and .github/scripts is not always on sys.path.
DOWNLOAD_USER_AGENTS = (
    "IntuneBrew-URL-Health-Check/1.0",
    "curl/8.4.0",
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/126.0 Safari/537.36",
)


class _OversizedDownload(Exception):
    """Raised when a body passes MAX_DOWNLOAD_BYTES, to stop the agent cascade."""


@contextlib.contextmanager
def _https_discovery_response(url, user_agent):
    """Own streaming responses and follow HTTPS hops without preloading bodies."""
    current, response = url, None
    with requests.Session() as session:
        try:
            for _ in range(11):
                try:
                    parsed = urlparse(current)
                    if (parsed.scheme != 'https' or not parsed.hostname
                            or parsed.username is not None or parsed.password is not None
                            or parsed.fragment):
                        break
                except (TypeError, ValueError):
                    break
                request = session.prepare_request(requests.Request('GET', current,
                    headers={'User-Agent': user_agent}))
                settings = session.merge_environment_settings(request.url, {}, True, None, None)
                # Session.send prepares the next redirect even with redirects
                # disabled, reading resp.content without our byte cap. The
                # adapter leaves raw redirect bodies unread and keeps TLS,
                # proxy and CA settings from the normal Requests session.
                response = session.get_adapter(request.url).send(request,
                    timeout=DOWNLOAD_TIMEOUT, **settings)
                if response.status_code not in {301, 302, 303, 307, 308}:
                    yield response
                    return
                location = response.headers.get('Location')
                response.close()
                response = None
                if not isinstance(location, str) or not location:
                    break
                current = urljoin(current, location)
            yield None
        finally:
            if response is not None:
                response.close()


def _stream_to_temp_file(url, user_agent, temp_file, *, https_only=False, charge=None):
    """Download url into temp_file with one agent. Returns the byte count, or None.

    None means this attempt is unusable (HTTP error, HTML page, empty body) and
    the caller should fall through to the next agent, exactly as check_url does
    in check_download_urls.py. Raises _OversizedDownload when the size cap trips,
    because another agent would only re-download the same oversized file.
    """
    temp_file.seek(0)
    temp_file.truncate()

    response_context = _https_discovery_response(url, user_agent) if https_only else contextlib.closing(requests.get(
        url,
        stream=True,
        timeout=DOWNLOAD_TIMEOUT,
        headers={"User-Agent": user_agent},
    ))
    # An abandoned attempt leaves a half-read stream behind, so release it the
    # way check_url does in check_download_urls.py before the next agent runs.
    with response_context as response:
        if response is None:
            return None
        response.raise_for_status()
        content_type = response.headers.get("Content-Type", "").partition(";")[0].strip().lower()
        if content_type in {"text/html", "application/xhtml+xml"}:
            print(f"Refusing to hash HTML page served as a binary: {url}")
            return None

        bytes_written = 0
        first_chunk = True
        for chunk in response.iter_content(chunk_size=8192):
            if not chunk:
                continue

            if charge is not None:
                charge(len(chunk))

            if first_chunk:
                first_chunk = False
                prefix = chunk[:64].lstrip().lower()
                if prefix.startswith(HTML_PREFIXES):
                    print(f"Refusing to hash HTML page served as a binary: {url}")
                    return None

            bytes_written += len(chunk)
            if bytes_written > MAX_DOWNLOAD_BYTES:
                raise _OversizedDownload(
                    f"Download exceeded size cap of {MAX_DOWNLOAD_BYTES} bytes, aborting: {url}"
                )

            temp_file.write(chunk)

        temp_file.flush()

        if bytes_written == 0:
            print(f"Empty response body, refusing to hash: {url}")
            return None

        return bytes_written


def calculate_file_hash(url, *, charge=None):
    """Download a file and calculate its SHA256 hash."""
    print(f"📥 Downloading file from {url} to calculate hash...")

    # Create a temporary file
    limits = {"charge": charge} if charge is not None else {}
    with tempfile.NamedTemporaryFile(delete=False) as temp_file:
        try:
            for user_agent in DOWNLOAD_USER_AGENTS:
                try:
                    if _stream_to_temp_file(url, user_agent, temp_file, **limits) is None:
                        continue
                except _ChecksumBudgetExceeded:
                    raise
                except _OversizedDownload as e:
                    print(str(e))
                    return None
                except Exception as e:
                    print(f"❌ Error calculating hash: {str(e)}")
                    continue

                # Calculate SHA256 hash
                sha256_hash = hashlib.sha256()
                with open(temp_file.name, 'rb') as f:
                    for chunk in iter(lambda: f.read(4096), b''):
                        sha256_hash.update(chunk)

                return sha256_hash.hexdigest()

            print(f"❌ No user agent could download a hashable file: {url}")
            return None
        finally:
            # Clean up the temporary file
            try:
                os.unlink(temp_file.name)
            except Exception as e:
                print(f"Warning: Could not delete temporary file: {str(e)}")

PALE_MOON_CASK = 'pale-moon'
PALE_MOON_BUNDLE_ID = 'org.mozilla.pale moon'
PALE_MOON_TEAM_ID = 'Q2CJ6Y7329'


def _is_pale_moon_bundle_id(source_cask, bundle_id):
    return source_cask == PALE_MOON_CASK and bundle_id == PALE_MOON_BUNDLE_ID


def _mounted_bundle_metadata(mount_point, bundle_id, team_id=None, *, app_name=None,
                             expected_build=None, source_cask=None):
    """Read exactly one matching real app, never following a symlink out of a DMG."""
    mount = Path(mount_point).resolve()
    candidates = []
    stage, component_kind, container = "root_enumeration", None, None

    def unreadable(error):
        """Report bounded public metadata without changing the refusal."""
        try:
            error_name = type(error).__name__
            allowed_errors = {"PermissionError", "FileNotFoundError", "NotADirectoryError",
                              "OSError", "ValueError", "InvalidFileException", "ExpatError",
                              "OverflowError", "UnicodeDecodeError", "TypeError"}
            number = getattr(error, "errno", None)
            public_bundle = (bundle_id if type(bundle_id) is str and
                             re.fullmatch(r"[A-Za-z0-9_.-]{1,200}", bundle_id) else None)
            diagnostic = {"stage": stage, "component": component_kind,
                          "container": container, "bundleId": public_bundle,
                          "exception": error_name if error_name in allowed_errors else "Exception",
                          "errno": number if type(number) is int and 1 <= number <= 255 else None,
                          "python": [sys.version_info.major, sys.version_info.minor]}
            print("DMG_READER_DIAG v1 " + json.dumps(diagnostic, sort_keys=True))
        except Exception:
            pass
        return InspectionRefusal("CANDIDATE_UNREADABLE", True)

    try:
        if app_name is not None:
            if (type(app_name) is not str or not app_name.endswith('.app')
                    or '/' in app_name or '\\' in app_name or not app_name.isprintable()
                    or len(app_name) > 255 or team_id is not None):
                return InspectionRefusal('APP_NAME_INVALID', True)
            expected_name = unicodedata.normalize('NFD', app_name)
        if team_id is not None:
            # Signed direct-vendor DMGs are uploaded intact to Intune, which can
            # deploy sibling apps from the mounted volume. Stream-walk the whole
            # volume without following symlinks and fail closed on any unreadable
            # directory, budget overflow, or unexpected bundle.
            volume_meta = {".Trashes", ".TemporaryItems", ".Spotlight-V100",
                           ".fseventsd", ".DocumentRevisions-V100"}
            unexpected_suffixes = (".pkg", ".mpkg")
            stack = [(mount, 0, False)]
            seen_entries = 0
            while stack:
                current_dir, depth, in_vol_meta = stack.pop()
                if depth > 16:
                    return InspectionRefusal("CANDIDATE_UNREADABLE", True)
                stage = "root_enumeration" if depth == 0 else "container_enumeration"
                entries = []
                with os.scandir(current_dir) as it:
                    for dirent in it:
                        seen_entries += 1
                        if seen_entries > 2000:
                            return InspectionRefusal("CANDIDATE_UNREADABLE", True)
                        entries.append(dirent)
                entries.sort(key=lambda item: item.name)
                for dirent in entries:
                    entry = Path(dirent.path)
                    if depth == 0:
                        container = {".fseventsd": "fseventsd", ".background": "background",
                                     ".DocumentRevisions-V100": "document_revisions",
                                     ".Spotlight-V100": "spotlight", ".TemporaryItems": "temporary_items",
                                     ".HFS+ Private Directory Data\r": "hfs_private"}.get(
                                         dirent.name, "other_hidden" if dirent.name.startswith(".") else "other_visible")
                    folded = dirent.name.casefold()
                    stage = "entry_symlink"
                    if dirent.is_symlink():
                        if folded.endswith(".app") or folded.endswith(unexpected_suffixes):
                            return InspectionRefusal("UNEXPECTED_BUNDLE", True)
                        link_target = os.readlink(entry).rstrip("/").casefold()
                        if link_target.endswith((".app", ".pkg", ".mpkg")):
                            return InspectionRefusal("UNEXPECTED_BUNDLE", True)
                        continue
                    stage = "entry_classification"
                    if folded.endswith(unexpected_suffixes):
                        return InspectionRefusal("UNEXPECTED_BUNDLE", True)
                    if folded.endswith(".app"):
                        if in_vol_meta or depth > 1 or not dirent.is_dir(follow_symlinks=False):
                            return InspectionRefusal("UNEXPECTED_BUNDLE", True)
                        candidates.append(entry)
                        continue
                    if dirent.is_dir(follow_symlinks=False):
                        contents_dir = entry / "Contents"
                        if (contents_dir.is_dir(follow_symlinks=False)
                                and os.path.lexists(contents_dir / "Info.plist")):
                            return InspectionRefusal("UNEXPECTED_BUNDLE", True)
                        child_vol_meta = in_vol_meta or (depth == 0 and dirent.name in volume_meta)
                        stack.append((entry, depth + 1, child_vol_meta))
            if len(candidates) > 1:
                return InspectionRefusal("UNEXPECTED_BUNDLE", True)
        else:
            for entry in sorted(mount.iterdir()):
                if app_name is not None:
                    # Discovery uses only the exact cask-declared root app, never a
                    # helper, uninstaller or an app found inside another directory.
                    if (unicodedata.normalize('NFD', entry.name) == expected_name
                            and not entry.is_symlink()):
                        candidates.append(entry)
                    continue
                container = {".fseventsd": "fseventsd", ".background": "background",
                             ".DocumentRevisions-V100": "document_revisions",
                             ".Spotlight-V100": "spotlight", ".TemporaryItems": "temporary_items",
                             ".HFS+ Private Directory Data\r": "hfs_private"}.get(
                                 entry.name, "other_hidden" if entry.name.startswith(".") else "other_visible")
                stage = "entry_symlink"
                if entry.is_symlink():
                    continue
                stage = "entry_classification"
                if entry.suffix == ".app":
                    candidates.append(entry)
                elif entry.name in {".Trashes", ".TemporaryItems", ".Spotlight-V100",
                                    ".fseventsd", ".DocumentRevisions-V100"}:
                    # These volume metadata folders are never app installation sources.
                    continue
                elif entry.is_dir():
                    stage = "container_enumeration"
                    candidates.extend(child for child in sorted(entry.iterdir())
                                      if child.suffix == ".app" and not child.is_symlink())
        matches = []
        container = None
        for app in candidates:
            contents, plist = app / "Contents", app / "Contents" / "Info.plist"
            for component_kind, component, directory in [("app", app, True),
                    ("contents", contents, True), ("plist", plist, False)]:
                stage = "component_symlink"
                if component.is_symlink():
                    return InspectionRefusal("SYMLINK_COMPONENT", True)
                try:
                    stage = "component_containment"
                    component.resolve().relative_to(mount)
                    stage = "component_lstat"
                    mode = component.lstat().st_mode
                except (OSError, ValueError) as error:
                    return unreadable(error)
                if not (stat.S_ISDIR(mode) if directory else stat.S_ISREG(mode)):
                    return InspectionRefusal("PLIST_INVALID", True)
            stage = "plist_size"
            if plist.stat().st_size > 1024 * 1024:
                return InspectionRefusal("PLIST_INVALID", True)
            try:
                stage = "plist_read_or_parse"
                with plist.open("rb") as source:
                    info = plistlib.load(source)
            except Exception as error:
                return unreadable(error)
            stage = "metadata_validation"
            if not isinstance(info, dict):
                return InspectionRefusal("PLIST_INVALID", True)
            if app_name is not None:
                identifier = info.get('CFBundleIdentifier')
                if (type(identifier) is not str
                        or not (re.fullmatch(r'[A-Za-z0-9_.-]{1,200}', identifier)
                                or _is_pale_moon_bundle_id(source_cask, identifier))):
                    return InspectionRefusal('BUNDLE_ID_INVALID', True)
                matches.append((info, app))
            elif type(info.get("CFBundleIdentifier")) is str and info["CFBundleIdentifier"] == bundle_id:
                if bundle_id == PALE_MOON_BUNDLE_ID:
                    return InspectionRefusal('BUNDLE_ID_INVALID', True)
                matches.append((info, app))
        if len(matches) > 1:
            return InspectionRefusal("AMBIGUOUS", True)
        if not matches:
            return InspectionRefusal("NOT_FOUND", False)
        info, app = matches[0]
        def valid(value):
            return type(value) is str and 0 < len(value) <= 64 and value.isprintable()
        short = info.get("CFBundleShortVersionString")
        build = info.get("CFBundleVersion")
        if "CFBundleShortVersionString" not in info:
            if not valid_build_only_version(build) or type(expected_build) is not str or build != expected_build:
                return InspectionRefusal("SHORT_MALFORMED", True)
            # Keep the absent field visible so the inspector can tag the fallback.
        elif not valid(short):
            return InspectionRefusal("SHORT_MALFORMED", True)
        if build == "":
            build = None
        elif "CFBundleVersion" in info and not valid(build):
            return InspectionRefusal("BUILD_MALFORMED", True)
        # Keep exact root-app selection and require the pinned Developer ID
        # signature before returning the Pale Moon exception.
        pale_moon_exception = app_name is not None and _is_pale_moon_bundle_id(
            source_cask, info['CFBundleIdentifier'])
        if pale_moon_exception:
            bundle_id, team_id = PALE_MOON_BUNDLE_ID, PALE_MOON_TEAM_ID
        if team_id is not None:
            if (type(team_id) is not str or not re.fullmatch(r'[A-Z0-9]{10}', team_id)
                    or not (pale_moon_exception or re.fullmatch(r'[A-Za-z0-9_.-]{1,200}', bundle_id))):
                return InspectionRefusal('SIGNATURE_IDENTITY_INVALID', True)
            requirement = ('anchor apple generic and '
                'certificate 1[field.1.2.840.113635.100.6.2.6] exists and '
                'certificate leaf[field.1.2.840.113635.100.6.1.13] exists and '
                'certificate leaf[subject.OU] = "'+team_id+'" and identifier "'+bundle_id+'"')
            result = subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict',
                                     '-R='+requirement, str(app)], capture_output=True, timeout=120)
            if result.returncode != 0:
                return InspectionRefusal('SIGNATURE_UNVERIFIED', True)
        return (info['CFBundleIdentifier'], short, build) if app_name is not None else (short, build)
    except Exception as error:
        return unreadable(error)


def inspect_dmg_artifact(url, bundle_id, declared_sha256=None, *, team_id=None,
                         _cleanup_deadline=None, app_name=None, expected_build=None,
                         _download_charge=None, _stream_dmg=None, source_cask=None):
    """Hash the one downloaded file before mounting; return bounded evidence only."""
    if app_name is not None and team_id is not None:
        return InspectionRefusal('SIGNATURE_IDENTITY_INVALID', True)
    work = tempfile.mkdtemp(prefix="intunebrew_dmg_")
    mount_point = os.path.join(work, "mount")
    digest = None
    try:
        dmg_path = os.path.join(work, "app.dmg")
        with open(dmg_path, "wb") as dmg:
            if team_id is not None:
                (_stream_signed_dmg if _stream_dmg is None else _stream_dmg)(url, dmg)
            else:
                for user_agent in DOWNLOAD_USER_AGENTS:
                    try:
                        # The legacy stream helper can log signed URLs on refusals.
                        with contextlib.redirect_stdout(io.StringIO()):
                            downloaded = _stream_to_temp_file(url, user_agent, dmg,
                                **({'https_only': True} if app_name is not None else {}),
                                **({'charge': _download_charge} if _download_charge is not None else {}))
                        if downloaded is not None:
                            break
                    except _IdentityBudgetExceeded:
                        return InspectionRefusal("IDENTITY_BUDGET_EXHAUSTED", False)
                    except _OversizedDownload:
                        return InspectionRefusal("DOWNLOAD_FAILED", False)
                    except Exception:
                        continue
                else:
                    return InspectionRefusal("DOWNLOAD_FAILED", False)
        sha = hashlib.sha256()
        with open(dmg_path, "rb") as source:
            for chunk in iter(lambda: source.read(1024 * 1024), b""):
                sha.update(chunk)
        digest = sha.hexdigest()
        os.chmod(dmg_path, 0o400)
        if declared_sha256 is not None and digest != declared_sha256:
            return InspectionRefusal("CHECKSUM_MISMATCH", True, digest)
        result = subprocess.run(
            ["hdiutil", "attach", dmg_path, "-readonly", "-nobrowse", "-noautoopen",
             "-noverify", "-mountpoint", mount_point],
            input=b"y\n" * 10, capture_output=True, timeout=300,
        )
        if result.returncode != 0:
            return InspectionRefusal("MOUNT_FAILED", False, digest)
        # A matching download digest is only a cask pin if one was declared.
        if declared_sha256 is None or team_id is not None:
            expected_build = None
        metadata = _mounted_bundle_metadata(mount_point, bundle_id, team_id,
                                            app_name=app_name, expected_build=expected_build,
                                            source_cask=source_cask)
        if isinstance(metadata, InspectionRefusal):
            return InspectionRefusal(metadata.code, metadata.integrity, digest)
        if app_name is not None:
            bundle_id, short, build = metadata
            if _is_pale_moon_bundle_id(source_cask, bundle_id):
                return SignedBundleObservation(digest, bundle_id, build if short is None else short,
                                               build, inspector=INSPECTOR_VERSION,
                                               team_id=PALE_MOON_TEAM_ID, build_only=short is None)
        else:
            short, build = metadata
        if team_id is not None:
            return SignedBundleObservation(digest, bundle_id, short, build, team_id=team_id)
        return BundleObservation(digest, bundle_id, build if short is None else short, build,
                                 build_only=short is None)
    except Exception:
        return InspectionRefusal("INTERNAL_ERROR", False, digest)
    finally:
        deadline_during_cleanup = False
        if _cleanup_deadline is not None:
            # Never interrupt disk detachment. Each attempt has its own 120s bound.
            try:
                _cleanup_deadline()
            except _StableReleaseDeadline:
                deadline_during_cleanup = True
                _cleanup_deadline()
        for _ in range(2):
            if not os.path.ismount(mount_point):
                break
            try:
                subprocess.run(["hdiutil", "detach", mount_point, "-force"],
                               capture_output=True, timeout=120)
            except Exception:
                pass
        if os.path.ismount(mount_point):
            print("DMG inspection cleanup_incomplete")
            if team_id is not None or app_name is not None:
                return InspectionRefusal('CLEANUP_INCOMPLETE', True, digest)
        else:
            shutil.rmtree(work, ignore_errors=True)
        if deadline_during_cleanup:
            raise _StableReleaseDeadline()


def _bundle_version_in(mount_point, bundle_id):
    metadata = _mounted_bundle_metadata(mount_point, bundle_id)
    return None if isinstance(metadata, InspectionRefusal) else metadata[0]


def read_dmg_bundle_version(url, bundle_id):
    """Compatibility reader; the new reconciliation uses the complete observation."""
    observation = inspect_dmg_artifact(url, bundle_id)
    return observation.short_version if isinstance(observation, BundleObservation) else None


def verify_dmg_bundle_version(app_info, existing_version):
    """Refuse a DMG whose app reports a different version than the catalog entry.

    Intune compares the version inside the mounted DMG with the version it was
    given and fails the install on any difference (issues #275 and #341). Only
    new versions are checked, and only where hdiutil exists, so a run without
    updates downloads nothing extra.
    """
    version = app_info.get("version")
    bundle_id = app_info.get("bundleId")
    if (version == existing_version or not bundle_id
            or not str(app_info.get("fileName", "")).lower().endswith(".dmg")
            or shutil.which("hdiutil") is None):
        return
    found = read_dmg_bundle_version(app_info["url"], bundle_id)
    if found is None:
        print(f"⚠️ Could not read the app version inside the DMG for {app_info.get('name')}, not verified")
    elif found != version:
        raise RuntimeError(
            f"{app_info.get('name')} reports version {found} inside the DMG but the catalog "
            f"would publish {version}; Intune rejects that mismatch, so the update is held back"
        )
    else:
        print(f"✅ DMG app version verified: {found}")



class CatalogVersionHold(RuntimeError):
    def __init__(self, code):
        self.code = code
        super().__init__("DMG release held: " + code)


def is_pkg_only_dmg(cask):
    if not urlparse(cask.get("url", "")).path.lower().endswith(".dmg"):
        return False
    container = cask.get("container")
    if isinstance(container, dict) and container.get("nested"):
        return False
    kinds = {key for artifact in cask.get("artifacts", []) if isinstance(artifact, dict)
             for key in artifact}
    return "pkg" in kinds and not kinds.intersection({"app", "suite"})


# Hold these casks while Homebrew declares checksums that do not match the served DMGs.
PINNED_CASK_CHECKSUM_MISMATCHES = frozenset({
    ("whispering", "52b79ad24f14907fad55673761935ba90ce70c6d3248f804a7d302b62bfef828"),
    ("dbgate", "8a49185ffbca89838c8d719c39f4dfd97853457def69bff59814531cdd0c140d"),
})


VENDOR_CHECKSUM_DEADLINE = 15


class _VendorChecksumDeadline(Exception):
    """Interrupt transport parsing without being retried as an OSError."""


def _vendor_checksum_alarm(signum, frame):
    raise _VendorChecksumDeadline()


def read_vendor_sha256(url):
    """Read one bounded, same-URL checksum sidecar, without retries or redirects."""
    if type(url) is not str:
        return None
    try:
        parsed = urlparse(url)
    except ValueError:
        return None
    if (parsed.scheme != "https" or not parsed.hostname
            or parsed.username is not None or parsed.password is not None
            or parsed.query or parsed.fragment or not parsed.path.lower().endswith(".dmg")):
        return None
    if (threading.current_thread() is not threading.main_thread() or
            not all(hasattr(signal, name) for name in (
                "SIGALRM", "ITIMER_REAL", "setitimer", "getitimer")) or
            any(signal.getitimer(signal.ITIMER_REAL))):
        return None
    filename = unquote(parsed.path.rsplit("/", 1)[-1])
    previous = signal.signal(signal.SIGALRM, _vendor_checksum_alarm)
    try:
        signal.setitimer(signal.ITIMER_REAL, VENDOR_CHECKSUM_DEADLINE)
        response = requests.get(url + ".sha256", stream=True, timeout=(5, 5), allow_redirects=False)
        try:
            if response.status_code != 200:
                return None
            body = bytearray()
            for chunk in response.iter_content(chunk_size=1):
                if len(body) + len(chunk) > 4096:
                    return None
                body.extend(chunk)
            match = re.fullmatch(r"([0-9a-fA-F]{64}) [ *](.+)\n?", body.decode("ascii"))
            return match[1].lower() if match and match[2] == filename else None
        finally:
            response.close()
    except (_VendorChecksumDeadline, requests.RequestException, UnicodeError, ValueError):
        return None
    finally:
        try:
            signal.setitimer(signal.ITIMER_REAL, 0)
        finally:
            signal.signal(signal.SIGALRM, previous if previous is not None else signal.SIG_DFL)


class _StableReleaseDeadline(BaseException):
    """Escape the legacy inspector's broad Exception handlers without retrying."""


@contextlib.contextmanager
def _stable_budget(seconds):
    if (threading.current_thread() is not threading.main_thread()
            or not all(hasattr(signal, name) for name in
                       ('SIGALRM', 'ITIMER_REAL', 'setitimer', 'getitimer'))
            or any(signal.getitimer(signal.ITIMER_REAL))):
        raise CatalogVersionHold('STABLE_DEADLINE_UNAVAILABLE')
    def expired(signum, frame):
        raise _StableReleaseDeadline()
    previous = signal.signal(signal.SIGALRM, expired)
    try:
        signal.setitimer(signal.ITIMER_REAL, seconds)
        yield
    except _StableReleaseDeadline:
        raise CatalogVersionHold('STABLE_DEADLINE_EXCEEDED') from None
    finally:
        try:
            signal.setitimer(signal.ITIMER_REAL, 0)
        finally:
            signal.signal(signal.SIGALRM, previous if previous is not None else signal.SIG_DFL)


def _stable_url_allowed(url, source):
    if type(url) is not str or not 0 < len(url) <= 2048 or any(not 33 <= ord(c) <= 126 for c in url):
        return False
    try:
        parsed = urlparse(url)
        return (parsed.scheme == 'https' and parsed.hostname in source.hosts
                and parsed.port in (None, 443) and parsed.username is None and parsed.password is None
                and not parsed.query and not parsed.fragment and bool(parsed.path))
    except (ValueError, AttributeError):
        return False


def _current_vendor_status(url, source):
    if not _stable_url_allowed(url, source):
        return None
    try:
        with _stable_budget(15):
            response = requests.get(url, stream=True, timeout=(5, 5), allow_redirects=False,
                                    headers={'User-Agent': DOWNLOAD_USER_AGENTS[0]})
            try:
                return response.status_code
            finally:
                response.close()
    except (requests.RequestException, CatalogVersionHold, ValueError, _StableReleaseDeadline):
        # Availability uncertainty keeps the existing reconciliation path.
        return None


def _resolve_vendor_stable(source):
    current, seen = source.url, set()
    for hop in range(4):
        if current in seen or not _stable_url_allowed(current, source):
            raise CatalogVersionHold('STABLE_URL_REFUSED')
        seen.add(current)
        response = requests.get(current, stream=True, timeout=(5, 5), allow_redirects=False,
                                headers={'User-Agent': DOWNLOAD_USER_AGENTS[0]})
        try:
            if response.status_code == 200:
                if (current == source.url or response.url != current
                        or not urlparse(current).path.endswith('.dmg')):
                    raise CatalogVersionHold('STABLE_URL_MUTABLE')
                return current
            if response.status_code not in {301, 302, 303, 307, 308} or hop == 3:
                raise CatalogVersionHold('STABLE_URL_UNAVAILABLE')
            location = response.headers.get('Location')
            if type(location) is not str or not location:
                raise CatalogVersionHold('STABLE_URL_REFUSED')
            current = urljoin(current, location)
        finally:
            response.close()
    raise CatalogVersionHold('STABLE_URL_REFUSED')


def _stream_signed_dmg(url, target):
    """One exact immutable URL, no redirect or user-agent retry."""
    response = requests.get(url, stream=True, timeout=DOWNLOAD_TIMEOUT, allow_redirects=False,
                            headers={'User-Agent': DOWNLOAD_USER_AGENTS[0]})
    try:
        kind = response.headers.get('content-type', '').split(';')[0].strip().lower()
        if (response.status_code != 200 or response.url != url
                or kind not in {'application/octet-stream', 'application/x-apple-diskimage'}):
            raise CatalogVersionHold('STABLE_DOWNLOAD_REFUSED')
        length = response.headers.get('content-length')
        length = int(length) if length is not None else None
        if length is not None and not 0 < length <= WARP_MAX_DOWNLOAD_BYTES:
            raise CatalogVersionHold('STABLE_DOWNLOAD_SIZE')
        size = 0
        for chunk in response.iter_content(chunk_size=1024 * 1024):
            if not chunk:
                continue
            if size == 0 and chunk[:64].lstrip().lower().startswith(HTML_PREFIXES):
                raise CatalogVersionHold('STABLE_DOWNLOAD_REFUSED')
            size += len(chunk)
            if size > WARP_MAX_DOWNLOAD_BYTES:
                raise CatalogVersionHold('STABLE_DOWNLOAD_SIZE')
            target.write(chunk)
        if size == 0 or (length is not None and size != length):
            raise CatalogVersionHold('STABLE_DOWNLOAD_SIZE')
        target.flush()
    finally:
        response.close()


def _versioned_vendor_prior(prior, raw_cask, cask):
    """Protect existing versioned vendor entries, including ordinary upgrades."""
    source = VENDOR_STABLE_SOURCES.get(cask)
    return (isinstance(source, StableSource) and isinstance(raw_cask, dict)
            and prior.get('url') != raw_cask.get('url')
            and _stable_url_allowed(prior.get('url'), source)
            and versioned_dmg_url(prior.get('url'), prior.get('version')))


def _recover_vendor_stable(app_info, prior, raw_cask, cask):
    source = VENDOR_STABLE_SOURCES.get(cask)
    if (source is None or not isinstance(raw_cask, dict) or app_info.get('homebrew_formula')
            or app_info.get('url') != raw_cask.get('url')
            or not versioned_dmg_url(raw_cask.get('url'), raw_cask.get('version'))
            or not str(app_info.get('fileName', '')).endswith('.dmg')):
        return False
    status = _current_vendor_status(raw_cask['url'], source)
    if _versioned_vendor_prior(prior, raw_cask, cask) and status not in {200, 404, 410}:
        raise CatalogVersionHold('AVAILABILITY_UNCERTAIN')
    if status not in {404, 410}:
        return False
    declared = raw_cask.get('sha256')
    bundle_id = prior.get('bundleId')
    if (not isinstance(declared, str) or not re.fullmatch(r'[a-fA-F0-9]{64}', declared)
            or type(bundle_id) is not str or not re.fullmatch(r'[A-Za-z0-9_.-]{1,200}', bundle_id)
            or bundle_id != app_info.get('bundleId') or not isinstance(source, StableSource)
            or not re.fullmatch(r'[A-Z0-9]{10}', source.team_id)):
        raise CatalogVersionHold('RECOVERY_IDENTITY_UNPROVEN')
    try:
        with _stable_budget(WARP_DOWNLOAD_DEADLINE):
            resolved = _resolve_vendor_stable(source)
            observation = inspect_dmg_artifact(resolved, bundle_id, team_id=source.team_id,
                _cleanup_deadline=lambda: signal.setitimer(signal.ITIMER_REAL, 0))
        # This reader owns its own short timer, after disk cleanup has completed.
        sidecar = read_vendor_sha256(resolved)
    except _StableReleaseDeadline:
        raise CatalogVersionHold('STABLE_DEADLINE_EXCEEDED') from None
    except (requests.RequestException, ValueError):
        raise CatalogVersionHold('STABLE_DOWNLOAD_REFUSED') from None
    decision = availability_recovery(RecoveryInput(status, raw_cask.get('version'), declared.lower(),
        source.url, resolved, bundle_id, source.team_id, observation, sidecar,
        PriorEntry(prior.get('version'), prior.get('sha'), prior.get('url'))))
    evidence = {'cask': cask, 'action': decision.action, 'reason': decision.reason,
                'relation': decision.relation, 'sourceRelease': str(raw_cask.get('version'))[:256],
                'currentStatus': status, 'stableUrl': source.url, 'resolvedUrl': resolved,
                'declaredSha256': declared.lower(), 'vendorSha256': sidecar,
                'sidecar': 'present' if sidecar is not None else 'absent',
                'priorVersion': str(prior.get('version', ''))[:256], 'verified': decision.verified}
    if isinstance(observation, SignedBundleObservation):
        evidence.update(artifactSha256=observation.artifact_sha256,
                        observedShort=observation.short_version, observedBuild=observation.bundle_version,
                        teamId=observation.team_id, inspector=observation.inspector)
    if len(version_evidence) < 5000:
        version_evidence.append(evidence)
    if decision.action == 'HOLD':
        raise CatalogVersionHold(decision.reason)
    app_info.update(version=decision.version, sha=decision.sha, url=resolved, vendor_url=resolved,
                    fileName=get_filename_from_url(resolved))
    return True


def _identity_selection(app_info, raw_cask, cask):
    """Exact root app selection shared by missing and known identity lanes."""
    if (app_info.get('homebrew_formula') or app_info.get('type')
            or cask in VENDOR_STABLE_SOURCES or not isinstance(raw_cask, dict)
            or raw_cask.get('deprecated') or raw_cask.get('disabled')
            or app_info.get('url') != raw_cask.get('url')
            or not str(app_info.get('fileName', '')).lower().endswith('.dmg')
            or shutil.which('hdiutil') is None):
        return None
    source_url = raw_cask.get('url')
    if type(source_url) is not str:
        return None
    parsed = urlparse(source_url)
    if (parsed.scheme != 'https' or not parsed.hostname or parsed.username is not None
            or parsed.password is not None or parsed.fragment):
        return None
    artifacts = raw_cask.get('artifacts')
    if not isinstance(artifacts, list) or any(not isinstance(a, dict) for a in artifacts):
        return None
    if any(set(a) & {'pkg', 'installer', 'suite', 'preflight', 'postflight'} for a in artifacts):
        return None
    apps = [a for a in artifacts if 'app' in a]
    if len(apps) != 1:
        return None
    names = apps[0]['app']
    if (not isinstance(names, list) or len(names) != 1 or type(names[0]) is not str
            or not names[0].endswith('.app') or '/' in names[0] or '\\' in names[0]
            or not names[0].isprintable() or len(names[0]) > 255
            or apps[0].get('target', '/Applications/' + names[0]) != '/Applications/' + names[0]):
        return None
    checksum = raw_cask.get('sha256')
    declared = checksum.lower() if isinstance(checksum, str) and re.fullmatch(r'[A-Fa-f0-9]{64}', checksum) else None
    return names[0], declared


def discover_missing_bundle_id(app_info, prior, raw_cask, cask):
    """Inspect a cask's exact root app only when no effective identity is known."""
    prior_bundle_id = prior.get('bundleId') if isinstance(prior, dict) else None
    # The regular-cask merge retires generated font receipts. They are not a
    # vendor app identity and must not suppress discovery after that transition.
    if (isinstance(prior, dict) and 'font_payload' in prior and isinstance(app_info.get('name'), str)
            and prior_bundle_id == 'com.intunebrew.' + sanitize_filename(app_info['name'])):
        prior_bundle_id = None
    if app_info.get('bundleId') or prior_bundle_id:
        return None
    selection = _identity_selection(app_info, raw_cask, cask)
    if selection is None:
        return None
    app_name, declared = selection
    source_url = raw_cask['url']
    try:
        with _stable_budget(WARP_DOWNLOAD_DEADLINE):
            observation = inspect_dmg_artifact(source_url, None, declared, app_name=app_name,
                expected_build=raw_cask.get('version'), source_cask=cask,
                _cleanup_deadline=lambda: signal.setitimer(signal.ITIMER_REAL, 0))
    except CatalogVersionHold as error:
        raise CatalogVersionHold('BUNDLE_ID_' + error.code) from None
    if isinstance(observation, InspectionRefusal):
        raise CatalogVersionHold('BUNDLE_ID_' + observation.code)
    if not isinstance(observation, BundleObservation):
        raise CatalogVersionHold('BUNDLE_ID_OBSERVATION_INVALID')
    app_info['bundleId'] = observation.bundle_id
    return observation



class _IdentityBudgetExceeded(Exception):
    pass


class IdentityBudget:
    """Bound added known-ID backfill work, including failed download attempts."""
    def __init__(self, artifacts=40, byte_limit=4 * 1024 ** 3, seconds=45 * 60):
        self.artifacts = artifacts
        self.bytes_left = byte_limit
        self.deadline = time.monotonic() + seconds

    def reserve(self):
        if self.artifacts <= 0 or self.bytes_left <= 0 or self.deadline <= time.monotonic():
            return False
        self.artifacts -= 1
        return True

    def charge(self, size):
        if size > self.bytes_left or time.monotonic() >= self.deadline:
            raise _IdentityBudgetExceeded()
        self.bytes_left -= size


identity_budget = IdentityBudget()
identity_evidence = []
identity_last_attempted = None


def _identity_record(cask, status, reason=None, **details):
    identity_evidence.append(dict(cask=cask, status=status, reason=reason, **details))


def observe_bundle_identity(app_info, prior, raw_cask, cask):
    """Prove known identities before any legacy version planner shortcut."""
    global identity_last_attempted
    prior = prior or {}
    app_info.pop('bundleIdEvidence', None)
    if cask == 'spotify':
        # The signed Spotify path must inspect and bind the version and checksum itself.
        return None
    selection = _identity_selection(app_info, raw_cask, cask)
    if selection is None:
        _identity_record(cask, 'UNVERIFIED', 'INELIGIBLE')
        return None
    app_name, declared = selection
    if not app_info.get('bundleId'):
        observation = discover_missing_bundle_id(app_info, prior, raw_cask, cask)
    else:
        proof = prior.get('bundleIdEvidence')
        cask_version = raw_cask.get('version')
        pinned_version = cask_version if cask_version == prior.get('version') else None
        if identity_plan(proof, app_info['url'], declared,
                         app_info.get('sha') if declared else prior.get('sha'),
                         app_name, app_info['bundleId'], expected_build=pinned_version) == 'REUSE':
            app_info['bundleIdEvidence'] = dict(proof)
            _identity_record(cask, 'VERIFIED_MATCH', 'BOUND_EVIDENCE_REUSED', liveBytesVerified=False)
            return None
        prior_build_only = isinstance(proof, dict) and 'buildOnlyVersion' in proof
        if not identity_budget.reserve():
            if prior_build_only:
                raise CatalogVersionHold('BUNDLE_ID_IDENTITY_BUDGET_EXHAUSTED')
            _identity_record(cask, 'DEFERRED', 'IDENTITY_DEFERRED')
            return None
        # A required fresh signature uses the budget without advancing the rotation.
        if not (prior.get('homebrew_cask') == cask
                and _is_pale_moon_bundle_id(cask, prior.get('bundleId'))):
            identity_last_attempted = cask
        try:
            remaining = max(0.001, identity_budget.deadline - time.monotonic())
            with _stable_budget(min(WARP_DOWNLOAD_DEADLINE, remaining)):
                observation = inspect_dmg_artifact(app_info['url'], None, declared,
                    app_name=app_name, expected_build=cask_version, _download_charge=identity_budget.charge,
                    source_cask=cask,
                    _cleanup_deadline=lambda: signal.setitimer(signal.ITIMER_REAL, 0))
        except CatalogVersionHold as error:
            if error.code not in {'STABLE_DEADLINE_EXCEEDED', 'STABLE_DEADLINE_UNAVAILABLE'}:
                raise
            observation = InspectionRefusal('IDENTITY_DEADLINE', False)
        if isinstance(observation, InspectionRefusal):
            if prior_build_only or observation.integrity or observation.code not in {
                    "DOWNLOAD_FAILED", "MOUNT_FAILED", "IDENTITY_BUDGET_EXHAUSTED", "IDENTITY_DEADLINE"}:
                raise CatalogVersionHold('BUNDLE_ID_' + observation.code)
            _identity_record(cask, 'DEFERRED', observation.code)
            return None
    if not isinstance(observation, BundleObservation):
        raise CatalogVersionHold('BUNDLE_ID_OBSERVATION_INVALID')
    signed_pale_moon = (_is_pale_moon_bundle_id(cask, observation.bundle_id)
                        and isinstance(observation, SignedBundleObservation)
                        and observation.team_id == PALE_MOON_TEAM_ID)
    if (observation.inspector != INSPECTOR_VERSION
            or type(observation.artifact_sha256) is not str
            or type(observation.bundle_id) is not str
            or not re.fullmatch(r'[0-9a-f]{64}', observation.artifact_sha256)
            or not (signed_pale_moon or re.fullmatch(r'[A-Za-z0-9_.-]{1,200}', observation.bundle_id))
            or (declared is not None and declared != observation.artifact_sha256)):
        raise CatalogVersionHold('BUNDLE_ID_OBSERVATION_INVALID')
    app_info['bundleId'] = observation.bundle_id
    app_info['bundleIdEvidence'] = dict(inspector=IDENTITY_INSPECTOR_VERSION,
        artifactSha256=observation.artifact_sha256, url=app_info['url'],
        appName=app_name, bundleId=observation.bundle_id)
    if signed_pale_moon:
        app_info['bundleIdEvidence']['teamId'] = observation.team_id
    if observation.build_only:
        app_info['bundleIdEvidence']['buildOnlyVersion'] = observation.short_version
    _identity_record(cask, 'CORRECTED' if prior.get('bundleId') != observation.bundle_id
                     else 'VERIFIED_MATCH', liveBytesVerified=True)
    return observation


def _reconcile_spotify_dmg(app_info, prior, raw_cask):
    if (not isinstance(raw_cask, dict) or type(raw_cask.get('version')) is not str
            or raw_cask.get('url') != SPOTIFY_DMG_URL or raw_cask.get('sha256') != 'no_check'
            or app_info.get('url') != SPOTIFY_DMG_URL
            or app_info.get('vendor_url', SPOTIFY_DMG_URL) != SPOTIFY_DMG_URL
            or app_info.get('bundleId') != SPOTIFY_BUNDLE_ID
            or app_info.get('homebrew_formula') or app_info.get('type')
            or app_info.get('fileName') != 'SpotifyARM64.dmg'
            or (prior and prior.get('bundleId') != SPOTIFY_BUNDLE_ID)):
        raise CatalogVersionHold('SPOTIFY_SOURCE_CHANGED')
    if shutil.which('hdiutil') is None:
        raise CatalogVersionHold('SPOTIFY_INSPECTOR_UNAVAILABLE')

    with _stable_budget(WARP_DOWNLOAD_DEADLINE):
        observation = inspect_dmg_artifact(
            SPOTIFY_DMG_URL, SPOTIFY_BUNDLE_ID, team_id=SPOTIFY_TEAM_ID,
            _cleanup_deadline=lambda: signal.setitimer(signal.ITIMER_REAL, 0),
        )
    decision = signed_mutable_dmg_version(
        observation, bundle_id=SPOTIFY_BUNDLE_ID, team_id=SPOTIFY_TEAM_ID,
        url=SPOTIFY_DMG_URL,
        prior=PriorEntry(prior.get('version'), prior.get('sha'), prior.get('url')) if prior else None,
    )
    if len(version_evidence) < 5000:
        version_evidence.append({
            'cask': 'spotify', 'action': decision.action, 'reason': decision.reason,
            'relation': decision.relation, 'sourceRelease': raw_cask['version'][:256],
            'verified': decision.verified,
        })
    if decision.action == 'HOLD':
        raise CatalogVersionHold(decision.reason)
    app_info.update(version=decision.version, sha=decision.sha, bundleIdEvidence={
        'inspector': observation.inspector, 'artifactSha256': decision.sha,
        'url': SPOTIFY_DMG_URL, 'bundleId': SPOTIFY_BUNDLE_ID, 'teamId': SPOTIFY_TEAM_ID,
    })
    _identity_record('spotify', 'VERIFIED_MATCH', 'SIGNED_VENDOR_ARTIFACT', liveBytesVerified=True)


def reconcile_vendor_dmg(app_info, prior, raw_cask, cask, *, observation=None):
    """Apply the common rule at the vendor-DMG boundary, before any file write."""
    prior = prior or {}
    supplied = observation is not None
    if cask == 'spotify':
        if supplied:
            raise CatalogVersionHold('SPOTIFY_UNEXPECTED_OBSERVATION')
        _reconcile_spotify_dmg(app_info, prior, raw_cask)
        return
    if supplied and (not isinstance(observation, BundleObservation) or cask in VENDOR_STABLE_SOURCES):
        raise CatalogVersionHold('BUNDLE_ID_OBSERVATION_INVALID')
    # Cached cask/catalog text cannot authorize reusing this ID on fresh bytes.
    if (app_info.get('bundleId') == PALE_MOON_BUNDLE_ID
            and not (_is_pale_moon_bundle_id(cask, app_info['bundleId'])
                     and isinstance(observation, SignedBundleObservation)
                     and observation.bundle_id == PALE_MOON_BUNDLE_ID
                     and observation.team_id == PALE_MOON_TEAM_ID)):
        raise CatalogVersionHold('BUNDLE_ID_SIGNATURE_REQUIRED')
    if not supplied and _recover_vendor_stable(app_info, prior, raw_cask, cask):
        return
    if (not isinstance(raw_cask, dict) or not isinstance(raw_cask.get("version"), str)
            or app_info.get("homebrew_formula") or not app_info.get("bundleId")
            or not str(app_info.get("fileName", "")).lower().endswith(".dmg")
            or shutil.which("hdiutil") is None):
        if supplied:
            raise CatalogVersionHold('BUNDLE_ID_OBSERVATION_INVALID')
        verify_dmg_bundle_version(app_info, prior.get("version"))
        return
    declared = raw_cask.get("sha256")
    declared = declared.lower() if isinstance(declared, str) and re.fullmatch(r"[a-fA-F0-9]{64}", declared) else None
    values = dict(source_release=raw_cask["version"], legacy_version=app_info["version"],
                  declared_sha256=declared, url=app_info["url"], bundle_id=app_info["bundleId"],
                  prior=PriorEntry(prior.get("version"), prior.get("sha"), prior.get("url")) if prior else None,
                  consumer_caps=CATALOG_CONSUMER_CAPABILITIES, source_cask=cask)
    if supplied:
        decision = reconcile(ReconcileInput(**values, observation=observation))
    else:
        decision = plan(ReconcileInput(**values))
    if not supplied and decision.action == "INSPECT":
        observation = inspect_dmg_artifact(app_info["url"], app_info["bundleId"], declared,
                                           expected_build=raw_cask["version"])
        decision = reconcile(ReconcileInput(**values, observation=observation))
    if (decision.action == "HOLD" and decision.reason == "RELATION_UNPROVEN" and declared
            and isinstance(observation, BundleObservation)
            and numeric_suffix_relationship(raw_cask["version"], observation.short_version,
                                            observation.bundle_version)):
        values["vendor_sha256"] = read_vendor_sha256(app_info["url"])
        decision = reconcile(ReconcileInput(**values, observation=observation))
    if decision.action == 'LEGACY_PASS' and _versioned_vendor_prior(prior, raw_cask, cask):
        # A positive probe is insufficient if the subsequent artifact cannot be inspected.
        raise CatalogVersionHold('AVAILABILITY_UNCERTAIN')
    if supplied:
        decision = reconcile_identity(ReconcileInput(**values, observation=observation), prior.get("bundleId"))
    evidence = {"cask": cask, "action": decision.action, "reason": decision.reason,
                "relation": decision.relation, "sourceRelease": raw_cask["version"][:256],
                "declaredSha256": declared or "no_check",
                "priorVersion": str(prior.get("version", ""))[:256], "verified": decision.verified}
    if "vendor_sha256" in values:
        evidence["vendorSha256"] = values["vendor_sha256"]
    if isinstance(observation, (BundleObservation, InspectionRefusal)):
        evidence["artifactSha256"] = observation.artifact_sha256
    if isinstance(observation, BundleObservation):
        evidence.update(observedShort=observation.short_version, observedBuild=observation.bundle_version,
                        artifactSha256=observation.artifact_sha256, inspector=observation.inspector)
    if supplied:
        evidence.update(bundleIdDiscovered=True, observedBundleId=observation.bundle_id,
                        versionVerified=decision.verified)
    if len(version_evidence) < 5000:
        version_evidence.append(evidence)
    if decision.action == "HOLD":
        raise CatalogVersionHold(decision.reason)
    if decision.version is not None:
        app_info["version"] = decision.version
    if decision.sha is not None:
        app_info["sha"] = decision.sha
    return observation


def find_bundle_id(json_string):
    regex_patterns = {
        'pkgutil': r'(?s)"pkgutil"\s*:\s*(?:\[\s*"([^"]+)"(?:,\s*"([^"]+)")?\s*\]|\s*"([^"]+)")',
        'quit': r'(?s)"quit"\s*:\s*(?:\[\s*"([^"]+)"(?:,\s*"([^"]+)")?\s*\]|\s*"([^"]+)")',
        'launchctl': r'(?s)"launchctl"\s*:\s*(?:\[\s*"([^"]+)"(?:,\s*"([^"]+)")?\s*\]|\s*"([^"]+)")'
    }

    for key, pattern in regex_patterns.items():
        match = re.search(pattern, json_string)
        if match:
            if match.group(1):
                return match.group(1)
            elif match.group(3):
                return match.group(3)

    return None

# Reviewed catalog withdrawals. Remove a token to resume normal collection.
PKG_ONLY_DMG = "Our packaging treats a PKG installer in a DMG as a drag-and-drop app."
PKG_ONLY_DMG_VERSION = "Our packaging treats a PKG installer in a DMG as a drag-and-drop app. The catalog version also differs from the app version."
WRONG_BUNDLE_ID_VERSION = "Our packaging uses a bundle ID and version that do not belong to the app."
NO_APP_OR_BUNDLE_ID = "Our packaging targets a bundle ID absent from the package, which installs no app."
WRONG_APP_VERSION = "Intune detection fails because the catalog version differs from the app version in the published file."
WRONG_BUNDLE_ID = "The catalog bundle ID does not belong to the app in the published file."
INSTALLER_ONLY = "The published file contains an installer but no copy of the app itself."
NOT_DISK_IMAGE = "The published file is not a disk image."

WITHDRAWN_CASKS = {
    "4k-slideshow-maker": WRONG_APP_VERSION,
    "4k-stogram": WRONG_APP_VERSION,
    "4k-video-downloader": WRONG_APP_VERSION,
    "4k-video-to-mp3": WRONG_APP_VERSION,
    "abbyy-finereader-pdf": WRONG_APP_VERSION,
    "ableton-live-lite": WRONG_APP_VERSION,
    "ableton-live-suite": WRONG_APP_VERSION,
    "adguard": PKG_ONLY_DMG_VERSION,
    "adlock": PKG_ONLY_DMG,
    "adobe-creative-cloud": INSTALLER_ONLY,
    "adobe-digital-editions": "The installer refuses to run on Macs with Apple silicon and macOS 27 or later.",
    "adobe-dng-converter": PKG_ONLY_DMG_VERSION,
    "amazon-music": INSTALLER_ONLY,
    "android-file-transfer": WRONG_APP_VERSION,
    "android-ndk": WRONG_BUNDLE_ID,
    "android-studio": "Intune DMG detection fails because catalog version 2026.2.1.8 differs from bundle version 2026.2.",
    "appcleaner": WRONG_APP_VERSION,
    "appgate-sdp-client": WRONG_APP_VERSION,
    "axure-rp": WRONG_APP_VERSION,
    "backblaze": INSTALLER_ONLY,
    "binary-ninja-free": WRONG_APP_VERSION,
    "bitrix24": WRONG_APP_VERSION,
    "boom-3d": WRONG_APP_VERSION,
    "box-tools": INSTALLER_ONLY,
    "brave-browser": WRONG_APP_VERSION,
    "calmly-writer": WRONG_BUNDLE_ID,
    "capcut": WRONG_APP_VERSION,
    "cardpresso": "The vendor ZIP does not match the Homebrew checksum. The app has no version for Intune to compare.",
    "ccleaner": PKG_ONLY_DMG_VERSION,
    "chrome-remote-desktop-host": WRONG_APP_VERSION,
    "chronosync": PKG_ONLY_DMG + " The DMG also contains an uninstaller PKG that our packaging could select.",
    "claude-code": NOT_DISK_IMAGE,
    "clickshare": WRONG_APP_VERSION,
    "cloudcompare": WRONG_BUNDLE_ID,
    "cncnet": WRONG_BUNDLE_ID,
    "crossover": WRONG_APP_VERSION,
    "datagraph": WRONG_APP_VERSION,
    "defold": WRONG_APP_VERSION,
    "devtoys": WRONG_APP_VERSION,
    "disk-drill": WRONG_APP_VERSION,
    "dorico": PKG_ONLY_DMG_VERSION,
    "dosbox": WRONG_APP_VERSION,
    "eclipse-dsl": WRONG_BUNDLE_ID,
    "eclipse-installer": WRONG_APP_VERSION,
    "eclipse-jee": WRONG_BUNDLE_ID,
    "eclipse-modeling": WRONG_BUNDLE_ID,
    "eclipse-php": WRONG_BUNDLE_ID,
    "elan": WRONG_APP_VERSION,
    "etrecheckpro": WRONG_APP_VERSION,
    "eudic": WRONG_APP_VERSION,
    "expressvpn": "The published file is an installer app that must run with administrator rights.",
    "filemaker-pro": WRONG_APP_VERSION,
    "firefox@developer-edition": WRONG_APP_VERSION,
    "floorp": WRONG_APP_VERSION,
    "fontlab": WRONG_APP_VERSION,
    "free-download-manager": WRONG_APP_VERSION,
    "garmin-express": PKG_ONLY_DMG + " Our packaging would select a background service for detection.",
    "github": WRONG_APP_VERSION,
    "google-ads-editor": WRONG_APP_VERSION,
    "google-drive": WRONG_APP_VERSION,
    "google-earth-pro": PKG_ONLY_DMG_VERSION,
    "google-web-designer": WRONG_APP_VERSION,
    "gpg-suite": WRONG_BUNDLE_ID_VERSION,
    "guilded": WRONG_APP_VERSION,
    "hma-vpn": INSTALLER_ONLY,
    "hopper-disassembler": WRONG_APP_VERSION,
    "hoppscotch": WRONG_APP_VERSION,
    "insta360-studio": "Our published package does not contain the app.",
    "instantview": WRONG_APP_VERSION,
    "istat-menus": WRONG_APP_VERSION,
    "jellyfin": WRONG_BUNDLE_ID,
    "jump-desktop": WRONG_APP_VERSION,
    "keybase": WRONG_APP_VERSION,
    "kicad": WRONG_BUNDLE_ID,
    "kobo": WRONG_BUNDLE_ID,
    "kodi": WRONG_APP_VERSION,
    "lark": WRONG_APP_VERSION,
    "logitech-g-hub": INSTALLER_ONLY,
    "maccleaner-pro": WRONG_BUNDLE_ID,
    "macfuse": PKG_ONLY_DMG + " There is no app with a usable bundle ID or version for detection.",
    "mailmate": WRONG_APP_VERSION,
    "malwarebytes": WRONG_APP_VERSION,
    "meld": WRONG_APP_VERSION,
    "mimecast": WRONG_APP_VERSION,
    "mitmproxy": WRONG_APP_VERSION,
    "mucommander": WRONG_APP_VERSION,
    "oka-unarchiver": WRONG_BUNDLE_ID,
    "omnissa-horizon-client": WRONG_BUNDLE_ID_VERSION,
    "opal-composer": WRONG_APP_VERSION,
    "openshot-video-editor": WRONG_BUNDLE_ID,
    "openwebstart": INSTALLER_ONLY,
    "oracle-jdk": NO_APP_OR_BUNDLE_ID,
    "orcaslicer": WRONG_BUNDLE_ID,
    "orka": NO_APP_OR_BUNDLE_ID,
    "oversight": INSTALLER_ONLY,
    "packages": PKG_ONLY_DMG,
    "paintbrush": WRONG_APP_VERSION,
    "parallels-client": WRONG_APP_VERSION,
    "philips-hue-sync": WRONG_APP_VERSION,
    "plex": WRONG_APP_VERSION,
    "plex-htpc": WRONG_APP_VERSION,
    "plex-media-server": WRONG_APP_VERSION,
    "plistedit-pro": WRONG_APP_VERSION,
    "positron": WRONG_APP_VERSION,
    "private-internet-access": INSTALLER_ONLY,
    "prusaslicer": WRONG_APP_VERSION,
    "qlvideo": WRONG_BUNDLE_ID,
    "qobuz": WRONG_APP_VERSION,
    "raspberry-pi-imager": WRONG_APP_VERSION,
    "reaper": WRONG_APP_VERSION,
    "resilio-sync": WRONG_APP_VERSION,
    "rhino": WRONG_APP_VERSION,
    "roboform": WRONG_APP_VERSION,
    "royal-tsx": WRONG_APP_VERSION,
    "santa": "The installer can delay moving the app to its final place, so Intune may not detect it after the installation.",
    "screaming-frog-seo-spider": WRONG_APP_VERSION,
    "shureplus-motiv": WRONG_APP_VERSION,
    "sigmaos": WRONG_APP_VERSION,
    "simplysign": WRONG_BUNDLE_ID_VERSION,
    "sketchup": WRONG_BUNDLE_ID,
    "soapui": INSTALLER_ONLY,
    "sonos": WRONG_APP_VERSION,
    "soundanchor": WRONG_BUNDLE_ID,
    "starface": WRONG_BUNDLE_ID,
    "steam": NOT_DISK_IMAGE,
    "stellarium": WRONG_APP_VERSION,
    "stoplight-studio": WRONG_APP_VERSION,
    "sublime-merge": WRONG_APP_VERSION,
    "sublime-text": WRONG_APP_VERSION,
    "syncmate": WRONG_APP_VERSION,
    "synology-drive": PKG_ONLY_DMG_VERSION,
    "tabula": WRONG_APP_VERSION,
    "teamviewer-host": PKG_ONLY_DMG_VERSION,
    "teamviewer-quicksupport": WRONG_APP_VERSION,
    "tenable-nessus-agent": PKG_ONLY_DMG,
    "trae": WRONG_APP_VERSION,
    "twingate": WRONG_APP_VERSION,
    "ungoogled-chromium": WRONG_APP_VERSION,
    "veracrypt": PKG_ONLY_DMG + " A folder on the DMG also blocks packaging.",
    "virtualbox": PKG_ONLY_DMG,
    "vpn-tracker-365": WRONG_APP_VERSION,
    "waterfox": WRONG_APP_VERSION,
    "wechat": WRONG_APP_VERSION,
    "wezterm": WRONG_APP_VERSION,
    "xmind": WRONG_APP_VERSION,
    "zulu": PKG_ONLY_DMG + " The PKG installs no app.",
}


class CaskUnavailableError(Exception):
    """Raised for withdrawn catalog entries and unavailable Homebrew casks."""
    def __init__(self, reason, display_name=None, cask_token=None):
        identifier = display_name or cask_token or "unknown cask"
        super().__init__(f"{identifier}: {reason}")
        self.display_name = display_name
        self.cask_token = cask_token
        self.reason = reason

def get_cask_token(json_url):
    """Extract the Homebrew cask token from an API URL."""
    filename = os.path.basename(urlparse(json_url).path)
    return filename[:-5] if filename.endswith(".json") else filename


def find_app_file(apps_folder, display_name=None, cask_token=None):
    """Resolve an app JSON by stored cask provenance, display name, or cask token."""
    candidates = []
    display_name = CASK_NAMES.get(cask_token, display_name)
    if display_name:
        candidates.append(sanitize_filename(display_name))
    if cask_token:
        candidates.extend(
            [
                cask_token.replace("@", "_").replace("-", "_"),
                sanitize_filename(cask_token),
            ]
        )

    for candidate_name in dict.fromkeys(candidates):
        candidate = os.path.join(apps_folder, f"{candidate_name}.json")
        if os.path.exists(candidate):
            return candidate

    if cask_token:
        for filename in os.listdir(apps_folder):
            if not filename.endswith(".json"):
                continue
            candidate = os.path.join(apps_folder, filename)
            try:
                with open(candidate, "r") as f:
                    app_data = json.load(f)
            except (OSError, ValueError):
                continue
            if source_token(app_data) == cask_token:
                return candidate

    return None


# Two casks whose display names sanitize to the same filename resolve to one
# Apps/*.json and would take turns overwriting it on every run. Collisions are
# collected here instead of being written, and fail the run at the end of main().
filename_collisions = []
collection_failures = []
version_evidence = []


def claim_app_file(file_path, cask_token):
    """Return True when cask_token may write file_path, else record the collision."""
    if not cask_token or not os.path.exists(file_path):
        return True

    try:
        with open(file_path, "r") as f:
            existing_data = json.load(f)
    except (OSError, ValueError):
        # An unreadable file carries no ownership claim, so writing it is the
        # same repair as writing a missing one.
        return True

    existing_cask = source_token(existing_data) or ""
    if not existing_cask or existing_cask == cask_token:
        return True

    filename_collisions.append(
        {
            "file_path": file_path,
            "existing_cask": existing_cask,
            "incoming_cask": cask_token,
        }
    )
    print(
        f"Filename collision: cask '{cask_token}' resolves to {file_path}, "
        f"which belongs to cask '{existing_cask}'. Not writing."
    )
    return False


def report_filename_collisions():
    """Print every recorded collision. Returns True when any were recorded."""
    if not filename_collisions:
        return False

    print("\n" + "=" * 72)
    print(f"FILENAME COLLISIONS DETECTED: {len(filename_collisions)}")
    print("=" * 72)
    print("Two casks map to one Apps JSON file. Nothing was written for the")
    print("casks below. Resolve by renaming one file and setting its")
    print("homebrew_cask, or by dropping one cask from the URL lists.")
    for collision in filename_collisions:
        print("")
        print(f"  File          : {collision['file_path']}")
        print(f"  Owned by cask : {collision['existing_cask']}")
        print(f"  Blocked cask  : {collision['incoming_cask']}")
    print("=" * 72 + "\n")
    return True


def mark_app_deprecated(apps_folder, display_name, reason, cask_token=None):
    """Flag an existing app JSON as deprecated so it is excluded from supported_apps.json."""
    file_path = find_app_file(apps_folder, display_name=display_name, cask_token=cask_token)
    identifier = display_name or cask_token or "unknown cask"
    if not file_path:
        print(f"Cask for {identifier} is unavailable ({reason}) and has no local JSON file, skipping")
        return False
    if not claim_app_file(file_path, cask_token):
        return False
    with open(file_path, "r") as f:
        app_data = json.load(f)
    already_deprecated = app_data.get("deprecated") and app_data.get("deprecation_reason") == reason
    if cask_token:
        source_key = 'homebrew_formula' if app_data.get('homebrew_formula') == cask_token else 'homebrew_cask'
        app_data[source_key] = cask_token
    app_data["deprecated"] = True
    app_data["deprecation_reason"] = reason
    with open(file_path, "w") as f:
        json.dump(app_data, f, indent=2)
    if already_deprecated:
        print(f"{identifier} is already flagged as deprecated")
    else:
        print(f"Flagged {identifier} as deprecated: {reason}")
    return True


# Cask JSON is a few kilobytes: 10s to connect, 30s to read is generous, and a
# stalled endpoint must not hold a worker for the whole run.
CASK_TIMEOUT = (10, 30)
# The connection pool must be at least as large as the worker count, otherwise
# threads queue on the pool instead of on the network.
CASK_WORKERS = 16


class TimeoutSession(requests.Session):
    """requests.Session has no default timeout, so every cask fetch would hang forever."""

    def request(self, method, url, **kwargs):
        kwargs.setdefault("timeout", CASK_TIMEOUT)
        return super().request(method, url, **kwargs)


def build_cask_session():
    """Retry brief HTTP outages without multiplying connection/read timeouts."""
    session = TimeoutSession()
    adapter = requests.adapters.HTTPAdapter(
        pool_connections=CASK_WORKERS,
        pool_maxsize=CASK_WORKERS,
        max_retries=Retry(
            total=2, connect=0, read=0, other=0, status=2,
            allowed_methods=frozenset({"GET"}),
            status_forcelist=(429, 500, 502, 503, 504),
            backoff_factor=0.5,
            respect_retry_after_header=False,
            raise_on_status=False,
        ),
    )
    session.mount("https://", adapter)
    session.mount("http://", adapter)
    return session


cask_session = build_cask_session()

# url -> parsed cask JSON, or the exception raised while fetching it. Filled by
# prefetch_cask_data and read by get_homebrew_app_info.
cask_cache = {}


def fetch_cask_data(json_url):
    """Fetch one cask JSON. Raises CaskUnavailableError when Homebrew no longer serves it."""
    response = cask_session.get(json_url)
    try:
        response.raise_for_status()
    except requests.HTTPError as error:
        if response.status_code == 404:
            token = get_cask_token(json_url)
            if '/api/formula/' in json_url and token in FORMULA_RECIPES:
                # Registered recipes can survive a formula-to-cask migration.
                # Keep their formula identity and bundled-runtime packaging;
                # the cask archive alone may require Homebrew dependencies.
                migrated = cask_session.get(json_url.replace('/api/formula/', '/api/cask/'))
                migrated.raise_for_status()
                data = migrated.json()
                if not isinstance(data, dict) or data.get('token') != token:
                    raise ValueError(f"Unexpected cask identity for migrated formula {token}")
                return data
            raise CaskUnavailableError(
                "cask removed from Homebrew",
                cask_token=token,
            ) from error
        raise
    return response.json()


def prefetch_cask_data(json_urls):
    """Fetch every cask JSON once, in parallel.

    Network only: nothing here touches the Apps folder, so the write ordering the
    catalog depends on stays with the sequential loops in main(). A failure is stored
    and re-raised when its URL is consumed, which keeps the per-app error flow
    (notably 404 -> CaskUnavailableError -> mark_app_deprecated) unchanged.
    """
    unique_urls = list(dict.fromkeys(json_urls))
    cask_cache.clear()
    print(f"\nPrefetching {len(unique_urls)} cask documents with {CASK_WORKERS} workers...")

    with ThreadPoolExecutor(max_workers=CASK_WORKERS) as executor:
        futures = {executor.submit(fetch_cask_data, url): url for url in unique_urls}
        for completed, future in enumerate(as_completed(futures), start=1):
            url = futures[future]
            try:
                cask_cache[url] = future.result()
            except Exception as error:
                cask_cache[url] = error
            if completed % 100 == 0:
                print(f"Prefetched {completed}/{len(unique_urls)} cask documents")

    print(f"Prefetched {len(cask_cache)}/{len(unique_urls)} cask documents")
    return cask_cache


class _WarpDownloadDeadline(Exception):
    """Interrupt reads without urllib3 treating the deadline as an OSError."""


def _warp_deadline_alarm(signum, frame):
    """Abort verification even while a streamed read is blocked."""
    raise _WarpDownloadDeadline()


def get_warp_release_url(data):
    """Return the public Warp artifact only after its full checksum matches."""
    version = data["version"]
    checksum = data.get("sha256")
    if not isinstance(version, str) or not re.fullmatch(
        r"0\.\d{4}\.\d{2}\.\d{2}\.\d{2}\.\d{2}\.stable(?:_\d+)?", version
    ) or not isinstance(checksum, str) or not re.fullmatch(r"[a-fA-F0-9]{64}", checksum):
        raise ValueError("Warp release version or checksum is invalid")
    # The suffix is part of the artifact version even though the catalog's
    # display version omits it. This is Warp's own brew redirect target.
    url = f"https://releases.warp.dev/stable/v{version}/Warp.dmg"
    return _verified_release_url(url, checksum, "Warp", _verify_warp_artifact)


def _verified_release_url(url, checksum, label, verifier):
    """Bound a complete artifact verification, including blocked reads."""
    if (threading.current_thread() is not threading.main_thread() or
            not all(hasattr(signal, name) for name in (
                "SIGALRM", "ITIMER_REAL", "setitimer", "getitimer"))):
        raise ValueError(f"{label} download deadline is unavailable; catalog update refused")
    if any(signal.getitimer(signal.ITIMER_REAL)):
        raise ValueError(f"{label} download deadline timer is occupied; catalog update refused")
    previous = signal.signal(signal.SIGALRM, _warp_deadline_alarm)
    try:
        signal.setitimer(signal.ITIMER_REAL, WARP_DOWNLOAD_DEADLINE)
        return verifier(url, checksum)
    except _WarpDownloadDeadline:
        raise ValueError(f"{label} download exceeded deadline; catalog update refused") from None
    finally:
        try:
            signal.setitimer(signal.ITIMER_REAL, 0)
        finally:
            signal.signal(signal.SIGALRM, previous if previous is not None else signal.SIG_DFL)


def _verify_warp_artifact(url, checksum):
    return _verify_published_artifact(url, checksum, "Warp")


def _verify_published_artifact(url, checksum, label, require_https=False):
    """Hash the complete artifact while the caller's deadline is armed."""
    for user_agent in DOWNLOAD_USER_AGENTS:
        try:
            response = requests.get(
                url, headers={"User-Agent": user_agent},
                timeout=DOWNLOAD_TIMEOUT, stream=True,
            )
            try:
                if require_https and urlparse(response.url).scheme != "https":
                    raise ValueError("Eclipse mirror must use HTTPS; catalog update refused")
                content_type = response.headers.get("content-type", "").split(";")[0].strip().lower()
                if response.status_code == 200 and content_type in {
                    "application/octet-stream", "application/x-apple-diskimage",
                }:
                    length = response.headers.get("content-length")
                    if length is not None and int(length) > WARP_MAX_DOWNLOAD_BYTES:
                        raise ValueError(f"{label} artifact exceeds size limit; catalog update refused")
                    digest = hashlib.sha256()
                    size = 0
                    first_chunk = True
                    for chunk in response.iter_content(chunk_size=1024 * 1024):
                        if not chunk:
                            continue
                        if first_chunk:
                            first_chunk = False
                            if require_https and chunk[:64].lstrip().lower().startswith(HTML_PREFIXES):
                                raise ValueError("Eclipse mirror returned HTML; catalog update refused")
                        size += len(chunk)
                        if size > WARP_MAX_DOWNLOAD_BYTES:
                            raise ValueError(f"{label} artifact exceeds size limit; catalog update refused")
                        digest.update(chunk)
                    if not size or digest.hexdigest() != checksum.lower():
                        raise ValueError(f"{label} artifact checksum mismatch; catalog update refused")
                    return url
            finally:
                response.close()
        except requests.RequestException:
            continue
    # A fetch failure must leave the previous catalog entry intact.
    raise ValueError(f"{label} versioned release is unavailable; catalog update refused")


def get_eclipse_release_url(data):
    """Replace a forced primary mirror only for the exact cask artifact."""
    parsed = urlparse(data["url"])
    query = parse_qs(parsed.query, keep_blank_values=True)
    raw_version = data.get("version")
    version = raw_version.split(",") if isinstance(raw_version, str) else []
    checksum = data.get("sha256")
    file = query.get("file", [""])[0]
    match = re.fullmatch(
        r"/technology/epp/downloads/release/(\d{4}-\d{2})/R/"
        r"eclipse-[a-z]+-\1-R-macosx-cocoa-(aarch64|x86_64)\.dmg", file
    )
    if (parsed.scheme != "https" or parsed.netloc != "www.eclipse.org"
            or parsed.path != "/downloads/download.php" or parsed.fragment
            or set(query) != {"file", "mirror_id"}
            or len(query["file"]) != 1 or query["mirror_id"] != ["1"]
            or not match or len(version) != 2 or version[1] != match.group(1)
            or not isinstance(checksum, str) or not re.fullmatch(r"[a-fA-F0-9]{64}", checksum)):
        raise ValueError("Eclipse release URL or checksum is invalid; catalog update refused")
    url = "https://www.eclipse.org/downloads/download.php?" + urlencode({"file": file, "r": "1"}, safe="/")
    return _verified_release_url(
        url, checksum, "Eclipse",
        lambda target, expected: _verify_published_artifact(target, expected, "Eclipse", require_https=True),
    )


def get_published_download_url(data, cask_token):
    if cask_token == "warp":
        return get_warp_release_url(data)
    if cask_token.startswith("eclipse-") and "mirror_id" in parse_qs(urlparse(data["url"]).query, keep_blank_values=True):
        return get_eclipse_release_url(data)
    return data["url"]


def font_only_payload(raw_cask):
    """Accept declarative font-only casks; never interpret cask Ruby or zap IDs."""
    artifacts = raw_cask.get('artifacts', [])
    if not isinstance(artifacts, list) or not any(isinstance(a, dict) and 'font' in a for a in artifacts):
        return None
    if any(not isinstance(a, dict) or set(a) - {'font', 'zap', 'target'} for a in artifacts):
        return None  # Mixed app/installer recipes retain their existing path.
    checksum = raw_cask.get('sha256')
    url = raw_cask.get('url')
    parsed = urlparse(url) if isinstance(url, str) else None
    if (not isinstance(checksum, str) or not re.fullmatch(r'[0-9a-f]{64}', checksum)
            or parsed is None or parsed.scheme != 'https' or not parsed.hostname
            or parsed.username is not None or parsed.password is not None or parsed.fragment
            or any(c.isspace() or ord(c) < 32 for c in url)
            or not parsed.path.lower().endswith(('.zip', '.tar.xz', '.tar.gz', '.tgz', '.tar.bz2', '.tbz'))
            or raw_cask.get('variations') or raw_cask.get('container')
            or not isinstance(raw_cask.get('url_specs', {}), dict)
            or set(raw_cask.get('url_specs', {})) - {'verified'}):
        raise ValueError('Font cask requires a fixed checksum and plain HTTPS archive')
    version = raw_cask.get('version')
    names = raw_cask.get('name')
    if (not isinstance(version, str) or not re.fullmatch(r'[0-9A-Za-z][0-9A-Za-z.+-]{0,63}', version)
            or not isinstance(names, list) or not names or not isinstance(names[0], str)
            or not re.fullmatch(r'[a-z0-9_]{1,64}', sanitize_filename(names[0]))):
        raise ValueError('Font cask name or version is unsupported')
    files = []
    for artifact in artifacts:
        if 'font' not in artifact:
            if 'target' in artifact:
                raise ValueError('Font target requires a declared font')
            continue
        value = artifact['font']
        if not isinstance(value, list) or len(value) != 1 or not isinstance(value[0], str):
            raise ValueError('Font artifacts must declare one unmodified relative file')
        path = value[0]
        # The cask API includes its generated per-user default target. Never
        # execute/interpolate it or accept a renamed/custom target. Our PKG
        # deliberately uses the approved system-wide /Library/Fonts location.
        if 'target' in artifact and artifact['target'] != '/$HOME/Library/Fonts/' + path.rsplit('/', 1)[-1]:
            raise ValueError('Custom font targets are unsupported')
        parts = path.split('/')
        if (not 1 <= len(parts) <= 8
                or not all(re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9 ._+-]{0,127}', part) for part in parts)
                or not path.lower().endswith(('.ttf', '.otf'))):
            raise ValueError('Unsupported font payload path')
        files.append(path)
    if not 1 <= len(files) <= 256 or len({p.rsplit('/', 1)[-1].casefold() for p in files}) != len(files):
        raise ValueError('Font payload count or flattened names are ambiguous')
    return {'source_url': url, 'archive_sha256': checksum, 'files': files}


def repackaged_vendor_sha256(data, vendor_url):
    checksum = data.get("sha256")
    if (vendor_url != data.get("url") or not isinstance(checksum, str)
            or not re.fullmatch(r"[a-fA-F0-9]{64}", checksum)):
        return None

    # Collection uses Homebrew's top-level (default arm64) URL. If Homebrew
    # supplies an arm64 macOS override with a different source or digest,
    # leave the checksum unset without changing which artifact we package.
    checksum = checksum.lower()
    for platform, variation in (data.get("variations") or {}).items():
        if platform == "arm64" or (platform.startswith("arm64_") and platform != "arm64_linux"):
            declared = variation.get("sha256", checksum)
            if (variation.get("url", vendor_url) != vendor_url
                    or not isinstance(declared, str) or declared.lower() != checksum):
                return None
    return checksum


def get_homebrew_app_info(json_url, needs_packaging=False, is_pkg_in_dmg=False, is_pkg_in_pkg=False, is_pkg=False):
    cask_token = get_cask_token(json_url)
    # A cached fetch error must not turn a withdrawal into a failed update.
    if '/api/cask/' in json_url and cask_token in WITHDRAWN_CASKS:
        raise CaskUnavailableError(WITHDRAWN_CASKS[cask_token], cask_token=cask_token)
    if json_url in cask_cache:
        cached = cask_cache[json_url]
        if isinstance(cached, Exception):
            raise cached
        data = cached
    else:
        # Defensive: a URL the prefetch never saw is still fetched here.
        data = fetch_cask_data(json_url)
        cask_cache[json_url] = data

    is_formula = '/api/formula/' in json_url
    if is_formula:
        if cask_token not in FORMULA_RECIPES:
            raise ValueError(f'No packaging recipe for formula {cask_token}')
        data = {**data, 'name': [FORMULA_NAMES[cask_token]],
                'version': data.get('versions', {}).get('stable') or data['version'],
                'url': data.get('urls', {}).get('stable', {}).get('url') or data['url']}

    if not is_formula and cask_token in CASK_NAMES:
        data = {**data, 'name': [CASK_NAMES[cask_token]]}

    # A deprecated or disabled cask means the vendor discontinued the app or
    # its download can no longer be fetched reliably. Its URL will rot, so it
    # must not be offered for upload.
    if data.get("deprecated") or data.get("disabled"):
        status = "disabled" if data.get("disabled") else "deprecated"
        reason = data.get("disable_reason") or data.get("deprecation_reason") or "no reason given"
        raise CaskUnavailableError(
            f"{status} in Homebrew: {reason}",
            display_name=data["name"][0],
            cask_token=cask_token,
        )

    json_string = json.dumps(data)

    bundle_id = find_bundle_id(json_string)

    # Clean up version string by removing anything after the comma or underscore
    version = data["version"]
    if cask_token == "rstudio" and ',' in version:
        # RStudio embeds the build in both CFBundle version fields (issue #275).
        version = version.replace(',', '+', 1)
    elif cask_token == "jetbrains-toolbox" and ',' in version:
        # Toolbox reports the full build after the comma as its version (issue #341).
        version = version.split(',', 1)[1]
    elif cask_token == "warp":
        # Warp's bundle uses the build suffix as a dot segment, without "stable".
        # Preserve leading zeros and refuse unproven release forms (issue #360).
        match = re.fullmatch(r"(0\.[0-9]{4}(?:\.[0-9]{2}){4})\.stable_([0-9]+)", version)
        if not match:
            raise ValueError("Warp release version has no proven bundle mapping; catalog update refused")
        version = f"{match.group(1)}.{match.group(2)}"
    elif cask_token == "lens":
        # Lens includes its channel in both bundle version fields. Only the
        # verified arm64/latest release form has a proven bundle mapping.
        if (not re.fullmatch(r"20[0-9]{2}\.(?:0[1-9]|1[0-2])\.[0-9]{6}", version)
                or data["url"] != f"https://api.k8slens.dev/binaries/Lens-{version}-latest-arm64.dmg"):
            raise ValueError("Lens release version or URL has no proven bundle mapping; catalog update refused")
        version = f"{version}-latest"
    elif ',' in version:
        version = version.split(',')[0]
    if '_' in version:
        version = version.split('_')[0]
    if cask_token == "gifox":
        # Homebrew adds a +0 suffix that the app does not report (issue #341).
        version = version.split('+', 1)[0]

    url = get_published_download_url(data, cask_token)

    vendor_url = url

    app_info = {
        "name": data["name"][0],
        "description": data["desc"],
        "version": version,
        "url": url,
        "vendor_url": vendor_url,
        "bundleId": bundle_id,
        "homepage": data["homepage"],
        ("homebrew_formula" if is_formula else "homebrew_cask"): cask_token,
        # Direct PKG apps must never fall back to a .dmg filename: the uploader derives
        # the Intune app type from the file extension, so a PKG served from an
        # extensionless URL would be deployed as a DMG and fail to mount (Issue #107)
        "fileName": get_filename_from_url(url, app_name=data["name"][0], version=version, default_ext=".pkg" if is_pkg else ".dmg")
    }

    # Homebrew's checksum describes this exact URL, not our repackaged output.
    checksum = data.get("sha256", "")
    if (not needs_packaging and not is_pkg_in_dmg and not is_pkg_in_pkg
            and isinstance(checksum, str) and re.fullmatch(r"[a-fA-F0-9]{64}", checksum)):
        app_info["sha"] = checksum.lower()

    if (needs_packaging or is_pkg_in_dmg or is_pkg_in_pkg) and not is_formula and cask_token != "cursor":
        vendor_checksum = repackaged_vendor_sha256(data, vendor_url)
        if vendor_checksum is not None:
            app_info["vendor_sha256"] = vendor_checksum

    if needs_packaging:
        app_info["type"] = "app"
        fonts = font_only_payload(data) if not is_formula else None
        if fonts is not None:
            app_info['font_payload'] = fonts
            app_info['bundleId'] = 'com.intunebrew.' + sanitize_filename(app_info['name'])
    elif is_pkg_in_dmg:
        app_info["type"] = "pkg_in_dmg"
    elif is_pkg_in_pkg:
        app_info["type"] = "pkg_in_pkg"
    elif is_pkg:
        app_info["type"] = "pkg"

    if is_formula:
        # The package receipt belongs to IntuneBrew; the software publisher does not.
        app_info["publisher"] = FORMULA_PUBLISHERS[cask_token]

    return app_info

def sanitize_filename(name):
    sanitized = name.replace(' ', '_')
    sanitized = re.sub(r'[^\w_]', '', sanitized)
    return sanitized.lower()

def update_readme_apps(apps_list):
    readme_path = Path(__file__).parent.parent.parent / "README.md"
    logos_path = Path(__file__).parent.parent.parent / "Logos"
    if not readme_path.exists():
        print("README.md not found")
        return

    print(f"\n📋 Checking logos for all apps...")
    print(f"Looking in: {logos_path}\n")

    # Read all app JSON files to get versions
    apps_folder = Path(__file__).parent.parent.parent / "Apps"
    apps_info = []
    missing_logos = []
    
    for app_json in apps_folder.glob("*.json"):
        # Read the JSON file to get the display name
        with open(app_json, 'r') as f:
            try:
                data = json.load(f)
                if data.get('deprecated') or excluded_app(app_json.stem, data):
                    continue
                display_name = data['name']
                # Convert display name to filename format
                logo_name = sanitize_filename(display_name)
                
                # Look for matching logo file (trying both .png and .ico)
                logo_file = None
                for ext in ['.png', '.ico']:
                    # Case-insensitive search for logo files
                    potential_logos = [f for f in os.listdir(logos_path) 
                                     if f.lower() == f"{logo_name}{ext}".lower()]
                    if potential_logos:
                        logo_file = f"Logos/{potential_logos[0]}"
                        break
                
                if not logo_file:
                    missing_logos.append(display_name)

                apps_info.append({
                    'name': display_name,
                    'version': data['version'],
                    'logo': logo_file
                })
            except Exception as e:
                print(f"Error reading {app_json}: {e}")

    # Print missing logos summary
    if missing_logos:
        print("❌ Missing logos for the following apps:")
        for app in missing_logos:
            print(f"   - {app}")
        print("\nExpected logo files (case-insensitive):")
        for app in missing_logos:
            logo_name = sanitize_filename(app)
            print(f"   - {logo_name}.png or {logo_name}.ico")
        print("\n")
    else:
        print("✅ All apps have logos!\n")

    # Sort apps by name
    apps_info.sort(key=lambda x: x['name'].lower())

    # Create the new table content
    table_content = """### 📱 Supported Applications

| Application | Latest Version |
|-------------|----------------|
"""
    
    for app in apps_info:
        logo_cell = f"<img src='{app['logo']}' width='32' height='32'>" if app['logo'] else "❌"
        table_content += f"| {logo_cell} {app['name']} | {app['version']} |\n"

    # Add note about requesting new apps
    table_content += "\n> [!NOTE]\n"
    table_content += "> Missing an app? Feel free to [request additional app support]"
    table_content += "(https://github.com/ugurkocde/IntuneBrew/issues/new?labels=app-request) by creating an issue!\n"

    # Read the entire README
    with open(readme_path, 'r') as f:
        content = f.read()

    # Find the supported applications section using the correct marker
    start_marker = "### 📱 Supported Applications"
    end_marker = "## 🔧 Configuration"
    
    start_idx = content.find(start_marker)
    end_idx = content.find(end_marker)
    
    if start_idx == -1 or end_idx == -1:
        print("Couldn't find the markers in README.md")
        print(f"Start marker found: {start_idx != -1}")
        print(f"End marker found: {end_idx != -1}")
        return

    # Construct the new content
    new_content = (
        content[:start_idx] +
        table_content +
        "\n" +
        content[end_idx:]
    )

    # Write the updated content back to README.md
    with open(readme_path, 'w') as f:
        f.write(new_content)
    print("README.md has been updated with the new table format including logos")

def update_readme_with_latest_changes(apps_info):
    readme_path = Path(__file__).parent.parent.parent / "README.md"
    
    # Read current README content
    with open(readme_path, 'r') as f:
        content = f.read()

    # Prepare the updates section
    updates_section = "\n## 🔄 Latest Updates\n\n"
    updates_section += f"*Last checked: {datetime.utcnow().strftime('%Y-%m-%d %H:%M')} UTC*\n\n"

    # Get version changes
    version_changes = []
    for app in apps_info:
        try:
            with open(f"Apps/{sanitize_filename(app['name'])}.json", 'r') as f:
                current_data = json.load(f)
                if 'previous_version' in current_data and current_data['version'] != current_data['previous_version']:
                    version_changes.append({
                        'name': app['name'],
                        'old_version': current_data['previous_version'],
                        'new_version': current_data['version']
                    })
        except Exception as e:
            print(f"Error checking version history for {app['name']}: {e}")

    if version_changes:
        updates_section += "| Application | Previous Version | New Version |\n"
        updates_section += "|-------------|-----------------|-------------|\n"
        for change in version_changes:
            updates_section += f"| {change['name']} | {change['old_version']} | {change['new_version']} |\n"
    else:
        updates_section += "> All applications are up to date! 🎉\n"

    # Find where to insert the updates section (before the Features section)
    features_section = "## ✨ Features"
    
    if features_section in content:
        parts = content.split(features_section, 1)
        if len(parts) == 2:
            # Remove existing updates section if it exists
            if "## 🔄 Latest Updates" in parts[0]:
                # Find the start of the updates section
                updates_start = parts[0].find("## 🔄 Latest Updates")
                # Find the last newline before the updates section
                last_newline = parts[0].rfind("\n\n", 0, updates_start)
                if last_newline != -1:
                    # Keep everything before the updates section
                    parts[0] = parts[0][:last_newline] + "\n\n"
            
            # Construct new content with updates section in the new location
            new_content = (
                parts[0] +
                updates_section +
                features_section +
                parts[1]
            )
            
            # Write the updated content back to README.md
            with open(readme_path, 'w') as f:
                f.write(new_content)
            print(f"Updated README.md with latest changes and timestamp: {datetime.utcnow().strftime('%Y-%m-%d %H:%M')} UTC")
            return
    
    print("Could not find the Features section in README.md")

def requested_identity_tokens():
    """Read the existing manual scope before spending the inspection budget.

    GitHub supplies this event file to every step. Read only the casks input;
    it changes ordering, never eligibility, integrity checks or publish scope.
    """
    if os.environ.get('GITHUB_EVENT_NAME') != 'workflow_dispatch':
        return set()
    try:
        with open(os.environ['GITHUB_EVENT_PATH'], encoding='utf-8') as event_file:
            raw = event_file.read(1024 * 1024 + 1)
        if len(raw) > 1024 * 1024:
            raise ValueError('Event input too large')
        event = json.loads(raw)
        inputs = event.get('inputs', {})
        if inputs is None:
            inputs = {}
        value = inputs.get('casks', '')
        if value is None:
            value = ''
        if not isinstance(value, str):
            raise ValueError('Invalid casks input')
        tokens = value.split()
        if any(not re.fullmatch(r'[a-z0-9][a-z0-9+_.@-]*', token) for token in tokens):
            raise ValueError('Invalid source token')
        return set(tokens)
    except (KeyError, OSError, ValueError, AttributeError):
        # Never expose the event payload or silently lose a requested scope.
        raise RuntimeError('Could not read manual collection scope') from None


def identity_scan_order(urls, apps_folder):
    """Order manual requests and required signatures ahead of the backfill rotation.

    A failed vendor must not permanently consume the first backfill slots.
    Signals choose order only; only an inspected exact app proves identity.
    """
    prior_ids = {}
    for path in sorted(Path(apps_folder).glob('*.json')):
        try:
            entry = json.loads(path.read_text())
            if isinstance(entry.get('homebrew_cask'), str):
                prior_ids[entry['homebrew_cask']] = entry.get('bundleId')
        except (OSError, ValueError, AttributeError):
            continue

    def rank(url):
        token = get_cask_token(url)
        raw = cask_cache.get(url, {})
        primary = set()
        def visit(value):
            if isinstance(value, dict):
                for key, child in value.items():
                    if key in {'quit', 'launchctl'}:
                        values = child if isinstance(child, list) else [child]
                        primary.update(v for v in values if isinstance(v, str))
                    else:
                        visit(child)
            elif isinstance(value, list):
                for child in value:
                    visit(child)
        visit(raw.get('artifacts', []) if isinstance(raw, dict) else [])
        return (0 if primary and prior_ids.get(token) not in primary else 1, token)

    ordered = sorted(urls, key=rank)
    try:
        cursor = json.loads(Path('catalog-sync.json').read_text()).get('identityBackfill', {}).get('lastAttempted')
    except (OSError, ValueError, AttributeError):
        cursor = None
    if isinstance(cursor, str):
        index = next((i for i, url in enumerate(ordered) if get_cask_token(url) == cursor), None)
        if index is not None:
            ordered = ordered[index + 1:] + ordered[:index + 1]
    requested = requested_identity_tokens()

    def priority(url):
        token = get_cask_token(url)
        if token in requested:
            return 0
        if _is_pale_moon_bundle_id(token, prior_ids.get(token)):
            return 1
        return 2

    # Stable sorting preserves the rotated order within each group.
    return sorted(ordered, key=priority)


CHECKSUM_SWEEP_DIVISOR = 14
CHECKSUM_VERIFICATION_MAX_BYTES = 30_000_000_000
CHECKSUM_VERIFICATION_MAX_SECONDS = 25 * 60


class _ChecksumBudgetExceeded(Exception):
    pass


class ChecksumVerification:
    """Track served checksums and bound the extra download and hashing work."""

    def __init__(self):
        self.bytes_used = 0
        self.seconds_used = 0.0
        self.last_swept = None
        self.results = []
        self.pending = {}
        self.scheduled = os.environ.get("GITHUB_EVENT_NAME") == "schedule"

    def charge(self, size):
        self.bytes_used += size
        if self.bytes_used > CHECKSUM_VERIFICATION_MAX_BYTES:
            raise _ChecksumBudgetExceeded

    def download_hash(self, url):
        remaining = CHECKSUM_VERIFICATION_MAX_SECONDS - self.seconds_used
        if self.bytes_used >= CHECKSUM_VERIFICATION_MAX_BYTES or remaining <= 0:
            raise _ChecksumBudgetExceeded
        start = time.monotonic()
        try:
            with _stable_budget(remaining):
                return calculate_file_hash(url, charge=self.charge)
        except CatalogVersionHold as error:
            if error.code == "STABLE_DEADLINE_EXCEEDED":
                raise _ChecksumBudgetExceeded from None
            raise
        finally:
            self.seconds_used += time.monotonic() - start

    def record(self, token, result, sha=None):
        date = datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")
        self.results.append({"token": token, "sha": sha, "date": date, "result": result})

    def verify(self, token, app_info, observed_sha):
        try:
            served_sha = observed_sha or self.download_hash(app_info["url"])
        except _ChecksumBudgetExceeded:
            self.record(token, "SERVED_CHECKSUM_DEFERRED")
            raise CatalogVersionHold("SERVED_CHECKSUM_DEFERRED") from None
        except Exception:
            served_sha = None

        if not served_sha:
            reason = "SERVED_CHECKSUM_UNAVAILABLE"
        elif served_sha != app_info["sha"]:
            reason = "SERVED_CHECKSUM_MISMATCH"
        else:
            self.record(token, "VERIFIED", served_sha)
            return
        self.record(token, reason, served_sha)
        raise CatalogVersionHold(reason)

    def verify_or_stage(self, file_path, app_info, prior, declared_sha, observed_sha):
        """Return whether this direct entry must wait for the nightly sweep."""
        if (not app_info.get("homebrew_cask") or not isinstance(declared_sha, str)
                or not re.fullmatch(r"[a-fA-F0-9]{64}", declared_sha)
                or app_info.get("sha") != declared_sha.lower()):
            return False
        token = app_info["homebrew_cask"]
        if (prior is None
                or prior.get("type") in {"app", "pkg_in_dmg", "pkg_in_pkg"}
                or any(prior.get(key) != app_info[key] for key in ("sha", "version", "url"))):
            self.verify(token, app_info, observed_sha)
        elif self.scheduled:
            self.pending[token] = (file_path, app_info, observed_sha)
            return True
        return False

    def finish_sweep(self, apps_info):
        if not self.pending:
            return

        try:
            cursor = json.loads(Path("catalog-sync.json").read_text())["checksumVerification"]["lastSwept"]
        except (OSError, ValueError, KeyError, TypeError):
            cursor = None
        ordered = sorted(self.pending)
        start = bisect_right(ordered, cursor) if isinstance(cursor, str) else 0
        rotated = ordered[start:] + ordered[:start]
        held = set()
        deferred = False
        for token in rotated[:math.ceil(len(ordered) / CHECKSUM_SWEEP_DIVISOR)]:
            if deferred:
                self.record(token, "SERVED_CHECKSUM_DEFERRED")
                held.add(token)
                continue
            _, app_info, observed_sha = self.pending[token]
            try:
                self.verify(token, app_info, observed_sha)
            except CatalogVersionHold as error:
                held.add(token)
                if error.code == "SERVED_CHECKSUM_DEFERRED":
                    deferred = True
                    continue
                collection_failures.append({"cask": token, "stage": "collection", "reason": error.code})
                print(f"Error processing {token}: {error}")
            # A completed failure still advances the cursor so an unavailable
            # vendor cannot stall rotation for the rest of the catalog.
            self.last_swept = token

        for token, (file_path, app_info, _) in self.pending.items():
            if token in held:
                continue
            try:
                with open(file_path, "w") as f:
                    json.dump(app_info, f, indent=2)
                apps_info.append(app_info)
                print(f"Saved app information for {app_info['name']} to {file_path}")
            except Exception as error:
                collection_failures.append({"cask": token, "stage": "collection"})
                print(f"Error processing {token}: {error}")

    def report(self):
        return {
            "lastSwept": self.last_swept,
            "results": self.results,
            "verifiedCount": sum(row["result"] == "VERIFIED" for row in self.results),
            "deferredCount": sum(row["result"] == "SERVED_CHECKSUM_DEFERRED" for row in self.results),
            "bytesUsed": self.bytes_used,
            "secondsUsed": round(self.seconds_used, 3),
        }


def _source_checksum_evidence(app_info, raw_cask):
    """The Warp and Eclipse URL rewrites already hash their selected artifact."""
    token = app_info.get("homebrew_cask", "")
    if (raw_cask and app_info["url"] != raw_cask.get("url")
            and (token == "warp" or token.startswith("eclipse-"))):
        return app_info.get("sha")
    return None


def main():
    global identity_budget, identity_last_attempted
    identity_budget = IdentityBudget()
    checksum_verification = ChecksumVerification()
    identity_last_attempted = None
    identity_evidence.clear()
    filename_collisions.clear()
    collection_failures.clear()
    version_evidence.clear()
    apps_folder = "Apps"
    os.makedirs(apps_folder, exist_ok=True)
    print(f"\n📁 Apps folder absolute path: {os.path.abspath(apps_folder)}")
    print(f"📁 Apps folder exists: {os.path.exists(apps_folder)}")
    print(f"📁 Apps folder is writable: {os.access(apps_folder, os.W_OK)}\n")
    
    supported_apps = []
    apps_info = []

    # Filter both cask and formula URLs before prefetch and all processing loops.
    for urls in (app_urls, homebrew_cask_urls, pkg_in_pkg_urls, pkg_urls, pkg_in_dmg_urls):
        urls[:] = [url for url in urls if not is_excluded(get_cask_token(url))]

    # Shell scrapers can overwrite both the app record and the supported index.
    active_scrapers = []
    for source in custom_scrapers:
        if isinstance(source, str):
            token = Path(source).stem
            if token in WITHDRAWN_CASKS:
                continue
        elif isinstance(source, DirectVendorDmgApp):
            token = source.slug
            if is_excluded(source.name):
                continue
        else:
            token = get_cask_token(GOOGLE_CHROME_CASK_URL)
        if not is_excluded(token):
            active_scrapers.append(source)

    prefetch_cask_data(
        app_urls + homebrew_cask_urls + pkg_in_pkg_urls + pkg_urls + pkg_in_dmg_urls
    )

    # Process apps that need special packaging
    for url in app_urls:
        try:
            print(f"\nProcessing special app URL: {url}")
            app_info = get_homebrew_app_info(url, needs_packaging=True)
            display_name = app_info['name']
            print(f"Got app info for: {display_name}")
            supported_apps.append(display_name)
            file_name = f"{sanitize_filename(display_name)}.json"
            print(f"🔍 Sanitized filename: {file_name}")
            file_path = os.path.join(apps_folder, file_name)
            print(f"📝 Attempting to write to: {os.path.abspath(file_path)}")

            if not claim_app_file(file_path, source_token(app_info)):
                continue

            # For existing files, update version, url, and recalculate SHA if version changed
            if os.path.exists(file_path):
                print(f"Found existing file for {display_name}")
                with open(file_path, "r") as f:
                    existing_data = json.load(f)
                    # Store the new version and check if it changed
                    new_version = app_info["version"]
                    version_changed = existing_data.get("version") != new_version

                    # Capture the previous version before overwriting it, otherwise
                    # previous_version always equals version (noted in Issue #116)
                    existing_data["previous_version"] = existing_data.get("version", "")

                    # The cask is healthy again, so drop any stale deprecation flag
                    existing_data.pop("deprecated", None)
                    existing_data.pop("deprecation_reason", None)

                    # Always update version and url
                    existing_data["version"] = new_version
                    existing_data["url"] = app_info["url"]
                    source_key = 'homebrew_formula' if app_info.get('homebrew_formula') else 'homebrew_cask'
                    existing_data[source_key] = app_info[source_key]
                    if source_key == 'homebrew_formula':
                        existing_data.pop('homebrew_cask', None)
                    
                    # For repackaged apps (type "app", "pkg_in_dmg", or "pkg_in_pkg"),
                    # preserve the fileName field from the existing JSON file
                    if "type" in existing_data and existing_data["type"] in ["app", "pkg_in_dmg", "pkg_in_pkg"]:
                        # Keep existing fileName for repackaged apps
                        if "fileName" in existing_data:
                            app_info["fileName"] = existing_data["fileName"]
                    else:
                        # For non-repackaged apps, update fileName to match the URL
                        existing_data["fileName"] = get_filename_from_url(app_info["url"], app_name=display_name, version=new_version)

                    # Ownership: the list an app is processed from owns its type and
                    # vendor_url, otherwise a stale value survives every run forever.
                    # These assignments must stay below the fileName block, which
                    # branches on the previous type and would change fileName handling
                    # if it saw the refreshed value.
                    previous_font_entry = "font_payload" in existing_data
                    existing_data.pop("bundleIdEvidence", None)
                    existing_data["type"] = "app"
                    existing_data["vendor_url"] = app_info["vendor_url"]
                    existing_data.pop("vendor_sha256", None)
                    if "vendor_sha256" in app_info:
                        existing_data["vendor_sha256"] = app_info["vendor_sha256"]
                    if 'font_payload' in app_info:
                        existing_data['font_payload'] = app_info['font_payload']
                        existing_data['bundleId'] = app_info['bundleId']
                    else:
                        existing_data.pop('font_payload', None)
                        if previous_font_entry:
                            for field in ('bundleId', 'packageIdentifier'):
                                if existing_data.get(field) == 'com.intunebrew.' + sanitize_filename(display_name):
                                    existing_data.pop(field, None)

                    # Packaging calculates the SHA of the final PKG. Hashing the
                    # vendor archive here downloads it twice and temporarily pairs
                    # an archive hash with a PKG filename.

                    # Update app_info with all existing data
                    app_info = existing_data

            with open(file_path, "w") as f:
                json.dump(app_info, f, indent=2)
                print(f"Successfully wrote {file_path} with type 'app' flag")

            apps_info.append(app_info)
            print(f"Saved app information for {display_name} to {file_path}")
        except CaskUnavailableError as e:
            mark_app_deprecated(apps_folder, e.display_name, e.reason, e.cask_token)
        except Exception as e:
            collection_failures.append({"cask": get_cask_token(url), "stage": "collection"})
            print(f"Error processing special app {url}: {str(e)}")
            print(f"Full error details: ", e)

    # Process regular Homebrew cask URLs
    for url in identity_scan_order(homebrew_cask_urls, apps_folder):
        try:
            app_info = get_homebrew_app_info(url)
            cask_token = get_cask_token(url)
            raw_cask = cask_cache.get(url)
            if raw_cask and is_pkg_only_dmg(raw_cask):
                raise CatalogVersionHold("PKG_ONLY_DMG")
            declared_sha = raw_cask.get("sha256") if raw_cask is not None else None
            if (isinstance(declared_sha, str)
                    and (cask_token, declared_sha.lower()) in PINNED_CASK_CHECKSUM_MISMATCHES):
                raise CatalogVersionHold("CASK_CHECKSUM_PINNED_MISMATCH")

            display_name = app_info['name']
            supported_apps.append(display_name)
            # Keep Spotify's rollback baseline and output key together across display-name changes.
            file_name = "spotify.json" if cask_token == "spotify" else f"{sanitize_filename(display_name)}.json"
            file_path = os.path.join(apps_folder, file_name)

            if not claim_app_file(file_path, app_info.get("homebrew_cask")):
                continue

            # For existing files, preserve existing data and update necessary fields
            previous_version = None
            existing_data = None
            if os.path.exists(file_path):
                with open(file_path, "r") as f:
                    existing_data = json.load(f)
                    # Store the new version, url, sha and previous_version
                    new_version = app_info["version"]
                    new_url = app_info["url"]
                    new_sha = app_info.get("sha")
                    previous_version = existing_data.get("version")
                    
                    # Preserve all existing data except version, url, sha, and previous_version.
                    # type, homebrew_cask and vendor_url are owned by the list being
                    # processed: these casks are vendor-served DMGs, so the fresh app_info
                    # carries no type key at all and a stale repackaging type is dropped.
                    for key in existing_data:
                        if (key in {'bundleId', 'packageIdentifier'} and 'font_payload' in existing_data
                                and existing_data[key] == 'com.intunebrew.' + sanitize_filename(display_name)):
                            continue  # A font receipt is not a vendor app bundle ID.
                        if key not in ["version", "url", "sha", "previous_version", "deprecated", "deprecation_reason",
                                       "type", "homebrew_cask", "vendor_url", "vendor_sha256",
                                       "font_payload", "bundleIdEvidence"]:
                            app_info[key] = existing_data[key]
                    
                    # Update version, url, sha and previous_version
                    app_info["version"] = new_version
                    app_info["url"] = new_url
                    
                    # Handle fileName field
                    if display_name.lower().replace(" ", "_") in preserve_filename_apps:
                        # For apps in the exclusion list, preserve the existing fileName
                        print(f"⚠️ Preserving custom fileName for {display_name}")
                    else:
                        # For all other apps, update fileName to match the URL
                        app_info["fileName"] = get_filename_from_url(new_url, app_name=display_name, version=new_version)
                    if new_sha:
                        app_info["sha"] = new_sha
                    app_info["previous_version"] = previous_version

            # PopSQL closed its S3 bucket (403). Remove this block as soon as
            # Homebrew has a stable URL. Never publish the moving redirect.
            if cask_token == "popsql":
                version = app_info["version"]
                closed = f"https://popsql-releases.s3.amazonaws.com/mac/PopSQL-{version}-arm64.dmg"
                parsed = urlparse(app_info["url"])
                if app_info["url"] != closed:
                    print("::warning::PopSQL Homebrew URL changed. Verify it and remove the PopSQL workaround.")
                    if parsed.scheme != "https" or parsed.query or parsed.fragment or parsed.username:
                        raise CatalogVersionHold("POPSQL_UNSTABLE_URL")
                if not app_info.get("sha"):
                    raise CatalogVersionHold("POPSQL_CHECKSUM_REQUIRED")
                if app_info["url"] == closed or parsed.hostname == "get.popsql.com":
                    # Cache reuse checks version and source URL, not the vendor digest.
                    prior = existing_data or {}
                    if (prior.get("type") == "app" and prior.get("version") == version
                            and prior.get("vendor_sha256") != app_info["sha"]):
                        raise CatalogVersionHold("POPSQL_SAME_VERSION_CHECKSUM_CHANGED")
                    vendor = "https://get.popsql.com/download/dmg_arm64"
                    app_info.update(type="app", url=vendor, vendor_url=vendor,
                                    vendor_sha256=app_info.pop("sha"))
                    Path(file_path).write_text(json.dumps(app_info, indent=2))
                    apps_info.append(app_info)
                    continue
            # End PopSQL workaround.

            source_url = app_info["url"]
            observed_sha = _source_checksum_evidence(app_info, raw_cask)
            discovery = observe_bundle_identity(app_info, existing_data, raw_cask, cask_token)
            if discovery is None:
                observation = reconcile_vendor_dmg(app_info, existing_data, raw_cask, cask_token)
            else:
                observation = reconcile_vendor_dmg(app_info, existing_data, raw_cask, cask_token,
                                                   observation=discovery)
            if isinstance(observation, (BundleObservation, InspectionRefusal)):
                observed_sha = observation.artifact_sha256 or observed_sha

            # The inspector supplies the digest of the mounted bytes. Legacy
            # paths still hash mutable/no_check artifacts fresh, as before.
            if "sha" not in app_info:
                print(f"🔍 Calculating SHA256 hash for {display_name}...")
                file_hash = calculate_file_hash(app_info["url"])
                if file_hash:
                    app_info["sha"] = file_hash
                    print(f"✅ SHA256 hash calculated: {file_hash}")
                else:
                    raise RuntimeError(f"Could not verify download hash for {display_name}")

            # A no_check legacy refresh still hashes today's bytes. Reused
            # identity proof only covers the old catalog pin; never carry it
            # onto a changed digest or describe those bytes as identity-verified.
            proof = app_info.get('bundleIdEvidence')
            if proof and proof['artifactSha256'] != app_info.get('sha'):
                app_info.pop('bundleIdEvidence')
                token = get_cask_token(url)
                identity_evidence[:] = [row for row in identity_evidence if row['cask'] != token]
                _identity_record(token, 'DEFERRED', 'CATALOG_HASH_CHANGED_AFTER_REUSE')

            # Signed vendor recovery can change the URL and replace Homebrew's pin.
            if app_info["url"] == source_url and checksum_verification.verify_or_stage(
                    file_path, app_info, existing_data, declared_sha, observed_sha):
                continue

            with open(file_path, "w") as f:
                json.dump(app_info, f, indent=2)

            apps_info.append(app_info)
            print(f"Saved app information for {display_name} to {file_path}")
        except CaskUnavailableError as e:
            mark_app_deprecated(apps_folder, e.display_name, e.reason, e.cask_token)
        except Exception as e:
            failure = {"cask": get_cask_token(url), "stage": "collection"}
            if isinstance(e, CatalogVersionHold):
                failure["reason"] = e.code
                token = get_cask_token(url)
                identity_evidence[:] = [row for row in identity_evidence if row["cask"] != token]
                _identity_record(token, "REFUSED", e.code)
            collection_failures.append(failure)
            print(f"Error processing {url}: {str(e)}")

    # Process pkg_in_pkg apps
    for url in pkg_in_pkg_urls:
        try:
            print(f"\nProcessing PKG in PKG app URL: {url}")
            app_info = get_homebrew_app_info(url, is_pkg_in_pkg=True)
            display_name = app_info['name']
            supported_apps.append(display_name)
            # The later direct PKG list owns shared casks. Preserve its
            # published baseline for comparison and for a possible hold.
            if url in pkg_urls:
                continue
            file_name = f"{sanitize_filename(display_name)}.json"
            file_path = os.path.join(apps_folder, file_name)

            if not claim_app_file(file_path, app_info.get("homebrew_cask")):
                continue

            # For existing files, only update version, url and previous_version
            if os.path.exists(file_path):
                with open(file_path, "r") as f:
                    existing_data = json.load(f)
                    # Store the new version, url and previous_version
                    new_version = app_info["version"]
                    new_url = app_info["url"]
                    previous_version = existing_data.get("version")
                    
                    # Preserve all existing data except version, url and previous_version.
                    # type, homebrew_cask and vendor_url are owned by the list being
                    # processed, so the fresh "pkg_in_pkg" values win over whatever is on disk.
                    for key in existing_data:
                        if (key in {'bundleId', 'packageIdentifier'} and 'font_payload' in existing_data
                                and existing_data[key] == 'com.intunebrew.' + sanitize_filename(display_name)):
                            continue
                        if key not in ["version", "url", "previous_version", "deprecated", "deprecation_reason",
                                       "type", "homebrew_cask", "vendor_url", "vendor_sha256",
                                       "font_payload", "bundleIdEvidence"]:
                            app_info[key] = existing_data[key]
                    
                    # Update version, url and previous_version
                    app_info["version"] = new_version
                    app_info["url"] = new_url
                    
                    # Handle fileName field
                    if display_name.lower().replace(" ", "_") in preserve_filename_apps:
                        # For apps in the exclusion list, preserve the existing fileName
                        print(f"⚠️ Preserving custom fileName for {display_name}")
                    else:
                        # For all other apps, update fileName to match the URL
                        app_info["fileName"] = get_filename_from_url(new_url, app_name=display_name, version=new_version)
                    # Ensure fileName is preserved
                    app_info["previous_version"] = previous_version

            with open(file_path, "w") as f:
                json.dump(app_info, f, indent=2)

            apps_info.append(app_info)
            print(f"Saved app information for {display_name} to {file_path}")
        except CaskUnavailableError as e:
            mark_app_deprecated(apps_folder, e.display_name, e.reason, e.cask_token)
        except Exception as e:
            collection_failures.append({"cask": get_cask_token(url), "stage": "collection"})
            print(f"Error processing PKG in PKG app {url}: {str(e)}")

    # Process direct pkg apps
    for url in pkg_urls:
        try:
            print(f"\nProcessing direct PKG app URL: {url}")
            app_info = get_homebrew_app_info(url, is_pkg=True)
            display_name = app_info['name']
            supported_apps.append(display_name)
            file_name = f"{sanitize_filename(display_name)}.json"
            file_path = os.path.join(apps_folder, file_name)

            if not claim_app_file(file_path, app_info.get("homebrew_cask")):
                continue

            raw_cask = cask_cache.get(url)
            declared_sha = raw_cask.get("sha256") if raw_cask is not None else None
            if (isinstance(declared_sha, str)
                    and (get_cask_token(url), declared_sha.lower()) in PINNED_CASK_CHECKSUM_MISMATCHES):
                raise CatalogVersionHold("CASK_CHECKSUM_PINNED_MISMATCH")

            # Mutable/no_check downloads still need a hash on every run.
            needs_hash = "sha" not in app_info

            if needs_hash:
                print(f"🔍 Calculating SHA256 hash for {display_name}...")
                file_hash = calculate_file_hash(app_info["url"])
                if file_hash:
                    app_info["sha"] = file_hash
                    print(f"✅ SHA256 hash calculated: {file_hash}")
                else:
                    raise RuntimeError(f"Could not verify download hash for {display_name}")

            # For existing files, preserve existing data and update necessary fields
            existing_data = None
            if os.path.exists(file_path):
                with open(file_path, "r") as f:
                    existing_data = json.load(f)
                    # Store the new version, url, sha and previous_version
                    new_version = app_info["version"]
                    new_url = app_info["url"]
                    new_sha = app_info.get("sha")
                    previous_version = existing_data.get("version")
                    
                    # Preserve all existing data except version, url, sha and previous_version.
                    # type, homebrew_cask and vendor_url are owned by the list being
                    # processed, so the fresh "pkg" values win over whatever is on disk.
                    for key in existing_data:
                        if (key in {'bundleId', 'packageIdentifier'} and 'font_payload' in existing_data
                                and existing_data[key] == 'com.intunebrew.' + sanitize_filename(display_name)):
                            continue
                        if key not in ["version", "url", "sha", "previous_version", "deprecated", "deprecation_reason",
                                       "type", "homebrew_cask", "vendor_url", "vendor_sha256",
                                       "font_payload", "bundleIdEvidence"]:
                            app_info[key] = existing_data[key]
                    
                    # Update version, url, sha and previous_version
                    app_info["version"] = new_version
                    app_info["url"] = new_url
                    if new_sha:
                        app_info["sha"] = new_sha
                    
                    # Handle fileName field
                    if display_name.lower().replace(" ", "_") in preserve_filename_apps:
                        # For apps in the exclusion list, preserve the existing fileName
                        print(f"⚠️ Preserving custom fileName for {display_name}")
                    else:
                        # For all other apps, update fileName to match the URL. Direct PKG
                        # apps default to .pkg so extensionless URLs are not mislabeled as
                        # DMG, which broke Cloudflare WARP deployments (Issue #107)
                        app_info["fileName"] = get_filename_from_url(new_url, app_name=display_name, version=new_version, default_ext=".pkg")
                    app_info["previous_version"] = previous_version

            if not needs_hash and checksum_verification.verify_or_stage(
                    file_path, app_info, existing_data, declared_sha,
                    _source_checksum_evidence(app_info, raw_cask)):
                continue

            with open(file_path, "w") as f:
                json.dump(app_info, f, indent=2)

            apps_info.append(app_info)
            print(f"Saved app information for {display_name} to {file_path}")
        except CaskUnavailableError as e:
            mark_app_deprecated(apps_folder, e.display_name, e.reason, e.cask_token)
        except Exception as e:
            failure = {"cask": get_cask_token(url), "stage": "collection"}
            if isinstance(e, CatalogVersionHold):
                failure["reason"] = e.code
            collection_failures.append(failure)
            print(f"Error processing direct PKG app {url}: {str(e)}")

    checksum_verification.finish_sweep(apps_info)

    # Process pkg_in_dmg apps
    for url in pkg_in_dmg_urls:
        try:
            print(f"\nProcessing PKG in DMG app URL: {url}")
            app_info = get_homebrew_app_info(url, is_pkg_in_dmg=True)
            display_name = app_info['name']
            supported_apps.append(display_name)
            file_name = f"{sanitize_filename(display_name)}.json"
            file_path = os.path.join(apps_folder, file_name)

            if not claim_app_file(file_path, app_info.get("homebrew_cask")):
                continue

            # For existing files, only update version, url and previous_version
            if os.path.exists(file_path):
                with open(file_path, "r") as f:
                    existing_data = json.load(f)
                    # Store the new version, url and previous_version
                    new_version = app_info["version"]
                    new_url = app_info["url"]
                    previous_version = existing_data.get("version")
                    
                    # Preserve all existing data except version, url and previous_version.
                    # type, homebrew_cask and vendor_url are owned by the list being
                    # processed, so the fresh "pkg_in_dmg" values win over whatever is on disk.
                    for key in existing_data:
                        if (key in {'bundleId', 'packageIdentifier'} and 'font_payload' in existing_data
                                and existing_data[key] == 'com.intunebrew.' + sanitize_filename(display_name)):
                            continue
                        if key not in ["version", "url", "previous_version", "deprecated", "deprecation_reason",
                                       "type", "homebrew_cask", "vendor_url", "vendor_sha256",
                                       "font_payload", "bundleIdEvidence"]:
                            app_info[key] = existing_data[key]
                    
                    # Update version, url and previous_version
                    app_info["version"] = new_version
                    app_info["url"] = new_url
                    
                    # Handle fileName field
                    if display_name.lower().replace(" ", "_") in preserve_filename_apps:
                        # For apps in the exclusion list, preserve the existing fileName
                        print(f"⚠️ Preserving custom fileName for {display_name}")
                    else:
                        # For all other apps, update fileName to match the URL
                        app_info["fileName"] = get_filename_from_url(new_url, app_name=display_name, version=new_version)
                    app_info["previous_version"] = previous_version

            with open(file_path, "w") as f:
                json.dump(app_info, f, indent=2)

            apps_info.append(app_info)
            print(f"Saved app information for {display_name} to {file_path}")
        except CaskUnavailableError as e:
            mark_app_deprecated(apps_folder, e.display_name, e.reason, e.cask_token)
        except Exception as e:
            collection_failures.append({"cask": get_cask_token(url), "stage": "collection"})
            print(f"Error processing PKG in DMG app {url}: {str(e)}")

    for scraper in active_scrapers:
        if scraper is collect_google_chrome:
            try:
                app_data = collect_google_chrome(apps_folder=apps_folder)
                supported_apps.append(app_data["name"])
                print(f"Saved Google Chrome enterprise package ({app_data['version']})")
            except Exception as e:
                collection_failures.append({"file": "google_chrome.json", "stage": "direct_vendor_pkg"})
                print(f"Error collecting Google Chrome enterprise package: {e}")
            continue
        if isinstance(scraper, DirectVendorDmgApp):
            try:
                app_data = collect_direct_vendor_dmg(scraper, apps_folder=apps_folder)
                supported_apps.append(app_data["name"])
                apps_info.append(app_data)
                print(f"Saved direct vendor DMG app {app_data['name']} ({app_data['version']})")
            except Exception as e:
                collection_failures.append({"file": f"{scraper.slug}.json", "stage": "direct_vendor_dmg"})
                print(f"Error collecting direct vendor DMG {scraper.slug}: {str(e)}")
            continue
        try:
            subprocess.run([scraper], check=True)
            # Get the app name from the JSON file created by the scraper
            json_file = os.path.join(apps_folder, os.path.basename(scraper).replace('.sh', '.json'))
            if os.path.exists(json_file):
                with open(json_file, 'r') as f:
                    app_data = json.load(f)
                    supported_apps.append(app_data['name'])
        except Exception as e:
            collection_failures.append({"file": os.path.basename(scraper).replace(".sh", ".json"), "stage": "scraper"})
            print(f"Error running scraper {scraper}: {str(e)}")

    # After custom scrapers run, calculate hashes for direct downloads
    print("\n📊 Checking custom scraper outputs for missing hashes...")
    for scraper in active_scrapers:
        if not isinstance(scraper, str):
            continue
        json_file = os.path.join(apps_folder, os.path.basename(scraper).replace('.sh', '.json'))
        if os.path.exists(json_file):
            with open(json_file, 'r') as f:
                app_data = json.load(f)
            
            # Check if it's a direct download (DMG/PKG) without a hash
            if ('url' in app_data and 
                'sha' not in app_data and 
                (app_data['url'].endswith('.dmg') or app_data['url'].endswith('.pkg'))):
                
                print(f"🔍 Calculating SHA256 hash for {app_data['name']}...")
                file_hash = calculate_file_hash(app_data['url'])
                if file_hash:
                    app_data['sha'] = file_hash
                    # Write back the updated JSON
                    with open(json_file, 'w') as f:
                        json.dump(app_data, f, indent=2)
                    print(f"✅ SHA256 hash added for {app_data['name']}: {file_hash}")
                else:
                    collection_failures.append({"file": os.path.basename(json_file), "stage": "download verification"})
                    print(f"⚠️ Could not calculate SHA256 hash for {app_data['name']}")

    # Update the README with both the apps table and latest changes
    update_readme_apps(supported_apps)
    update_readme_with_latest_changes(apps_info)

    # Standalone collection is strict; the workflow can isolate failures only
    # because its publication step restores all affected catalog entries.
    collisions = report_filename_collisions()
    report_path = os.environ.get("CATALOG_COLLECTION_REPORT")
    if report_path:
        Path(report_path).write_text(json.dumps({
            "failures": collection_failures,
            "collisions": filename_collisions,
            "versionEvidence": version_evidence,
            "identityEvidence": identity_evidence,
            "identityBackfill": {"lastAttempted": identity_last_attempted},
            "checksumVerification": checksum_verification.report(),
            "identityCounts": {status: sum(row["status"] == status for row in identity_evidence)
                               for status in ("VERIFIED_MATCH", "CORRECTED", "REFUSED", "DEFERRED", "UNVERIFIED")},
        }, indent=2) + "\n")
    if collisions and os.environ.get("CATALOG_ALLOW_PARTIAL") != "1":
        sys.exit(1)

if __name__ == "__main__":
    main()
