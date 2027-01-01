import contextlib
import hashlib
import importlib.util
import io
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / '.github/scripts'))
SPEC = importlib.util.spec_from_file_location(
    "collect_app_info",
    ROOT / ".github/scripts/collect_app_info.py",
)
collect_app_info = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(collect_app_info)


def cask_response(payload=None, status_code=200):
    """Build a fake requests response for one cask JSON fetch."""
    response = Mock(status_code=status_code)
    if status_code >= 400:
        response.raise_for_status.side_effect = collect_app_info.requests.HTTPError(
            response=response
        )
    else:
        response.raise_for_status.return_value = None
        response.json.return_value = payload
    return response


class CountingSession:
    """Stands in for the module-level session and records every URL it is asked for."""

    def __init__(self, responses):
        self.responses = responses
        self.requested = []

    def get(self, url, **kwargs):
        self.requested.append(url)
        return self.responses[url]


class CollectAppInfoTests(unittest.TestCase):
    def test_azure_formula_maps_to_dependency_complete_app_source(self):
        url = 'https://formulae.brew.sh/api/formula/azure-cli.json'
        collect_app_info.cask_cache[url] = {
            'name': 'azure-cli', 'versions': {'stable': '2.90.0'},
            'urls': {'stable': {'url': 'https://github.com/Azure/azure-cli/archive/refs/tags/azure-cli-2.90.0.tar.gz'}},
            'homepage': 'https://learn.microsoft.com/cli/azure/', 'desc': 'Azure CLI',
        }
        data = collect_app_info.get_homebrew_app_info(url, needs_packaging=True)
        self.assertEqual(data['homebrew_formula'], 'azure-cli')
        self.assertNotIn('homebrew_cask', data)
        self.assertEqual(data['name'], 'Azure CLI')
        self.assertEqual(data['version'], '2.90.0')
        self.assertEqual(data['type'], 'app')
        self.assertEqual(data['publisher'], 'Microsoft')

    def test_git_gui_formula_retains_its_source_name_and_publisher(self):
        url = 'https://formulae.brew.sh/api/formula/git-gui.json'
        collect_app_info.cask_cache[url] = {
            'name': 'git-gui', 'versions': {'stable': '2.56.0'},
            'urls': {'stable': {'url': 'https://mirrors.edge.kernel.org/pub/software/scm/git/git-2.56.0.tar.xz'}},
            'homepage': 'https://git-scm.com', 'desc': 'Tcl/Tk UI for Git',
        }
        data = collect_app_info.get_homebrew_app_info(url, needs_packaging=True)
        self.assertEqual(data['homebrew_formula'], 'git-gui')
        self.assertNotIn('homebrew_cask', data)
        self.assertEqual(data['name'], 'Git GUI')
        self.assertEqual(data['publisher'], 'Git project')
        self.assertEqual(data['version'], '2.56.0')
        self.assertEqual(data['type'], 'app')

    def setUp(self):
        collect_app_info.cask_cache.clear()

    def tearDown(self):
        collect_app_info.cask_cache.clear()

    def test_homebrew_404_is_reported_as_removed_cask(self):
        response = Mock(status_code=404)
        response.raise_for_status.side_effect = collect_app_info.requests.HTTPError(response=response)

        with patch.object(collect_app_info, "cask_session", Mock(get=Mock(return_value=response))):
            with self.assertRaises(collect_app_info.CaskUnavailableError) as context:
                collect_app_info.get_homebrew_app_info(
                    "https://formulae.brew.sh/api/cask/removed-app.json"
                )

        self.assertEqual(context.exception.cask_token, "removed-app")
        self.assertIsNone(context.exception.display_name)
        self.assertEqual(context.exception.reason, "cask removed from Homebrew")

    def test_non_404_homebrew_error_is_not_treated_as_deprecation(self):
        response = Mock(status_code=503)
        response.raise_for_status.side_effect = collect_app_info.requests.HTTPError(response=response)

        with patch.object(collect_app_info, "cask_session", Mock(get=Mock(return_value=response))):
            with self.assertRaises(collect_app_info.requests.HTTPError):
                collect_app_info.get_homebrew_app_info(
                    "https://formulae.brew.sh/api/cask/temporarily-unavailable.json"
                )

    def test_disabled_cask_preserves_display_name_and_token(self):
        response = Mock(status_code=200)
        response.raise_for_status.return_value = None
        response.json.return_value = {
            "name": ["Example App"],
            "deprecated": False,
            "disabled": True,
            "disable_reason": "discontinued",
        }

        with patch.object(collect_app_info, "cask_session", Mock(get=Mock(return_value=response))):
            with self.assertRaises(collect_app_info.CaskUnavailableError) as context:
                collect_app_info.get_homebrew_app_info(
                    "https://formulae.brew.sh/api/cask/example-app.json"
                )

        self.assertEqual(context.exception.display_name, "Example App")
        self.assertEqual(context.exception.cask_token, "example-app")
        self.assertEqual(
            context.exception.reason,
            "disabled in Homebrew: discontinued",
        )

    def test_removed_cask_marks_matching_app_deprecated(self):
        with tempfile.TemporaryDirectory() as directory:
            app_path = Path(directory) / "vmware_fusion.json"
            app_path.write_text(
                json.dumps({"name": "VMware Fusion", "version": "13.6.3"}),
                encoding="utf-8",
            )

            changed = collect_app_info.mark_app_deprecated(
                directory,
                display_name=None,
                reason="cask removed from Homebrew",
                cask_token="vmware-fusion",
            )

            self.assertTrue(changed)
            app_data = json.loads(app_path.read_text(encoding="utf-8"))
            self.assertTrue(app_data["deprecated"])
            self.assertEqual(
                app_data["deprecation_reason"],
                "cask removed from Homebrew",
            )
            self.assertEqual(app_data["homebrew_cask"], "vmware-fusion")

    def test_stored_cask_provenance_resolves_nonstandard_filename(self):
        with tempfile.TemporaryDirectory() as directory:
            app_path = Path(directory) / "custom_filename.json"
            app_path.write_text(
                json.dumps(
                    {
                        "name": "Different Display Name",
                        "homebrew_cask": "source-token",
                    }
                ),
                encoding="utf-8",
            )

            resolved = collect_app_info.find_app_file(
                directory,
                cask_token="source-token",
            )

            self.assertEqual(resolved, str(app_path))


CASK_INFO = {
    "https://formulae.brew.sh/api/cask/tailscale.json": {
        "name": "Tailscale",
        "description": "Mesh VPN",
        "version": "1.80.0",
        "url": "https://example.com/tailscale-1.80.0.dmg",
        "vendor_url": "https://example.com/tailscale-1.80.0.dmg",
        "bundleId": "io.tailscale.ipn.macos",
        "homepage": "https://tailscale.com/",
        "homebrew_cask": "tailscale",
        "fileName": "tailscale-1.80.0.dmg",
    },
    "https://formulae.brew.sh/api/cask/tailscale-app.json": {
        "name": "Tailscale",
        "description": "Mesh VPN",
        "version": "1.82.0",
        "url": "https://example.com/tailscale-app-1.82.0.dmg",
        "vendor_url": "https://example.com/tailscale-app-1.82.0.dmg",
        "bundleId": "io.tailscale.ipn.macsys",
        "homepage": "https://tailscale.com/",
        "homebrew_cask": "tailscale-app",
        "fileName": "tailscale-app-1.82.0.dmg",
    },
}


def fake_get_homebrew_app_info(json_url, **kwargs):
    return dict(CASK_INFO[json_url])


@contextlib.contextmanager
def run_collector(work_dir, cask_urls, session=None, app_urls=None):
    """Run main() against a scratch Apps folder with no network and no README writes.

    Without a session the prefetch is stubbed out and app info comes from CASK_INFO.
    With one, the real prefetch and the real get_homebrew_app_info run against it.
    """
    previous_dir = os.getcwd()
    os.chdir(work_dir)
    output = io.StringIO()
    try:
        with contextlib.ExitStack() as stack:
            stack.enter_context(patch.object(collect_app_info, "app_urls", app_urls or []))
            stack.enter_context(patch.object(collect_app_info, "homebrew_cask_urls", cask_urls))
            stack.enter_context(patch.object(collect_app_info, "pkg_in_pkg_urls", []))
            stack.enter_context(patch.object(collect_app_info, "pkg_urls", []))
            stack.enter_context(patch.object(collect_app_info, "pkg_in_dmg_urls", []))
            stack.enter_context(patch.object(collect_app_info, "custom_scrapers", []))
            stack.enter_context(patch.dict(collect_app_info.cask_cache, {}, clear=True))
            if session is None:
                stack.enter_context(patch.object(collect_app_info, "prefetch_cask_data", Mock()))
                stack.enter_context(
                    patch.object(
                        collect_app_info, "get_homebrew_app_info", fake_get_homebrew_app_info
                    )
                )
            else:
                stack.enter_context(patch.object(collect_app_info, "cask_session", session))
            stack.enter_context(
                patch.object(collect_app_info, "calculate_file_hash", Mock(return_value="0" * 64))
            )
            stack.enter_context(
                patch.object(collect_app_info, "read_dmg_bundle_version", Mock(return_value=None))
            )
            stack.enter_context(
                patch.object(collect_app_info, "inspect_dmg_artifact", Mock(
                    return_value=collect_app_info.InspectionRefusal("DOWNLOAD_FAILED", False)))
            )
            stack.enter_context(patch.object(collect_app_info, "update_readme_apps", Mock()))
            stack.enter_context(
                patch.object(collect_app_info, "update_readme_with_latest_changes", Mock())
            )
            stack.enter_context(contextlib.redirect_stdout(output))
            yield output
    finally:
        os.chdir(previous_dir)


