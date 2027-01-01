"""Exercise the direct-cask checksum gate with synthetic installers."""
import contextlib
import hashlib
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from test_bundle_id_discovery import fixture
from test_collect_app_info import CountingSession, cask_response, download_response, run_collector
from test_collect_app_info import collect_app_info as c

import publish_catalog


PAYLOAD = b"synthetic installer"
SHA = hashlib.sha256(PAYLOAD).hexdigest()
OTHER_SHA = "b" * 64
REAL_HASH = c.calculate_file_hash


class ServedChecksumTests(unittest.TestCase):
    def setUp(self):
        stack = contextlib.ExitStack()
        self.addCleanup(stack.close)
        self.root = stack.enter_context(tempfile.TemporaryDirectory())
        stack.enter_context(contextlib.chdir(self.root))
        stack.enter_context(patch.dict(os.environ, {"CATALOG_COLLECTION_REPORT": "collection-report.json",
                                                    "GITHUB_STEP_SUMMARY": ""}))
        Path("Apps").mkdir()

    @staticmethod
    def cask(token):
        data = fixture(token, token, SHA)
        data["artifacts"].append({"quit": "org.example." + token})
        return data

    def write_prior(self, data, **changes):
        path = Path("Apps", c.sanitize_filename(data["name"][0]) + ".json")
        prior = dict(name=data["name"][0], version=data["version"], url=data["url"],
                     sha=data["sha256"], homebrew_cask=data["token"],
                     bundleId="org.example." + data["token"])
        prior.update(changes)
        path.write_text(json.dumps(prior) + "\n")
        return path

    @contextlib.contextmanager
    def collector(self, casks, *, event="push", pkgs=(), app=(), pkg_in_dmg=(), pkg_in_pkg=()):
        lists = [[f"https://formulae.brew.sh/api/cask/{data['token']}.json" for data in group]
                 for group in (casks, pkgs, app, pkg_in_dmg, pkg_in_pkg)]
        session = CountingSession({
            url: cask_response(data)
            for urls, group in zip(lists, (casks, pkgs, app, pkg_in_dmg, pkg_in_pkg))
            for url, data in zip(urls, group)
        })
        with run_collector(self.root, lists[0], session=session, app_urls=lists[2]), \
                patch.dict(os.environ, {"GITHUB_EVENT_NAME": event}), \
                patch.object(c, "requested_identity_tokens", return_value=set()), \
                patch.object(c.shutil, "which", return_value=None), \
                patch.object(c, "pkg_urls", lists[1]), \
                patch.object(c, "pkg_in_dmg_urls", lists[3]), \
                patch.object(c, "pkg_in_pkg_urls", lists[4]):
            c.calculate_file_hash.return_value = SHA
            yield c.calculate_file_hash

    def report(self):
        return json.loads(Path("collection-report.json").read_text())

    def test_archive_casks_are_repackaged_as_apps(self):
        cases = (
            ("loom", "Loom", "zip", "com.loom.desktop.native"),
            ("appflowy", "AppFlowy", "zip", "com.appflowy.appflowy.flutter"),
            ("wondershare-edrawmax", "EdrawMax", "zip", "com.edrawsoft.edrawmax"),
            ("fing", "Fing Desktop", "zip", "com.fing.app"),
            ("hiddenbar", "Hidden Bar", "zip", "com.dwarvesv.minimalbar"),
            ("mos", "Mos", "zip", "com.caldis.Mos"),
            ("neo-network-utility", "Neo Network Utility", "dmg.zip", "com.devon-technologies.network-utility"),
            ("one-switch", "One Switch", "zip", "studio.fireball.OneSwitch"),
            ("popchar", "PopChar X", "zip", "com.macility.popchar3"),
            ("vox", "VOX", "zip", "com.coppertino.Vox"),
            ("vscodium", "VSCodium", "zip", "com.vscodium"),
            ("jamie", "Jamie", "app.tar.gz", "com.jamie.app"),
        )
        for token, name, suffix, bundle_id in cases:
            with self.subTest(token=token):
                url = f"https://formulae.brew.sh/api/cask/{token}.json"
                self.assertEqual(c.app_urls.count(url), 1)
                for sources in (c.homebrew_cask_urls, c.pkg_urls, c.pkg_in_dmg_urls, c.pkg_in_pkg_urls):
                    self.assertNotIn(url, sources)

                data = fixture(token, name, SHA)
                filename = f"{token}-{data['version']}.{suffix}"
                data["url"] = f"https://example.test/{filename}"
                path = self.write_prior(data, fileName=filename, bundleId=bundle_id)
                with self.collector([], app=[data]) as download:
                    c.main()
                    download.assert_not_called()
                updated = json.loads(path.read_text())
                self.assertEqual(updated["type"], "app")
                self.assertEqual(updated["bundleId"], bundle_id)

    def test_pkg_only_dmg_sources(self):
        for token in ("acronis-true-image", "dingtalk", "karabiner-elements",
                      "loupedeck", "sf-symbols", "sonobus", "splashtop-business", "syncovery", "zwift"):
            url = f"https://formulae.brew.sh/api/cask/{token}.json"
            self.assertEqual(c.pkg_in_dmg_urls.count(url), 1)
            for sources in (c.homebrew_cask_urls, c.app_urls, c.pkg_urls, c.pkg_in_pkg_urls):
                self.assertNotIn(url, sources)
        regular = set(map(c.get_cask_token, c.homebrew_cask_urls))
        self.assertIn("veracrypt", regular)
        self.assertNotIn("https://formulae.brew.sh/api/cask/veracrypt.json", c.pkg_in_dmg_urls)

    def test_withdrawn_casks_stay_out_of_publication(self):
        expected = set("""
            adguard adlock adobe-digital-editions adobe-dng-converter android-studio ccleaner chronosync dorico
            garmin-express google-earth-pro gpg-suite insta360-studio macfuse
            omnissa-horizon-client oracle-jdk orka packages santa simplysign
            synology-drive teamviewer-host tenable-nessus-agent veracrypt virtualbox zulu
        """.split())
        self.assertEqual(len(expected), 25)
        additions = set("""
            4k-slideshow-maker 4k-stogram 4k-video-downloader 4k-video-to-mp3 abbyy-finereader-pdf
            ableton-live-lite ableton-live-suite adobe-creative-cloud amazon-music android-file-transfer
            android-ndk axure-rp backblaze binary-ninja-free bitrix24 boom-3d box-tools brave-browser
            calmly-writer capcut cardpresso claude-code cloudcompare cncnet datagraph defold disk-drill dosbox eclipse-dsl
            eclipse-installer eclipse-jee eclipse-modeling eclipse-php eudic expressvpn filemaker-pro
            firefox@developer-edition floorp fontlab free-download-manager google-ads-editor google-web-designer
            guilded hma-vpn hopper-disassembler hoppscotch instantview jellyfin keybase kicad kobo kodi lark
            maccleaner-pro meld mucommander oka-unarchiver opal-composer openshot-video-editor openwebstart
            orcaslicer prusaslicer qlvideo qobuz raspberry-pi-imager reaper resilio-sync rhino roboform
            royal-tsx screaming-frog-seo-spider shureplus-motiv sigmaos sketchup soapui sonos soundanchor
            starface steam stoplight-studio teamviewer-quicksupport trae ungoogled-chromium waterfox wechat
            xmind
        """.split())
        self.assertEqual(len(additions), 86)
        self.assertTrue(expected.isdisjoint(additions))
        expected.update(additions)
        expected.update("""
            appcleaner appgate-sdp-client clickshare crossover devtoys elan etrecheckpro istat-menus
            jump-desktop mailmate oversight paintbrush parallels-client philips-hue-sync plex plex-htpc
            plistedit-pro private-internet-access sublime-merge sublime-text syncmate tabula
            chrome-remote-desktop-host github google-drive logitech-g-hub malwarebytes mimecast
            mitmproxy plex-media-server positron stellarium twingate
            vpn-tracker-365 wezterm
        """.split())
        self.assertEqual(set(c.WITHDRAWN_CASKS), expected)

        def withdrawn(urls):
            return [self.cask(c.get_cask_token(url)) for url in urls if c.get_cask_token(url) in expected]

        regular = withdrawn(c.homebrew_cask_urls)
        dmg = withdrawn(c.pkg_in_dmg_urls)
        pkg = withdrawn(c.pkg_in_pkg_urls)
        direct = withdrawn(c.pkg_urls)
        archives = withdrawn(c.app_urls)
        sources = regular + dmg + pkg + direct + archives
        self.assertCountEqual([data["token"] for data in sources],
                              expected - {"rhino", "cncnet", "qlvideo", "starface"})
        paths = {data["token"]: self.write_prior(data) for data in sources}
        self.write_prior(self.cask("healthy"))
        for _ in range(2):
            with self.collector(regular, pkgs=direct, app=archives, pkg_in_dmg=dmg, pkg_in_pkg=pkg) as download:
                c.main()
                download.assert_not_called()
            self.assertEqual(self.report()["failures"], [])
            for token, path in paths.items():
                data = json.loads(path.read_text())
                self.assertTrue(data["deprecated"], token)
                self.assertEqual(data["deprecation_reason"], c.WITHDRAWN_CASKS[token])
            publish_catalog.publish()
            self.assertEqual(list(json.loads(Path("supported_apps.json").read_text())), ["healthy"])

    def test_measured_withdrawals_survive_scheduled_collection(self):
        root = Path(__file__).resolve().parents[1]
        reasons = {}
        for key in """
            4k_slideshow_maker 4k_stogram 4k_video_downloader 4k_video_to_mp3 abbyy_finereader_pdf
            ableton_live_lite ableton_live_suite android_file_transfer axure_rp binary_ninja bitrix24 boom_3d
            brave capcut datagraph defold disk_drill dosbox eclipse_installer eudic filemaker_pro floorp_browser
            fontlab free_download_manager google_ads_editor google_web_designer guilded hopper_disassembler
            hoppscotch keybase kodi lark meld_for_macos mozilla_firefox_developer_edition mucommander
            opal_composer prusaslicer qobuz raspberry_pi_imager reaper resilio_sync rhinoceros roboform
            royal_tsx screaming_frog_seo_spider shureplus_motiv sigmaos siliconmotion_instantview sonos_s2
            stoplight_studio teamviewer_quicksupport trae ungoogled_chromium waterfox wechat_for_mac xmind
        """.split():
            reasons[key] = c.WRONG_APP_VERSION
        for key in """
            android_ndk calmly_writer cloudcompare cncnet_classic_command__conquer
            eclipse_ide_for_java_and_dsl_developers eclipse_ide_for_java_ee_developers
            eclipse_ide_for_php_developers eclipse_modeling_tools jellyfin kicad kobo nektony_maccleaner_pro
            oka_unarchiver openshot_video_editor orca_slicer quicklook_video sketchup soundanchor starface
        """.split():
            reasons[key] = c.WRONG_BUNDLE_ID
        for key in """
            adobe_creative_cloud amazon_music backblaze box_tools hma_vpn openwebstart smartbear_soapui
        """.split():
            reasons[key] = c.INSTALLER_ONLY
        for key in """
            claude_code steam
        """.split():
            reasons[key] = c.NOT_DISK_IMAGE
        reasons["cardpresso"] = "The vendor ZIP does not match the Homebrew checksum. The app has no version for Intune to compare."
        reasons["expressvpn"] = "The published file is an installer app that must run with administrator rights."
        self.assertEqual(len(reasons), 86)
        tokens = set()
        for key, reason in reasons.items():
            path = Path("Apps", key + ".json")
            path.write_bytes((root / path).read_bytes())
            data = json.loads(path.read_text())
            self.assertTrue(data["deprecated"], key)
            self.assertEqual(data["deprecation_reason"], reason, key)
            token = data.get("homebrew_cask") or data["custom_source"]
            self.assertEqual(c.WITHDRAWN_CASKS[token], reason, key)
            tokens.add(token)
            if token not in {"rhino", "cncnet", "qlvideo", "starface"}:
                # The first collection must withdraw an active or previously held record.
                del data["deprecated"], data["deprecation_reason"]
                path.write_text(json.dumps(data, indent=2))
        self.assertEqual(len(tokens), 86)
        self.assertTrue({"rhino", "cncnet", "qlvideo", "starface"} <= tokens)
        regular = [self.cask(c.get_cask_token(url)) for url in c.homebrew_cask_urls
                   if c.get_cask_token(url) in tokens]
        self.assertEqual(len(regular), 81)
        direct = [self.cask(c.get_cask_token(url)) for url in c.pkg_urls
                  if c.get_cask_token(url) in tokens]
        self.assertEqual([data["token"] for data in direct], ["expressvpn"])
        starface = ".github/scripts/scrapers/starface.sh"
        self.assertIn(starface, c.custom_scrapers)
        self.write_prior(self.cask("healthy"))
        for _ in range(2):
            with (self.collector(regular, pkgs=direct, event="schedule") as download,
                  patch.object(c, "custom_scrapers", [starface]),
                  patch.object(c.subprocess, "run") as run):
                c.main()
                run.assert_not_called()
                download.assert_not_called()
            self.assertEqual(self.report()["failures"], [])
            state, _ = publish_catalog.publish()
            self.assertEqual(state["failedApps"], [])
            self.assertCountEqual([row["app"] for row in state["withdrawnApps"]], reasons.keys())
            self.assertEqual(list(json.loads(Path("supported_apps.json").read_text())), ["healthy"])
            for key in reasons:
                path = Path("Apps", key + ".json")
                self.assertEqual(path.read_bytes(), (root / path).read_bytes(), key)

    def test_reenabled_pkg_only_dmg_is_held(self):
        data = self.cask("chronosync")
        data["artifacts"] = [{"pkg": ["Setup.pkg"]}]
        path = self.write_prior(data, deprecated=True, deprecation_reason=c.WITHDRAWN_CASKS["chronosync"])
        before = path.read_bytes()
        with patch.dict(c.WITHDRAWN_CASKS), self.collector([data]) as download:
            del c.WITHDRAWN_CASKS["chronosync"]
            c.main()
            download.assert_not_called()
        self.assertEqual(self.report()["failures"], [
            {"cask": "chronosync", "stage": "collection", "reason": "PKG_ONLY_DMG"}])
        self.assertEqual(path.read_bytes(), before)

    def test_pkg_only_dmg_hold_precedes_download_and_write(self):
        data = self.cask("future")
        data["url"] = "https://example.test/Setup.DMG?download=1"
        data["artifacts"] = [{"pkg": ["Setup.pkg"]}]
        path = Path("Apps/future.json")
        for existing in (False, True):
            with self.subTest(existing=existing):
                before = self.write_prior(data, version="1.0").read_bytes() if existing else None
                with self.collector([data]) as download:
                    c.main()
                    download.assert_not_called()
                self.assertEqual(self.report()["failures"], [
                    {"cask": "future", "stage": "collection", "reason": "PKG_ONLY_DMG"}])
                self.assertEqual(path.read_bytes() if path.exists() else None, before)

    def test_regular_casks_outside_pkg_only_dmg_hold(self):
        pkg = {"pkg": ["Setup.pkg"]}
        app = {"app": ["Example.app"]}
        for token, artifacts in (
            ("ordinary", [app]), ("mixed", [app, pkg]), ("suite", [{"suite": ["Suite"]}, pkg]),
            ("direct", [pkg]), ("nested", [pkg]),
            ("installer", [{"installer": [{"manual": "Setup.app"}]}]),
        ):
            with self.subTest(token=token):
                data = self.cask(token)
                data["artifacts"] = artifacts
                if token == "direct":
                    data["url"] = "https://example.test/Setup.pkg?file=Setup.dmg"
                if token == "nested":
                    data["container"] = {"nested": "Inner.dmg"}
                path = self.write_prior(data, version="1.0")
                with self.collector([data]):
                    c.main()
                self.assertEqual(self.report()["failures"], [])
                self.assertEqual(json.loads(path.read_text())["version"], data["version"])

    def test_wireshark_is_only_a_regular_cask(self):
        url = "https://formulae.brew.sh/api/cask/wireshark-app.json"
        self.assertEqual(c.homebrew_cask_urls.count(url), 1)
        for sources in (c.app_urls, c.pkg_urls, c.pkg_in_dmg_urls, c.pkg_in_pkg_urls):
            self.assertNotIn(url, sources)

    def test_existing_pkg_in_dmg_becomes_regular_dmg_during_collection(self):
        data = fixture("wireshark-app", "Wireshark", SHA)
        data["artifacts"].insert(0, {"pkg": ["Install ChmodBPF.pkg"]})
        path = self.write_prior(data, type="pkg_in_dmg", vendor_url=data["url"],
                                url="https://example.test/wireshark.pkg", sha=OTHER_SHA,
                                fileName="wireshark.pkg")
        with self.collector([data]):
            c.main()
        self.assertEqual(self.report()["failures"], [])
        entry = json.loads(path.read_text())
        self.assertNotIn("type", entry)
        self.assertEqual(entry["url"], data["url"])
        self.assertEqual(entry["sha"], SHA)
        self.assertTrue(entry["fileName"].endswith(".dmg"))

    def test_existing_dmg_becomes_pkg_in_dmg_during_collection(self):
        data = self.cask("sf-symbols")
        data["name"] = ["SF Symbols"]
        data["artifacts"] = [{"pkg": ["SFSymbols.pkg"]}]
        path = self.write_prior(data)
        with self.collector([], pkg_in_dmg=[data]):
            c.main()
        self.assertEqual(self.report()["failures"], [])
        entry = json.loads(path.read_text())
        self.assertEqual(entry["type"], "pkg_in_dmg")
        self.assertEqual(entry["vendor_url"], data["url"])

    def test_new_and_changed_entries_match_or_keep_original_bytes(self):
        for kind in ("dmg", "pkg"):
            data = self.cask("direct")
            data["url"] = "https://example.test/installer." + kind
            sources = {"casks": [data]} if kind == "dmg" else {"casks": [], "pkgs": [data]}
            path = Path("Apps/direct.json")
            for changes in (None, {"sha": OTHER_SHA}, {"version": "0.9"}, {"url": "https://example.test/old"}):
                for match in (True, False):
                    with self.subTest(kind=kind, changes=changes, match=match):
                        path.unlink(missing_ok=True)
                        before = self.write_prior(data, **changes).read_bytes() if changes else None

                        def served(url, *, charge):
                            self.assertEqual(path.read_bytes() if path.exists() else None, before)
                            charge(12)
                            return SHA if match else OTHER_SHA

                        with self.collector(**sources) as download:
                            download.side_effect = served
                            c.main()
                            download.assert_called_once()
                        report = self.report()
                        self.assertEqual(report["checksumVerification"]["bytesUsed"], 12)
                        if match:
                            entry = json.loads(path.read_text())
                            self.assertEqual([entry[k] for k in ("sha", "version", "url")],
                                             [SHA, data["version"], data["url"]])
                            self.assertEqual(report["failures"], [])
                            self.assertEqual(report["checksumVerification"]["verifiedCount"], 1)
                        else:
                            self.assertEqual(path.read_bytes() if path.exists() else None, before)
                            self.assertEqual(report["failures"][0]["reason"], "SERVED_CHECKSUM_MISMATCH")

    def test_unchanged_entry_has_no_extra_download_on_push_or_dispatch(self):
        data = self.cask("unchanged")
        self.write_prior(data)
        for event in ("push", "workflow_dispatch"):
            with self.subTest(event=event), self.collector([data], event=event) as download:
                c.main()
                download.assert_not_called()
            self.assertEqual(self.report()["checksumVerification"]["results"], [])

    def test_reconciled_version_format_skips_checksum_download_on_push(self):
        data = self.cask("formatted-version")
        data["version"] = "1.0,42"
        path = self.write_prior(data, version="1.0 (42)")

        with self.collector([data], event="push") as download, \
                patch.object(c.shutil, "which", return_value="/usr/bin/hdiutil"):
            c.main()
            download.assert_not_called()

        self.assertEqual(json.loads(path.read_text())["version"], "1.0 (42)")
        report = self.report()
        self.assertEqual(report["failures"], [])
        self.assertEqual(report["checksumVerification"]["results"], [])

    def test_publish_drops_verification_for_a_changed_checksum(self):
        current = self.cask("current")
        changed = self.cask("changed")
        self.write_prior(current)
        self.write_prior(changed, sha=OTHER_SHA)
        previous_record = {"sha": SHA, "date": "2026-01-01T00:00:00Z"}
        Path("catalog-sync.json").write_text(json.dumps({"checksumVerification": {
            "verified": {current["token"]: previous_record, changed["token"]: previous_record}
        }}))

        state, _ = publish_catalog.publish()

        self.assertEqual(state["checksumVerification"]["verified"], {current["token"]: previous_record})

    def test_nightly_wraps_persists_and_resumes_across_dmg_and_pkg_lists(self):
        casks = [self.cask(f"item-{i:02}") for i in range(15)]
        for data in casks:
            self.write_prior(data)
        Path("catalog-sync.json").write_text(json.dumps({"checksumVerification": {
            "lastSwept": "item-13", "verified": {"removed": {"sha": SHA, "date": "2026-01-01T00:00:00Z"}}
        }}))
        for expected in ([14, 0], [1, 2]):
            with self.collector(casks[::2][::-1], pkgs=casks[1::2], event="schedule") as download:
                c.main()
                self.assertEqual([call.args[0] for call in download.call_args_list],
                                 [casks[i]["url"] for i in expected])
            report = self.report()["checksumVerification"]
            self.assertEqual([row["token"] for row in report["results"]],
                             [casks[i]["token"] for i in expected])
            state, _ = publish_catalog.publish()
            progress = state["checksumVerification"]
            self.assertEqual(progress["lastSwept"], casks[expected[-1]]["token"])
            self.assertEqual(progress["verifiedCount"], 2)
            self.assertNotIn("removed", progress["verified"])
            for row in report["results"]:
                self.assertTrue(row["date"].endswith("Z"))
                self.assertEqual(progress["verified"][row["token"]], {"sha": SHA, "date": row["date"]})

        Path("collection-report.json").unlink()
        state, _ = publish_catalog.publish()
        self.assertEqual(state["checksumVerification"], progress)
        self.assertEqual(len(progress["verified"]), 4)

    def test_nightly_mismatch_and_unavailable_download_keep_original_bytes(self):
        casks = [self.cask(f"item-{i:02}") for i in range(15)]
        paths = [self.write_prior(data) for data in casks]
        before = [path.read_bytes() for path in paths[:2]]
        with self.collector(casks, event="schedule") as download:
            download.side_effect = [OTHER_SHA, OSError("fixture")]
            c.main()
            self.assertEqual(download.call_count, 2)
        report = self.report()
        self.assertEqual([row["reason"] for row in report["failures"]],
                         ["SERVED_CHECKSUM_MISMATCH", "SERVED_CHECKSUM_UNAVAILABLE"])
        self.assertEqual(report["checksumVerification"]["lastSwept"], "item-01")
        self.assertEqual([path.read_bytes() for path in paths[:2]], before)

    def test_budget_prioritizes_required_checks_and_leaves_sweep_cursor_at_last_completion(self):
        unchanged = [self.cask(f"item-{i:02}") for i in range(15)]
        for data in unchanged:
            self.write_prior(data)
        new, changed = self.cask("first-new"), self.cask("second-changed")
        changed_path = self.write_prior(changed, version="1.0")
        before = changed_path.read_bytes()
        sweep_path = Path("Apps/item01.json")
        sweep_before = sweep_path.read_bytes()

        def hash_installer(url, *, charge):
            charge(4)
            return SHA

        with self.collector(unchanged, pkgs=[new, changed], event="schedule") as download, \
                patch.object(c, "CHECKSUM_VERIFICATION_MAX_BYTES", 5):
            download.side_effect = hash_installer
            c.main()
            self.assertEqual([call.args[0] for call in download.call_args_list], [new["url"], changed["url"]])
        report = self.report()
        self.assertEqual(changed_path.read_bytes(), before)
        self.assertEqual(sweep_path.read_bytes(), sweep_before)
        self.assertEqual(report["failures"][0]["reason"], "SERVED_CHECKSUM_DEFERRED")
        progress = report["checksumVerification"]
        self.assertEqual((progress["verifiedCount"], progress["deferredCount"], progress["lastSwept"]),
                         (1, 3, None))

        with self.collector(unchanged, event="schedule") as download, \
                patch.object(c, "CHECKSUM_VERIFICATION_MAX_BYTES", 5):
            download.side_effect = hash_installer
            c.main()
        progress = self.report()["checksumVerification"]
        self.assertEqual((progress["verifiedCount"], progress["deferredCount"], progress["lastSwept"]),
                         (1, 1, "item-00"))
        self.assertEqual(sweep_path.read_bytes(), sweep_before)

    def test_identity_inspection_digest_is_reused(self):
        data = fixture("discover", "Discover", SHA)
        observation = c.BundleObservation(SHA, "org.example.discover", data["version"], "7")
        with self.collector([data]) as download, \
                patch.object(c.shutil, "which", return_value="/usr/bin/hdiutil"), \
                patch.object(c, "inspect_dmg_artifact", return_value=observation) as inspect:
            c.main()
            inspect.assert_called_once()
            download.assert_not_called()
        self.assertEqual(json.loads(Path("Apps/discover.json").read_text())["sha"], SHA)
        self.assertEqual(self.report()["checksumVerification"]["verifiedCount"], 1)

    def test_repackaged_entries_skip_homebrew_checksum_verification(self):
        for kind in ("app", "pkg_in_dmg", "pkg_in_pkg"):
            data = self.cask(kind)
            self.write_prior(data, type=kind, sha=OTHER_SHA, version="0.9")
            with self.subTest(kind=kind), self.collector([], **{kind: [data]}) as download:
                c.main()
                download.assert_not_called()
            entry = json.loads(Path(f"Apps/{kind}.json").read_text())
            self.assertEqual((entry["type"], entry["sha"]), (kind, OTHER_SHA))
            self.assertEqual(self.report()["checksumVerification"]["results"], [])

    def test_direct_pkg_also_listed_for_repackaging_is_held_before_either_write(self):
        data = self.cask("shared")
        path = self.write_prior(data, type="pkg", version="1.0")
        before = path.read_bytes()
        with self.collector([], pkgs=[data], pkg_in_pkg=[data]) as download:
            download.return_value = OTHER_SHA
            c.main()
            download.assert_called_once()
        self.assertEqual(self.report()["failures"][0]["reason"], "SERVED_CHECKSUM_MISMATCH")
        self.assertEqual(path.read_bytes(), before)

    def test_pinned_pairs_are_held_before_checksum_download(self):
        for token, sha in sorted(c.PINNED_CASK_CHECKSUM_MISMATCHES):
            data = self.cask(token)
            data["sha256"] = sha
            prior = self.write_prior(data, sha=OTHER_SHA)
            before = prior.read_bytes()
            with self.subTest(token=token), self.collector([data], event="schedule") as download:
                c.main()
                download.assert_not_called()
            self.assertEqual(prior.read_bytes(), before)
            self.assertEqual(self.report()["failures"][0]["reason"], "CASK_CHECKSUM_PINNED_MISMATCH")

    def test_streaming_budget_charges_received_bytes_and_aborts_agent_retries(self):
        data = self.cask("installer")
        data["url"] = "https://example.test/installer.pkg"
        reply = download_response(PAYLOAD)
        with self.collector([], pkgs=[data]), patch.object(c, "calculate_file_hash", REAL_HASH), \
                patch.object(c.requests, "get", return_value=reply) as get, \
                patch.object(c, "CHECKSUM_VERIFICATION_MAX_BYTES", 5):
            c.main()
            get.assert_called_once()
            reply.close.assert_called_once()
        report = self.report()
        self.assertEqual(report["failures"][0]["reason"], "SERVED_CHECKSUM_DEFERRED")
        self.assertEqual(report["checksumVerification"]["bytesUsed"], len(PAYLOAD))
        self.assertFalse(Path("Apps/installer.json").exists())

    def test_alarm_expires_blocking_download_and_restores_the_timer(self):
        data = self.cask("slow")
        with self.collector([], pkgs=[data]) as download, \
                patch.object(c, "CHECKSUM_VERIFICATION_MAX_SECONDS", 0.02):
            download.side_effect = lambda *args, **kwargs: c.time.sleep(60)
            c.main()
        self.assertEqual(c.signal.getitimer(c.signal.ITIMER_REAL), (0.0, 0.0))
        report = self.report()
        self.assertEqual(report["failures"][0]["reason"], "SERVED_CHECKSUM_DEFERRED")
        self.assertGreater(report["checksumVerification"]["secondsUsed"], 0)