class PopSQLTests(unittest.TestCase):
    source = "https://formulae.brew.sh/api/cask/popsql.json"
    closed = "https://popsql-releases.s3.amazonaws.com/mac/PopSQL-{}-arm64.dmg"
    vendor = "https://get.popsql.com/download/dmg_arm64"
    digest = hashlib.sha256(b"release").hexdigest()

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.path = self.root / "Apps/popsql.json"
        self.path.parent.mkdir()
        self.path.write_text(json.dumps(dict(name="PopSQL", homebrew_cask="popsql",
            version="1.0.135", bundleId="org.electron.popsql", sha=self.digest,
            url=self.closed.format("1.0.135"), fileName="PopSQL-1.0.135-arm64.dmg")))

    def collect(self, version="1.0.135", url=None, sha=None):
        token = collect_app_info.get_cask_token(self.source)
        data = dict(name=["PopSQL" if token == "popsql" else "Other"], token=token, desc="SQL editor", homepage="https://popsql.com/",
                    version=version, url=url or self.closed.format(version), sha256=sha or self.digest)
        session = CountingSession({self.source: cask_response(data)})
        with run_collector(self.root, [self.source], session) as output:
            collect_app_info.calculate_file_hash.return_value = self.digest
            collect_app_info.main()
        self.log = output.getvalue()
        return json.loads(self.path.read_text())

    def test_nightly_reuses_only_published_version_and_source(self):
        self.check_nightly_package(url=None)

    def test_vendor_host_warns_and_reuses_only_the_published_version(self):
        self.check_nightly_package(url=self.vendor)
        self.assertIn("::warning::PopSQL Homebrew URL changed", self.log)

    def test_vendor_paths_use_the_canonical_arm64_source(self):
        for url in (self.vendor + "/", "https://get.popsql.com/download/dmg"):
            with self.subTest(url=url):
                staged = self.collect(url=url)
                self.assertIn("::warning::PopSQL Homebrew URL changed", self.log)
                self.assertEqual((staged["type"], staged["url"], staged["vendor_sha256"]),
                                 ("app", self.vendor, self.digest))

    def test_vendor_without_checksum_holds(self):
        original = self.path.read_bytes()
        self.collect(url=self.vendor, sha="no_check")
        self.assertIn("::warning::PopSQL Homebrew URL changed", self.log)
        self.assertIn("POPSQL_CHECKSUM_REQUIRED", self.log)
        self.assertEqual(self.path.read_bytes(), original)

    def check_nightly_package(self, url):
        from publish_app_package import publish
        from reuse_cached_package import published_package_url
        from publish_catalog import valid_package
        self.assertIn(self.source, collect_app_info.homebrew_cask_urls)
        staged = self.collect(url=url)
        self.assertEqual(staged["type"], "app")
        self.assertEqual(staged["url"], self.vendor)
        self.assertEqual(staged["vendor_sha256"], self.digest)
        self.assertNotIn("sha", staged)
        self.assertFalse(valid_package(staged))
        package = self.root / "popsql_1.0.135.pkg"
        package.write_bytes(b"fixture package")
        def package_command(command, **kwargs):
            if command[:2] == ["pkgutil", "--expand-full"]:
                import plistlib
                contents = Path(command[-1]) / "Payload/Applications/PopSQL.app/Contents"
                contents.mkdir(parents=True)
                (contents / "Info.plist").write_bytes(plistlib.dumps({
                    "CFBundleIdentifier": "org.electron.popsql",
                    "CFBundleShortVersionString": "1.0.135",
                }))
            else:
                self.assertEqual(command[:4], ["az", "storage", "blob", "upload"])
            return Mock(returncode=0)
        with patch("publish_app_package.subprocess.run", side_effect=package_command):
            publish(package, self.path, None)
        published = json.loads(self.path.read_text())
        self.assertTrue(valid_package(published))
        self.assertEqual(published["vendor_url"], self.vendor)
        self.assertEqual(published["sha"], hashlib.sha256(package.read_bytes()).hexdigest())
        self.assertEqual(self.collect(url=url, sha="a" * 64), published)
        self.assertIn("POPSQL_SAME_VERSION_CHECKSUM_CHANGED", self.log)
        refreshed = self.collect(url=url)
        self.assertEqual(published_package_url(refreshed, published, "popsql"), published["url"])
        updated = self.collect("1.0.136", url=url, sha="b" * 64)
        self.assertEqual((updated["version"], updated["url"], updated["vendor_sha256"]),
                         ("1.0.136", self.vendor, "b" * 64))
        self.assertIsNone(published_package_url(updated, published, "popsql"))

    def test_changed_homebrew_url_warns_and_returns_to_direct_download(self):
        url = "https://example.org/PopSQL-1.0.136-arm64.dmg"
        result = self.collect("1.0.136", url)
        self.assertIn("::warning::PopSQL Homebrew URL changed", self.log)
        self.assertEqual((result["url"], result["sha"], result["version"]), (url, self.digest, "1.0.136"))
        self.assertNotIn("type", result)
        self.assertNotIn("vendor_sha256", result)

    def test_missing_pin_and_signed_source_hold_without_disclosure(self):
        original = self.path.read_bytes()
        self.collect(sha="no_check")
        self.assertEqual(self.path.read_bytes(), original)
        self.collect(url="https://example.org/app.dmg?signature=temporary-fixture")
        self.assertEqual(self.path.read_bytes(), original)
        self.assertNotIn("temporary-fixture", self.log)
        for path in self.root.rglob("*.json"):
            self.assertNotIn("temporary-fixture", path.read_text())

    def test_other_token_keeps_its_url(self):
        self.source = self.source.replace("popsql.json", "other.json")
        self.path = self.path.with_name("other.json")
        result = self.collect()
        self.assertEqual(result["url"], self.closed.format("1.0.135"))
        self.assertNotIn("type", result)

    def test_moving_download_mismatch_restores_previous_entry(self):
        import publish_catalog
        original = self.path.read_bytes()
        staged = self.collect()
        script = self.root / ".github/scripts/download_vendor.sh"
        script.parent.mkdir(parents=True)
        script.write_bytes((ROOT / ".github/scripts/download_vendor.sh").read_bytes())
        curl = self.root / "curl"
        curl.write_text("""#!/bin/bash
while [ "$1" != "-o" ]; do shift; done
printf newer > "$2"
""")
        curl.chmod(0o755)
        result = subprocess.run(["bash", str(script), staged["url"], "installer"], cwd=self.root,
                                env=dict(os.environ, PATH=f"{self.root}:{os.environ['PATH']}"),
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 2)
        self.assertFalse((self.root / "installer").exists())
        (self.root / "packaging-failed-apps.txt").write_text("popsql\n")
        (self.path.parent / "other.json").write_text('{"bundleId":"org.example.other","name":"Other"}')
        with contextlib.chdir(self.root), patch.object(
                publish_catalog, "original", side_effect=lambda path: original if path.name == self.path.name else None):
            publish_catalog.publish()
        self.assertEqual(self.path.read_bytes(), original)


class OpenVpnPkgMigrationTests(unittest.TestCase):
    source = "https://formulae.brew.sh/api/cask/openvpn-connect.json"
    vendor = "https://packages.openvpn.net/connect/v3/OpenVPN_Connect_3_9_0(6050)_arm64_Installer_signed.pkg"
    checksum = "7b8b5696b0cae8dec7b1371bf8c505b764188162437bc5cd53e622b35c74b027"

    def test_openvpn_is_collected_only_as_a_direct_pkg(self):
        self.assertIn(self.source, collect_app_info.pkg_urls)
        for sources in [collect_app_info.app_urls, collect_app_info.homebrew_cask_urls,
                        collect_app_info.pkg_in_dmg_urls, collect_app_info.pkg_in_pkg_urls]:
            self.assertNotIn(self.source, sources)

    def test_existing_repackaged_catalog_migrates_to_verified_vendor_pkg(self):
        existing = {
            "name": "OpenVPN Connect client", "version": "3.8.2",
            "url": "https://intunebrew.blob.core.windows.net/pkg/openvpn_connect_client_3.8.2.pkg",
            "vendor_url": "https://swupdate.openvpn.net/downloads/connect/openvpn-connect-3.8.2.6009_signed.dmg",
            "fileName": "openvpn_connect_client_3.8.2.pkg", "type": "pkg_in_dmg",
            "sha": "f0adffa3a3ad380d9fa2dbda4dae2592428b2b64e564e7c6f5b02278da62a817",
            "bundleId": "org.openvpn.client.app.helper", "category": "Security",
            "publisher": "OpenVPN Technologies, Inc.", "homebrew_cask": "openvpn-connect",
        }
        payload = {"token": "openvpn-connect", "name": [existing["name"]],
                   "version": "3.9.0,6050", "url": self.vendor, "sha256": self.checksum,
                   "desc": "OpenVPN client", "homepage": "https://openvpn.net/"}
        session = CountingSession({self.source: cask_response(payload)})
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory) / "Apps"
            folder.mkdir()
            path = folder / "openvpn_connect_client.json"
            path.write_text(json.dumps(existing))
            with run_collector(directory, [], session=session):
                with patch.object(collect_app_info, "pkg_urls", [self.source]):
                    collect_app_info.calculate_file_hash.return_value = self.checksum
                    collect_app_info.main()
            result = json.loads(path.read_text())
        self.assertEqual(session.requested, [self.source])
        self.assertEqual(result["type"], "pkg")
        self.assertEqual(result["url"], self.vendor)
        self.assertEqual(result["vendor_url"], self.vendor)
        self.assertEqual(result["sha"], self.checksum)
        self.assertNotEqual(result["sha"], existing["sha"])
        self.assertNotEqual(result["sha"], "0" * 64)
        self.assertEqual(result["fileName"], self.vendor.rsplit("/", 1)[1])
        self.assertEqual(result["version"], "3.9.0")
        self.assertEqual(result["previous_version"], "3.8.2")
        for key in ["bundleId", "category", "publisher", "homebrew_cask"]:
            self.assertEqual(result[key], existing[key])
        self.assertEqual(collect_app_info.collection_failures, [])
        from publish_catalog import valid_package
        self.assertTrue(valid_package(result))


class FormulaMigrationTests(unittest.TestCase):
    formula_url = "https://formulae.brew.sh/api/formula/azure-cli.json"
    cask_url = "https://formulae.brew.sh/api/cask/azure-cli.json"
    cask_payload = {
        "token": "azure-cli", "name": ["Azure CLI"], "version": "2.91.0",
        "url": "https://github.com/Azure/azure-cli/releases/download/azure-cli-2.91.0/azure-cli-2.91.0-macos-arm64.tar.gz",
        "desc": "Microsoft Azure CLI 2.0", "homepage": "https://docs.microsoft.com/cli/azure/overview",
        "deprecated": False, "disabled": False,
    }

    def existing_app(self):
        return {
            "name": "Azure CLI", "version": "2.90.0", "homebrew_formula": "azure-cli",
            "type": "app", "packaging_recipe": "azure-cli-universal-v1",
            "fileName": "azure_cli_2.90.0.pkg", "sha": "a" * 64,
            "url": "https://intunebrew.blob.core.windows.net/pkg/azure_cli_2.90.0.pkg",
        }

    def run_migration(self, existing, fallback):
        session = CountingSession({self.formula_url: cask_response(status_code=404), self.cask_url: fallback})
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory) / "Apps"
            folder.mkdir()
            path = folder / "azure_cli.json"
            path.write_text(json.dumps(existing))
            with run_collector(directory, [], session=session, app_urls=[self.formula_url]):
                collect_app_info.main()
            result = json.loads(path.read_text())
        self.assertEqual(session.requested, [self.formula_url, self.cask_url])
        return result

    def test_migrated_formula_recovers_without_changing_package_identity(self):
        existing = dict(self.existing_app(), deprecated=True, deprecation_reason="cask removed from Homebrew")
        result = self.run_migration(existing, cask_response(self.cask_payload))
        self.assertNotIn("deprecated", result)
        self.assertNotIn("deprecation_reason", result)
        self.assertEqual(result["homebrew_formula"], "azure-cli")
        self.assertNotIn("homebrew_cask", result)
        self.assertEqual(result["version"], "2.91.0")
        self.assertEqual(result["previous_version"], "2.90.0")
        self.assertEqual(result["vendor_url"], self.cask_payload["url"])
        self.assertEqual(result["type"], "app")
        self.assertEqual(result["packaging_recipe"], "azure-cli-universal-v1")
        self.assertEqual(collect_app_info.collection_failures, [])

    def test_unavailable_fallback_records_failure_without_deprecating(self):
        for status in [404, 503]:
            with self.subTest(status=status):
                existing = self.existing_app()
                result = self.run_migration(existing, cask_response(status_code=status))
                self.assertEqual(result, existing)
                self.assertEqual(collect_app_info.collection_failures, [{"cask": "azure-cli", "stage": "collection"}])

    def test_upstream_deprecation_is_still_respected_after_migration(self):
        for flag, reason in [("deprecated", "deprecation_reason"), ("disabled", "disable_reason")]:
            with self.subTest(flag=flag):
                payload = dict(self.cask_payload, **{flag: True, reason: "discontinued"})
                result = self.run_migration(self.existing_app(), cask_response(payload))
                self.assertTrue(result["deprecated"])
                self.assertEqual(result["deprecation_reason"], f"{flag} in Homebrew: discontinued")
                self.assertEqual(result["homebrew_formula"], "azure-cli")
                self.assertNotIn("homebrew_cask", result)

    def test_mismatched_fallback_identity_preserves_the_existing_app(self):
        existing = self.existing_app()
        result = self.run_migration(existing, cask_response(dict(self.cask_payload, token="other-app")))
        self.assertEqual(result, existing)
        self.assertEqual(collect_app_info.collection_failures, [{"cask": "azure-cli", "stage": "collection"}])


class FilenameCollisionTests(unittest.TestCase):
    def setUp(self):
        del collect_app_info.filename_collisions[:]

    def tearDown(self):
        del collect_app_info.filename_collisions[:]

    def write_app(self, directory, name, data):
        path = Path(directory) / name
        path.write_text(json.dumps(data), encoding="utf-8")
        return path

    def test_missing_file_is_claimable(self):
        with tempfile.TemporaryDirectory() as directory:
            path = os.path.join(directory, "tailscale.json")

            self.assertTrue(collect_app_info.claim_app_file(path, "tailscale"))
            self.assertEqual(collect_app_info.filename_collisions, [])

    def test_matching_cask_is_claimable(self):
        with tempfile.TemporaryDirectory() as directory:
            path = self.write_app(
                directory, "tailscale.json", {"name": "Tailscale", "homebrew_cask": "tailscale"}
            )

            self.assertTrue(collect_app_info.claim_app_file(str(path), "tailscale"))
            self.assertEqual(collect_app_info.filename_collisions, [])

    def test_absent_or_empty_cask_is_claimable(self):
        with tempfile.TemporaryDirectory() as directory:
            missing_key = self.write_app(directory, "no_key.json", {"name": "Tailscale"})
            empty_value = self.write_app(
                directory, "empty.json", {"name": "Tailscale", "homebrew_cask": ""}
            )

            self.assertTrue(collect_app_info.claim_app_file(str(missing_key), "tailscale"))
            self.assertTrue(collect_app_info.claim_app_file(str(empty_value), "tailscale"))
            self.assertEqual(collect_app_info.filename_collisions, [])

    def test_foreign_cask_is_refused_and_recorded(self):
        with tempfile.TemporaryDirectory() as directory:
            path = self.write_app(
                directory, "tailscale.json", {"name": "Tailscale", "homebrew_cask": "tailscale"}
            )

            self.assertFalse(collect_app_info.claim_app_file(str(path), "tailscale-app"))
            self.assertEqual(
                collect_app_info.filename_collisions,
                [
                    {
                        "file_path": str(path),
                        "existing_cask": "tailscale",
                        "incoming_cask": "tailscale-app",
                    }
                ],
            )

    def test_deprecated_target_is_guarded_like_any_other_file(self):
        with tempfile.TemporaryDirectory() as directory:
            path = self.write_app(
                directory,
                "tailscale.json",
                {"name": "Tailscale", "homebrew_cask": "tailscale", "deprecated": True},
            )

            self.assertFalse(collect_app_info.claim_app_file(str(path), "tailscale-app"))
            self.assertEqual(len(collect_app_info.filename_collisions), 1)

    def test_mark_app_deprecated_refuses_foreign_file(self):
        with tempfile.TemporaryDirectory() as directory:
            path = self.write_app(
                directory, "tailscale.json", {"name": "Tailscale", "homebrew_cask": "tailscale"}
            )
            before = path.read_bytes()

            changed = collect_app_info.mark_app_deprecated(
                directory,
                display_name="Tailscale",
                reason="cask removed from Homebrew",
                cask_token="tailscale-app",
            )

            self.assertFalse(changed)
            self.assertEqual(path.read_bytes(), before)
            self.assertEqual(len(collect_app_info.filename_collisions), 1)

    def test_second_cask_does_not_overwrite_first_writer(self):
        with tempfile.TemporaryDirectory() as directory:
            os.makedirs(os.path.join(directory, "Apps"))
            app_path = Path(directory) / "Apps" / "tailscale.json"

            with run_collector(
                directory,
                [
                    "https://formulae.brew.sh/api/cask/tailscale.json",
                    "https://formulae.brew.sh/api/cask/tailscale-app.json",
                ],
            ) as output:
                with self.assertRaises(SystemExit) as context:
                    collect_app_info.main()

            self.assertEqual(context.exception.code, 1)
            app_data = json.loads(app_path.read_text(encoding="utf-8"))
            self.assertEqual(app_data["homebrew_cask"], "tailscale")
            self.assertEqual(app_data["version"], "1.80.0")
            self.assertEqual(
                collect_app_info.filename_collisions,
                [
                    {
                        "file_path": os.path.join("Apps", "tailscale.json"),
                        "existing_cask": "tailscale",
                        "incoming_cask": "tailscale-app",
                    }
                ],
            )
            self.assertIn("FILENAME COLLISIONS DETECTED: 1", output.getvalue())

    def test_refused_write_leaves_file_byte_identical(self):
        with tempfile.TemporaryDirectory() as directory:
            os.makedirs(os.path.join(directory, "Apps"))
            app_path = Path(directory) / "Apps" / "tailscale.json"

            with run_collector(directory, ["https://formulae.brew.sh/api/cask/tailscale.json"]):
                collect_app_info.main()

            first_write = app_path.read_bytes()
            self.assertEqual(collect_app_info.filename_collisions, [])

            with run_collector(directory, ["https://formulae.brew.sh/api/cask/tailscale-app.json"]):
                with self.assertRaises(SystemExit) as context:
                    collect_app_info.main()

            self.assertEqual(context.exception.code, 1)
            self.assertEqual(app_path.read_bytes(), first_write)
            self.assertEqual(len(collect_app_info.filename_collisions), 1)

    def test_owning_cask_still_updates_its_file(self):
        with tempfile.TemporaryDirectory() as directory:
            os.makedirs(os.path.join(directory, "Apps"))
            app_path = Path(directory) / "Apps" / "tailscale.json"
            url = "https://formulae.brew.sh/api/cask/tailscale.json"

            with run_collector(directory, [url]):
                collect_app_info.main()

            bumped = dict(CASK_INFO[url], version="1.81.0")
            with patch.dict(CASK_INFO, {url: bumped}):
                with run_collector(directory, [url]):
                    collect_app_info.main()

            app_data = json.loads(app_path.read_text(encoding="utf-8"))
            self.assertEqual(app_data["version"], "1.81.0")
            self.assertEqual(app_data["previous_version"], "1.80.0")
            self.assertEqual(app_data["homebrew_cask"], "tailscale")
            self.assertEqual(collect_app_info.filename_collisions, [])

    def test_file_without_stored_cask_is_updated_normally(self):
        with tempfile.TemporaryDirectory() as directory:
            os.makedirs(os.path.join(directory, "Apps"))
            app_path = self.write_app(
                os.path.join(directory, "Apps"),
                "tailscale.json",
                {"name": "Tailscale", "version": "1.0.0", "homebrew_cask": ""},
            )

            with run_collector(directory, ["https://formulae.brew.sh/api/cask/tailscale-app.json"]):
                collect_app_info.main()

            app_data = json.loads(app_path.read_text(encoding="utf-8"))
            self.assertEqual(app_data["homebrew_cask"], "tailscale-app")
            self.assertEqual(app_data["version"], "1.82.0")
            self.assertEqual(collect_app_info.filename_collisions, [])


TAILSCALE_PAYLOAD = {
    "name": ["Tailscale"],
    "desc": "Mesh VPN",
    "version": "1.80.0",
    "url": "https://example.com/tailscale-1.80.0.dmg",
    "homepage": "https://tailscale.com/",
}


class PrefetchTests(unittest.TestCase):
    def setUp(self):
        collect_app_info.cask_cache.clear()
        del collect_app_info.filename_collisions[:]

    def tearDown(self):
        collect_app_info.cask_cache.clear()
        del collect_app_info.filename_collisions[:]

    def test_withdrawal_survives_collection_and_publication_until_removed(self):
        import publish_catalog

        studio = "https://formulae.brew.sh/api/cask/android-studio.json"
        healthy = "https://formulae.brew.sh/api/cask/tailscale.json"
        studio_data = dict(TAILSCALE_PAYLOAD, name=["Android Studio"], version="2026.2.1.8",
                           url="https://example.com/android-studio.dmg", sha256="0" * 64)
        session = CountingSession({healthy: cask_response(dict(TAILSCALE_PAYLOAD, sha256="0" * 64))})
        with (
            tempfile.TemporaryDirectory() as directory,
            run_collector(directory, [studio, healthy], session),
            patch.dict(os.environ, {"CATALOG_COLLECTION_REPORT": "collection-report.json"}),
        ):
            Path("Apps").mkdir()
            path = Path("Apps/android_studio.json")
            path.write_text(json.dumps(dict(name="Android Studio", homebrew_cask="android-studio",
                                            version=studio_data["version"], bundleId="com.google.android.studio")))
            healthy_path = Path("Apps/tailscale.json")
            healthy_path.write_text(json.dumps(dict(CASK_INFO[healthy], version="1.79.0")))

            for response in (cask_response(studio_data), cask_response(status_code=503)):
                session.responses[studio] = response
                collect_app_info.main()
                self.assertEqual(json.loads(Path("collection-report.json").read_text())["failures"], [])
                data = json.loads(path.read_text())
                self.assertTrue(data["deprecated"])
                self.assertEqual(data["deprecation_reason"], collect_app_info.WITHDRAWN_CASKS["android-studio"])
                publish_catalog.publish()
                self.assertEqual(list(json.loads(Path("supported_apps.json").read_text())), ["tailscale"])
                self.assertEqual(json.loads(healthy_path.read_text())["version"], TAILSCALE_PAYLOAD["version"])

            session.responses[studio] = cask_response(studio_data)
            with patch.dict(collect_app_info.WITHDRAWN_CASKS, {}, clear=True):
                collect_app_info.main()
            restored = json.loads(path.read_text())
            self.assertNotIn("deprecated", restored)
            self.assertNotIn("deprecation_reason", restored)
            publish_catalog.publish()
            self.assertIn("android_studio", json.loads(Path("supported_apps.json").read_text()))

    def test_rstudio_preserves_embedded_build_version(self):
        url = "https://formulae.brew.sh/api/cask/rstudio.json"
        collect_app_info.cask_cache[url] = {
            "token": "rstudio", "name": ["RStudio"], "desc": "R IDE",
            "version": "2026.09.0,174", "url": "https://example.test/RStudio.dmg",
            "homepage": "https://posit.co/", "sha256": "a" * 64,
            "artifacts": [{"uninstall": [{"quit": "com.rstudio.desktop"}]}],
        }
        result = collect_app_info.get_homebrew_app_info(url)
        self.assertEqual(result["version"], "2026.09.0+174")

    def test_jetbrains_toolbox_uses_full_build_version(self):
        url = "https://formulae.brew.sh/api/cask/jetbrains-toolbox.json"
        collect_app_info.cask_cache[url] = dict(
            TAILSCALE_PAYLOAD, token="jetbrains-toolbox", name=["JetBrains Toolbox"],
            version="3.9,3.9.0.88839", sha256="a" * 64,
        )
        result = collect_app_info.get_homebrew_app_info(url)
        self.assertEqual(result["version"], "3.9.0.88839")

    def test_gifox_drops_build_suffix_the_app_does_not_report(self):
        url = "https://formulae.brew.sh/api/cask/gifox.json"
        collect_app_info.cask_cache[url] = dict(
            TAILSCALE_PAYLOAD, token="gifox", name=["Gifox"], version="2.10.0+0,021000.00", sha256="a" * 64,
        )
        self.assertEqual(collect_app_info.get_homebrew_app_info(url)["version"], "2.10.0")

    def test_direct_download_uses_homebrew_checksum(self):
        url = "https://formulae.brew.sh/api/cask/tailscale.json"
        collect_app_info.cask_cache[url] = dict(TAILSCALE_PAYLOAD, sha256="A" * 64)
        self.assertEqual(collect_app_info.get_homebrew_app_info(url)["sha"], "a" * 64)

    def test_vendor_checksum_is_not_used_for_repackaged_output(self):
        url = "https://formulae.brew.sh/api/cask/tailscale.json"
        collect_app_info.cask_cache[url] = dict(TAILSCALE_PAYLOAD, sha256="a" * 64)
        self.assertNotIn("sha", collect_app_info.get_homebrew_app_info(url, needs_packaging=True))

    def test_repackaged_vendor_checksum_tracks_the_current_source(self):
        url = "https://formulae.brew.sh/api/cask/tailscale.json"
        for type_, list_name in (
            ("app", "app_urls"),
            ("pkg_in_dmg", "pkg_in_dmg_urls"),
            ("pkg_in_pkg", "pkg_in_pkg_urls"),
        ):
            for source, expected in (
                ({"sha256": "A" * 64}, "a" * 64),
                ({"sha256": "no_check"}, None),
                ({
                    "sha256": "A" * 64,
                    "variations": {"arm64_sonoma": {
                        "url": "https://example.test/tailscale-arm64.dmg",
                        "sha256": "b" * 64,
                    }},
                }, None),
            ):
                with self.subTest(type=type_, source=source), tempfile.TemporaryDirectory() as directory:
                    path = Path(directory) / "Apps" / "tailscale.json"
                    path.parent.mkdir()
                    path.write_text(json.dumps({
                        "version": "old", "type": type_, "sha": "c" * 64,
                        "vendor_url": "https://example.test/old.dmg", "vendor_sha256": "d" * 64,
                    }))
                    payload = dict(TAILSCALE_PAYLOAD, **source)
                    session = CountingSession({url: cask_response(payload)})
                    with run_collector(directory, [], session=session):
                        with patch.object(collect_app_info, list_name, [url]):
                            collect_app_info.main()
                    entry = json.loads(path.read_text())
                    self.assertEqual(entry["type"], type_)
                    self.assertEqual(entry["vendor_url"], payload["url"])
                    self.assertEqual(entry["sha"], "c" * 64)
                    if expected is None:
                        self.assertNotIn("vendor_sha256", entry)
                    else:
                        self.assertEqual(entry["vendor_sha256"], expected)

    def test_repackaged_rewritten_url_has_no_vendor_checksum(self):
        url = "https://formulae.brew.sh/api/cask/tailscale.json"
        collect_app_info.cask_cache[url] = dict(TAILSCALE_PAYLOAD, sha256="a" * 64)
        selected_url = "https://example.test/tailscale-arm64.dmg"
        with patch.object(collect_app_info, "get_published_download_url", return_value=selected_url):
            entry = collect_app_info.get_homebrew_app_info(url, needs_packaging=True)
        self.assertEqual(entry["vendor_url"], selected_url)
        self.assertNotIn("vendor_sha256", entry)

    def test_no_check_requires_download_hash(self):
        url = "https://formulae.brew.sh/api/cask/tailscale.json"
        collect_app_info.cask_cache[url] = dict(TAILSCALE_PAYLOAD, sha256="no_check")
        self.assertNotIn("sha", collect_app_info.get_homebrew_app_info(url))

    def test_warp_uses_versioned_artifact_without_changing_homebrew_checksum(self):
        url = "https://formulae.brew.sh/api/cask/warp.json"
        version = "0.2026.09.30.08.29.stable_01"
        collect_app_info.cask_cache[url] = dict(
            TAILSCALE_PAYLOAD, name=["Warp"], version=version, sha256=hashlib.sha256(b"warp fixture").hexdigest(),
            url=f"https://app.warp.dev/download/brew?version=v{version}&package=dmg",
        )
        reply = Mock(status_code=200, headers={"content-type": "application/octet-stream"})
        reply.iter_content.return_value = [b"warp fixture"]
        with patch.object(collect_app_info.requests, "get", return_value=reply):
            result = collect_app_info.get_homebrew_app_info(url)
        self.assertEqual(result["url"], f"https://releases.warp.dev/stable/v{version}/Warp.dmg")
        self.assertEqual(result["sha"], collect_app_info.cask_cache[url]["sha256"])
        reply.close.assert_called_once()

    def test_warp_verification_failure_preserves_existing_catalog_and_records_failure(self):
        for deadline in [False, True]:
            with self.subTest(deadline=deadline):
                url = "https://formulae.brew.sh/api/cask/warp.json"
                payload = dict(TAILSCALE_PAYLOAD, name=["Warp"],
                    version="0.2026.09.30.08.29.stable_01", sha256=hashlib.sha256(b"complete").hexdigest())
                session = CountingSession({url: cask_response(payload)})
                reply = Mock(status_code=200, headers={"content-type": "application/octet-stream"})
                reply.iter_content.return_value = [b"truncated"]
                if deadline:
                    reply.iter_content.side_effect = collect_app_info._WarpDownloadDeadline
                with tempfile.TemporaryDirectory() as directory:
                    folder = Path(directory) / "Apps"
                    folder.mkdir()
                    path = folder / "warp.json"
                    original = b'{"name":"Warp","version":"old","homebrew_cask":"warp"}\n'
                    path.write_bytes(original)
                    with run_collector(directory, [url], session=session):
                        with patch.object(collect_app_info.requests, "get", return_value=reply) as get:
                            collect_app_info.main()
                    self.assertEqual(path.read_bytes(), original)
                self.assertEqual(collect_app_info.collection_failures, [{"cask": "warp", "stage": "collection"}])
                get.assert_called_once()
                reply.close.assert_called_once()


    def test_prefetch_stores_payload_or_exception_per_url(self):
        good_url = "https://formulae.brew.sh/api/cask/tailscale.json"
        missing_url = "https://formulae.brew.sh/api/cask/removed-app.json"
        session = CountingSession(
            {
                good_url: cask_response(TAILSCALE_PAYLOAD),
                missing_url: cask_response(status_code=404),
            }
        )

        with patch.object(collect_app_info, "cask_session", session):
            with contextlib.redirect_stdout(io.StringIO()):
                cache = collect_app_info.prefetch_cask_data([good_url, missing_url])

        self.assertEqual(cache[good_url], TAILSCALE_PAYLOAD)
        self.assertIsInstance(cache[missing_url], collect_app_info.CaskUnavailableError)
        self.assertEqual(cache[missing_url].cask_token, "removed-app")
        self.assertEqual(sorted(session.requested), sorted([good_url, missing_url]))

    def test_prefetched_payload_is_consumed_without_a_second_fetch(self):
        url = "https://formulae.brew.sh/api/cask/tailscale.json"
        session = CountingSession({url: cask_response(TAILSCALE_PAYLOAD)})

        with patch.object(collect_app_info, "cask_session", session):
            with contextlib.redirect_stdout(io.StringIO()):
                collect_app_info.prefetch_cask_data([url])
            app_info = collect_app_info.get_homebrew_app_info(url)

        self.assertEqual(app_info["name"], "Tailscale")
        self.assertEqual(app_info["version"], "1.80.0")
        self.assertEqual(app_info["homebrew_cask"], "tailscale")
        self.assertEqual(session.requested, [url])

    def test_cache_miss_falls_back_to_a_session_fetch(self):
        url = "https://formulae.brew.sh/api/cask/tailscale.json"
        session = CountingSession({url: cask_response(TAILSCALE_PAYLOAD)})

        with patch.object(collect_app_info, "cask_session", session):
            app_info = collect_app_info.get_homebrew_app_info(url)

        self.assertEqual(session.requested, [url])
        self.assertEqual(app_info["version"], "1.80.0")

    def test_prefetched_404_still_deprecates_through_the_loop(self):
        with tempfile.TemporaryDirectory() as directory:
            apps_folder = os.path.join(directory, "Apps")
            os.makedirs(apps_folder)
            app_path = Path(apps_folder) / "vmware_fusion.json"
            app_path.write_text(
                json.dumps(
                    {
                        "name": "VMware Fusion",
                        "version": "13.6.3",
                        "homebrew_cask": "vmware-fusion",
                    }
                ),
                encoding="utf-8",
            )
            url = "https://formulae.brew.sh/api/cask/vmware-fusion.json"
            session = CountingSession({url: cask_response(status_code=404)})

            with run_collector(directory, [url], session=session):
                collect_app_info.main()

            app_data = json.loads(app_path.read_text(encoding="utf-8"))
            self.assertTrue(app_data["deprecated"])
            self.assertEqual(app_data["deprecation_reason"], "cask removed from Homebrew")
            self.assertEqual(session.requested, [url])

    def test_url_in_two_lists_is_fetched_once(self):
        with tempfile.TemporaryDirectory() as directory:
            os.makedirs(os.path.join(directory, "Apps"))
            url = "https://formulae.brew.sh/api/cask/tailscale.json"
            session = CountingSession({url: cask_response(TAILSCALE_PAYLOAD)})

            with run_collector(directory, [url], session=session):
                with patch.object(collect_app_info, "pkg_urls", [url]):
                    collect_app_info.main()

            self.assertEqual(session.requested, [url])
            app_data = json.loads(
                (Path(directory) / "Apps" / "tailscale.json").read_text(encoding="utf-8")
            )
            # The later list owns the type, which only holds if both loops saw the cask.
            self.assertEqual(app_data["type"], "pkg")
            self.assertEqual(collect_app_info.filename_collisions, [])


def download_response(body=b"", status_code=200, headers=None):
    """Build a fake streaming response for one calculate_file_hash attempt."""
    response = Mock(status_code=status_code, headers=headers or {})
    if status_code >= 400:
        response.raise_for_status.side_effect = collect_app_info.requests.HTTPError(
            f"{status_code} Client Error", response=response
        )
    else:
        response.raise_for_status.return_value = None
    response.iter_content.return_value = iter([body] if body else [])
    return response


class GoogleChromePackageTests(unittest.TestCase):
    source = "https://formulae.brew.sh/api/cask/google-chrome.json"
    vendor = "https://dl.google.com/dl/chrome/mac/universal/stable/gcem/GoogleChrome.pkg"
    payload = b"xar! enterprise installer bytes"
    previous_version = "159.0.8154.108"
    package_version = "159.0.8154.113"
    failure = [{"file": "google_chrome.json", "stage": "direct_vendor_pkg"}]

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.work_dir = Path(directory.name)
        self.catalog = self.work_dir / "Apps" / "google_chrome.json"
        self.catalog.parent.mkdir()
        self.previous = json.dumps({
            "name": "Google Chrome", "version": self.previous_version, "url": self.vendor,
            "sha": "a" * 64, "bundleId": "com.google.Chrome", "type": "pkg",
        })
        self.catalog.write_text(self.previous)
        self.session = CountingSession({self.source: cask_response({"version": self.previous_version})})
        self.response = download_response(self.payload)
        self.download = Mock(side_effect=lambda *args: contextlib.nullcontext(self.response))
        self.tools = Mock(side_effect=self.run_package_tool)
        self.signer = "Developer ID Installer: Google LLC (EQHXZ8M8AV)"
        self.signature_status = 0
        self.signature_status_line = (
            "   Status: signed by a developer certificate issued by Apple for distribution\n"
        )
        self.assessment_status = 0
        self.assessment_source = "Notarized Developer ID"
        self.bundle_id = "com.google.Chrome"
        self.distribution_version = None
        self.expand_status = 0

    def run_package_tool(self, args, **kwargs):
        package = Path(args[args.index("--expand") + 1] if "--expand" in args else args[-1])
        self.assertEqual(package.read_bytes(), self.payload)
        if args[:2] == ["/usr/sbin/pkgutil", "--check-signature"]:
            signature = (
                "Package: GoogleChrome.pkg\n"
                f"{self.signature_status_line}"
                "   Notarization: trusted by the Apple notary service\n"
                "   Certificate Chain:\n"
                f"    1. {self.signer}\n"
            )
            return subprocess.CompletedProcess(args, self.signature_status, stdout=signature, stderr="")
        if args[:4] == ["/usr/sbin/spctl", "--assess", "--type", "install"]:
            return subprocess.CompletedProcess(
                args, self.assessment_status, stdout="",
                stderr=f"{package}: accepted\nsource={self.assessment_source}\n",
            )
        self.assertEqual(args[:2], ["/usr/sbin/pkgutil", "--expand"])
        self.assertTrue(kwargs["check"])
        if self.expand_status:
            raise subprocess.CalledProcessError(self.expand_status, args)
        expanded = Path(args[-1])
        component = expanded / "Chrome.pkg"
        component.mkdir(parents=True)
        distribution = "<installer-gui-script/>"
        if self.distribution_version is not None:
            distribution = (
                '<installer-gui-script><bundle id="com.google.Chrome" '
                f'CFBundleShortVersionString="{self.distribution_version}"/></installer-gui-script>'
            )
        (expanded / "Distribution").write_text(distribution)
        (component / "PackageInfo").write_text(
            f'<pkg-info><bundle-version><bundle id="{self.bundle_id}" '
            f'CFBundleShortVersionString="{self.package_version}"/></bundle-version></pkg-info>'
        )
        return subprocess.CompletedProcess(args, 0)

    def collect(self, *, publish=False):
        with run_collector(self.work_dir, [], session=self.session) as output, \
                patch.object(collect_app_info, "custom_scrapers", [collect_app_info.collect_google_chrome]), \
                patch.object(collect_app_info, "_https_discovery_response", self.download), \
                patch.object(collect_app_info.subprocess, "run", self.tools):
            collect_app_info.main()
            self.hash_check = collect_app_info.calculate_file_hash
            self.supported = collect_app_info.update_readme_apps.call_args.args[0]
            if publish:
                import publish_catalog

                with patch.object(publish_catalog, "original", return_value=self.previous.encode()), \
                        patch.dict(os.environ, {"GITHUB_STEP_SUMMARY": ""}):
                    publish_catalog.publish()
        self.assertEqual(list(self.catalog.parent.iterdir()), [self.catalog])
        return output.getvalue()

    def assert_collection_failure(self):
        self.collect()
        self.assertEqual(self.catalog.read_bytes(), self.previous.encode())
        self.assertEqual(collect_app_info.collection_failures, self.failure)
        self.hash_check.assert_not_called()

    def test_enterprise_package_version_and_hash_win_over_homebrew_cask(self):
        output = self.collect()
        entry = json.loads(self.catalog.read_text())
        self.assertEqual(entry["version"], "159.0.8154.113")
        self.assertEqual(entry["fileName"], "GoogleChrome-159.0.8154.113.pkg")
        self.assertEqual(entry["sha"], hashlib.sha256(self.payload).hexdigest())
        self.assertEqual(entry["url"], self.vendor)
        self.assertEqual(entry["vendor_url"], self.vendor)
        self.assertEqual(entry["bundleId"], "com.google.Chrome")
        self.assertEqual(entry["type"], "pkg")
        self.assertIn("159.0.8154.113 differs from Homebrew 159.0.8154.108", output)
        self.assertEqual(collect_app_info.collection_failures, [])
        self.assertEqual(self.session.requested, [self.source])
        self.download.assert_called_once_with(self.vendor, collect_app_info.DOWNLOAD_USER_AGENTS[0])

    def test_enterprise_package_uses_absolute_macos_tool_paths(self):
        self.collect()
        self.assertEqual(
            [call.args[0][:2] for call in self.tools.call_args_list],
            [["/usr/sbin/pkgutil", "--check-signature"], ["/usr/sbin/spctl", "--assess"],
             ["/usr/sbin/pkgutil", "--expand"]],
        )

    def test_wrong_installer_team_keeps_existing_entry(self):
        self.signer = "Developer ID Installer: Google LLC (0123456789)"
        self.assert_collection_failure()
        self.tools.assert_called_once()

    def test_unsigned_installer_keeps_existing_entry(self):
        self.signer = ""
        self.signature_status = 1
        self.assert_collection_failure()
        self.tools.assert_called_once()

    def test_installer_without_distribution_signature_status_keeps_existing_entry(self):
        for status_line in ("", "   Status: signed by a certificate trusted by Mac OS X\n"):
            with self.subTest(status_line=status_line):
                self.response = download_response(self.payload)
                self.signature_status_line = status_line
                self.tools.reset_mock()
                self.assert_collection_failure()
                self.tools.assert_called_once()

    def test_installer_not_assessed_as_notarized_keeps_existing_entry(self):
        for status in (0, 1):
            with self.subTest(assessment_status=status):
                self.response = download_response(self.payload)
                self.assessment_status = status
                self.assessment_source = "Developer ID"
                self.tools.reset_mock()
                self.assert_collection_failure()
                self.assertEqual(self.tools.call_count, 2)

    def test_wrong_bundle_id_keeps_existing_entry(self):
        self.bundle_id = "com.google.Chrome.beta"
        self.assert_collection_failure()

    def test_conflicting_bundle_versions_keep_existing_entry(self):
        self.distribution_version = self.previous_version
        self.assert_collection_failure()

    def test_malformed_bundle_version_keeps_existing_entry(self):
        self.package_version = "159.0.8154"
        self.assert_collection_failure()

    def test_package_expansion_failure_keeps_existing_entry(self):
        self.expand_status = 1
        self.assert_collection_failure()

    def test_download_failure_keeps_existing_entry(self):
        self.response = download_response(status_code=503)
        self.assert_collection_failure()
        self.tools.assert_not_called()

    def test_chrome_has_no_cask_writer_and_remains_supported(self):
        for sources in (collect_app_info.homebrew_cask_urls, collect_app_info.app_urls,
                        collect_app_info.pkg_urls, collect_app_info.pkg_in_dmg_urls,
                        collect_app_info.pkg_in_pkg_urls):
            self.assertNotIn(self.source, sources)
        self.assertIn(collect_app_info.collect_google_chrome, collect_app_info.custom_scrapers)
        self.assertNotIn(".github/scripts/scrapers/google_chrome.sh", collect_app_info.custom_scrapers)
        self.collect(publish=True)
        self.assertEqual(self.supported, ["Google Chrome"])
        supported = json.loads((self.work_dir / "supported_apps.json").read_text())
        self.assertEqual(supported, {
            "google_chrome": "https://raw.githubusercontent.com/ugurkocde/IntuneBrew/main/Apps/google_chrome.json"
        })

    def test_successful_package_collection_skips_missing_hash_pass(self):
        self.collect()
        self.hash_check.assert_not_called()
        self.assertEqual(json.loads(self.catalog.read_text())["sha"], hashlib.sha256(self.payload).hexdigest())
        self.download.assert_called_once()

    def test_failed_collection_leaves_legacy_entry_without_hash_untouched(self):
        entry = json.loads(self.previous)
        del entry["sha"]
        self.previous = json.dumps(entry)
        self.catalog.write_text(self.previous)
        self.response = download_response(status_code=503)
        self.assert_collection_failure()

    def test_unavailable_homebrew_cross_check_still_publishes_package(self):
        self.session.responses[self.source] = cask_response(status_code=404)
        self.assertIn("Homebrew version cross-check unavailable", self.collect())
        self.assertEqual(json.loads(self.catalog.read_text())["version"], self.package_version)
        self.assertEqual(collect_app_info.collection_failures, [])


class CalculateFileHashTests(unittest.TestCase):
    """The agent cascade mirrors ATTEMPTS in check_download_urls.py."""

    def test_agents_stay_in_sync_with_the_url_health_checker(self):
        spec = importlib.util.spec_from_file_location(
            "check_download_urls", ROOT / ".github/scripts/check_download_urls.py"
        )
        health_check = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(health_check)

        sibling_agents = []
        for attempt in health_check.ATTEMPTS:
            if attempt["user_agent"] not in sibling_agents:
                sibling_agents.append(attempt["user_agent"])

        self.assertEqual(list(collect_app_info.DOWNLOAD_USER_AGENTS), sibling_agents)

    def test_request_carries_a_user_agent_header(self):
        payload = b"payload bytes"
        get = Mock(return_value=download_response(payload))

        with patch.object(collect_app_info.requests, "get", get):
            digest = collect_app_info.calculate_file_hash("https://example.test/app.dmg")

        self.assertEqual(digest, hashlib.sha256(payload).hexdigest())
        get.assert_called_once()
        headers = get.call_args.kwargs["headers"]
        self.assertEqual(
            headers["User-Agent"], collect_app_info.DOWNLOAD_USER_AGENTS[0]
        )

    def test_rejected_agent_falls_through_to_the_next_one(self):
        payload = b"the real installer"
        responses = [
            download_response(status_code=403),
            download_response(payload),
        ]
        get = Mock(side_effect=responses)

        with patch.object(collect_app_info.requests, "get", get):
            digest = collect_app_info.calculate_file_hash("https://example.test/app.dmg")

        # The rejection is retried, not swallowed, and the digest is the real file's.
        self.assertEqual(digest, hashlib.sha256(payload).hexdigest())
        self.assertEqual(get.call_count, 2)
        used_agents = [call.kwargs["headers"]["User-Agent"] for call in get.call_args_list]
        self.assertEqual(used_agents, list(collect_app_info.DOWNLOAD_USER_AGENTS[:2]))

    def test_every_agent_rejected_yields_no_hash(self):
        get = Mock(side_effect=lambda *a, **kw: download_response(status_code=403))

        with patch.object(collect_app_info.requests, "get", get):
            digest = collect_app_info.calculate_file_hash("https://example.test/app.dmg")

        self.assertIsNone(digest)
        self.assertEqual(get.call_count, len(collect_app_info.DOWNLOAD_USER_AGENTS))

    def test_html_from_one_agent_falls_through_but_never_gets_hashed(self):
        payload = b"the real installer"
        get = Mock(
            side_effect=[
                download_response(b"<!DOCTYPE html><html>blocked</html>"),
                download_response(payload),
            ]
        )

        with patch.object(collect_app_info.requests, "get", get):
            digest = collect_app_info.calculate_file_hash("https://example.test/app.dmg")

        self.assertEqual(digest, hashlib.sha256(payload).hexdigest())

    def test_html_from_every_agent_is_refused(self):
        get = Mock(
            side_effect=lambda *a, **kw: download_response(b"<html>blocked</html>")
        )

        with patch.object(collect_app_info.requests, "get", get):
            digest = collect_app_info.calculate_file_hash("https://example.test/app.dmg")

        self.assertIsNone(digest)

    def test_html_content_type_retries_without_reading_the_body(self):
        page = download_response(headers={"Content-Type": "Text/HTML; charset=UTF-8"})
        payload = b"the real installer"
        get = Mock(side_effect=[page, download_response(payload)])

        with patch.object(collect_app_info.requests, "get", get):
            digest = collect_app_info.calculate_file_hash("https://example.test/app.dmg")

        self.assertEqual(digest, hashlib.sha256(payload).hexdigest())
        self.assertEqual(get.call_count, 2)
        page.iter_content.assert_not_called()
        page.close.assert_called_once()

    def test_empty_body_is_refused_after_every_agent(self):
        get = Mock(side_effect=lambda *a, **kw: download_response(b""))

        with patch.object(collect_app_info.requests, "get", get):
            digest = collect_app_info.calculate_file_hash("https://example.test/app.dmg")

        self.assertIsNone(digest)
        self.assertEqual(get.call_count, len(collect_app_info.DOWNLOAD_USER_AGENTS))

    def test_oversized_body_aborts_without_trying_more_agents(self):
        get = Mock(side_effect=lambda *a, **kw: download_response(b"x" * 64))

        with patch.object(collect_app_info, "MAX_DOWNLOAD_BYTES", 8):
            with patch.object(collect_app_info.requests, "get", get):
                digest = collect_app_info.calculate_file_hash(
                    "https://example.test/app.dmg"
                )

        self.assertIsNone(digest)
        self.assertEqual(get.call_count, 1)


class CatalogConsistencyTests(unittest.TestCase):
    def test_teams_detection_uses_the_app_instead_of_the_bundled_updater(self):
        path = Path("Apps/microsoft_teams.json")
        manifest = json.loads((ROOT / path).read_text())
        self.assertEqual(manifest["bundleId"], "com.microsoft.teams2")
        cache = json.loads((ROOT / ".github/data/bundle-id-cache.json").read_text())
        self.assertEqual(cache["apps"]["microsoft_teams"]["bundle_id"], manifest["bundleId"])
        url = "https://formulae.brew.sh/api/cask/microsoft-teams.json"
        payload = dict(name=[manifest["name"]], desc=manifest["description"], homepage=manifest["homepage"],
                       version=manifest["version"], url=manifest["url"], sha256=manifest["sha"],
                       artifacts=[{"uninstall": {"pkgutil": ["com.microsoft.autoupdate2", "com.microsoft.teams2"]}}])
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / path
            output.parent.mkdir()
            output.write_text(json.dumps(manifest))
            session = CountingSession({url: cask_response(payload)})
            with run_collector(directory, [url], session):
                collect_app_info.main()
            self.assertEqual(session.requested, [url])
            self.assertEqual(json.loads(output.read_text())["bundleId"], "com.microsoft.teams2")

    def test_retired_history_survives_collection_and_publication(self):
        """Collection preserves retired files and publication excludes them."""
        publisher_spec = importlib.util.spec_from_file_location(
            "publish_retired_catalog", ROOT / ".github/scripts/publish_catalog.py"
        )
        publisher = importlib.util.module_from_spec(publisher_spec)
        publisher_spec.loader.exec_module(publisher)
        retired = ("cleartext", "debookee", "notchnook")
        before = {token: (ROOT / "Apps" / f"{token}.json").read_bytes() for token in retired}
        with tempfile.TemporaryDirectory() as directory:
            apps = Path(directory) / "Apps"
            apps.mkdir()
            for token, content in before.items():
                (apps / f"{token}.json").write_bytes(content)
            (apps / "healthy.json").write_text(json.dumps({
                "name": "Healthy", "version": "1.0", "homebrew_cask": "healthy", "bundleId": "com.example.healthy",
            }))
            with run_collector(directory, []):
                collect_app_info.main()
                publisher.publish()
            supported = json.loads((Path(directory) / "supported_apps.json").read_text())
            self.assertEqual(set(supported), {"healthy"})
            for token in retired:
                with self.subTest(token=token):
                    self.assertEqual((apps / f"{token}.json").read_bytes(), before[token])
                    self.assertNotIn(token, supported)

    def test_codex_desktop_and_cli_have_distinct_catalog_identities(self):
        desktop_url = "https://formulae.brew.sh/api/cask/codex-app.json"
        cli_url = "https://formulae.brew.sh/api/cask/codex.json"

        self.assertIn(desktop_url, collect_app_info.app_urls)
        self.assertIn(cli_url, collect_app_info.app_urls)
        self.assertEqual(collect_app_info.CASK_NAMES['codex'], 'Codex CLI')
        self.assertNotEqual(collect_app_info.sanitize_filename(collect_app_info.CASK_NAMES['codex']), 'codex')

        codex = json.loads(
            (ROOT / "Apps" / "codex.json").read_text(encoding="utf-8")
        )
        self.assertEqual(codex["homebrew_cask"], "codex-app")

    def test_helium_browser_and_legacy_helium_have_distinct_catalog_identities(self):
        url = "https://formulae.brew.sh/api/cask/helium-browser.json"

        self.assertIn(url, collect_app_info.homebrew_cask_urls)
        name = collect_app_info.CASK_NAMES["helium-browser"]
        self.assertEqual(name, "Helium Browser")
        filename = collect_app_info.sanitize_filename(name)
        self.assertEqual(filename, "helium_browser")
        self.assertNotEqual(filename, "helium")

        helium = json.loads(
            (ROOT / "Apps" / "helium.json").read_text(encoding="utf-8")
        )
        self.assertEqual(helium["homebrew_cask"], "helium")

        session = CountingSession({url: cask_response({
            "name": ["Helium"],
            "version": "1.0",
            "url": "https://example.com/helium.dmg",
            "desc": "Chromium-based browser",
            "homepage": "https://example.com",
        })})
        with patch.object(collect_app_info, "cask_session", session):
            with patch.dict(collect_app_info.cask_cache, clear=True):
                app_info = collect_app_info.get_homebrew_app_info(url)
        self.assertEqual(app_info["name"], "Helium Browser")

    def test_mendeley_is_excluded_from_collection_with_history_retained(self):
        """Keep an explicitly excluded app out of future collection runs."""
        source = "https://formulae.brew.sh/api/cask/mendeley-reference-manager.json"
        for list_name in (
            "app_urls", "homebrew_cask_urls", "pkg_urls",
            "pkg_in_pkg_urls", "pkg_in_dmg_urls",
        ):
            with self.subTest(source_list=list_name):
                self.assertNotIn(source, getattr(collect_app_info, list_name))
        historical = json.loads((ROOT / "Apps/mendeley_reference_manager.json").read_text())
        self.assertTrue(historical["deprecated"])
        self.assertEqual(historical["homebrew_cask"], "mendeley-reference-manager")
        self.assertTrue(historical["deprecation_reason"].startswith("Excluded by request:"))

    def test_visual_paradigm_is_excluded_from_collection_with_history_retained(self):
        source = "https://formulae.brew.sh/api/cask/visual-paradigm.json"
        for list_name in (
            "app_urls", "homebrew_cask_urls", "pkg_urls",
            "pkg_in_pkg_urls", "pkg_in_dmg_urls",
        ):
            with self.subTest(source_list=list_name):
                self.assertNotIn(source, getattr(collect_app_info, list_name))
        historical = json.loads((ROOT / "Apps/visual_paradigm.json").read_text())
        self.assertTrue(historical["deprecated"])
        self.assertEqual(historical["homebrew_cask"], "visual-paradigm")
        self.assertTrue(historical["deprecation_reason"].startswith("Excluded:"))

    def test_supported_catalog_matches_publishable_apps(self):
        publisher_spec = importlib.util.spec_from_file_location(
            "publish_catalog", ROOT / ".github/scripts/publish_catalog.py"
        )
        publisher = importlib.util.module_from_spec(publisher_spec)
        publisher_spec.loader.exec_module(publisher)
        apps = {
            path.stem: json.loads(path.read_text(encoding="utf-8"))
            for path in (ROOT / "Apps").glob("*.json")
        }
        supported = json.loads(
            (ROOT / "supported_apps.json").read_text(encoding="utf-8")
        )
        expected = {
            name
            for name, app_data in apps.items()
            if not app_data.get("deprecated")
            and publisher.valid_bundle_id(app_data)
            and publisher.valid_package(app_data)
        }

        self.assertEqual(set(supported), expected)

        readme = (ROOT / "README.md").read_text(encoding="utf-8")
        badge = re.search(r"Apps_Available-(\d+)-", readme)
        self.assertIsNotNone(badge)
        self.assertEqual(int(badge.group(1)), len(expected))


class DmgVersionVerificationTests(unittest.TestCase):
    APP = {"name": "Tailscale", "version": "1.80.0", "bundleId": "io.tailscale.ipn.macos",
           "url": "https://example.com/tailscale-1.80.0.dmg", "fileName": "tailscale-1.80.0.dmg"}

    def verify(self, found, app=None, existing="1.79.0", hdiutil="/usr/bin/hdiutil"):
        reader = Mock(return_value=found)
        with patch.object(collect_app_info.shutil, "which", return_value=hdiutil), \
                patch.object(collect_app_info, "read_dmg_bundle_version", reader), \
                contextlib.redirect_stdout(io.StringIO()):
            collect_app_info.verify_dmg_bundle_version(dict(app or self.APP), existing)
        return reader

    def test_matching_version_passes(self):
        self.verify("1.80.0").assert_called_once_with(self.APP["url"], self.APP["bundleId"])

    def test_mismatched_version_is_refused(self):
        with self.assertRaisesRegex(RuntimeError, "3.9.0.88839"):
            self.verify("3.9.0.88839")

    def test_unreadable_version_does_not_block(self):
        self.verify(None).assert_called_once()

    def test_unchanged_version_downloads_nothing(self):
        self.verify("other", existing="1.80.0").assert_not_called()

    def test_runner_without_hdiutil_downloads_nothing(self):
        self.verify("other", hdiutil=None).assert_not_called()

    def test_non_dmg_downloads_nothing(self):
        self.verify("other", app=dict(self.APP, fileName="tailscale.zip")).assert_not_called()

    def test_bundle_lookup_ignores_symlinked_applications_folder(self):
        def app(root, name, bundle_id, version):
            contents = root / name / "Contents"
            contents.mkdir(parents=True)
            with open(contents / "Info.plist", "wb") as f:
                collect_app_info.plistlib.dump(
                    {"CFBundleIdentifier": bundle_id, "CFBundleShortVersionString": version}, f)

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            mount, installed = root / "mount", root / "installed"
            mount.mkdir()
            installed.mkdir()
            app(installed, "Tailscale.app", "io.tailscale.ipn.macos", "0.1")
            (mount / "Applications").symlink_to(installed)
            self.assertIsNone(collect_app_info._bundle_version_in(mount, "io.tailscale.ipn.macos"))
            app(mount / "Tailscale", "Tailscale.app", "io.tailscale.ipn.macos", "1.80.0")
            self.assertEqual(collect_app_info._bundle_version_in(mount, "io.tailscale.ipn.macos"), "1.80.0")

    def test_mismatch_keeps_existing_entry_and_records_failure(self):
        url = "https://formulae.brew.sh/api/cask/tailscale.json"
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory) / "Apps"
            folder.mkdir()
            path = folder / "tailscale.json"
            original = b'{"name":"Tailscale","version":"1.79.0","homebrew_cask":"tailscale"}\n'
            path.write_bytes(original)
            with run_collector(directory, [url]):
                with patch.object(collect_app_info.shutil, "which", return_value="/usr/bin/hdiutil"), \
                        patch.object(collect_app_info, "read_dmg_bundle_version", Mock(return_value="1.80.0.1")):
                    collect_app_info.main()
            self.assertEqual(path.read_bytes(), original)
        self.assertEqual(collect_app_info.collection_failures, [{"cask": "tailscale", "stage": "collection"}])


if __name__ == "__main__":
    unittest.main()
