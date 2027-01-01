import ast
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest
from unittest.mock import MagicMock, patch

from test_collect_app_info import CountingSession, cask_response, collect_app_info, run_collector

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / '.github/scripts'
sys.path.insert(0, str(SCRIPTS))
import publish_app_package
import publish_catalog
import reuse_cached_package
from publish_app_package import EXPECTED_IDS


class VendorPackageTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        (self.root / 'Apps').mkdir()
        (self.root / '.github').symlink_to(ROOT / '.github')
        self.payload = self.root / 'expanded'
        self.app('H.app', 'helper.id')

    def app(self, name, identifier, version='1'):
        contents = self.payload / name / 'Contents'
        contents.mkdir(parents=True)
        info = {'CFBundleIdentifier': identifier}
        if version is not None:
            info['CFBundleShortVersionString'] = version
        (contents / 'Info.plist').write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_BINARY))

    def build(self, key, expected=None, expand=True, source="dmg", error=None):
        # Exercise the actual publication and cleanup block twice under errexit.
        workflow = (ROOT / '.github/workflows/build-app-packages.yml').read_text()
        helpers = workflow[workflow.index('          extract_bundle_id_from_plist()'):
                           workflow.index('          # A build cannot safely')]
        extraction = '                  extracted_bundle_id=$(extract_bundle_id_from_pkg'
        if source == 'dmg':
            start = workflow.index('              pkg_in_dmg_error=""')
            end = workflow.index('            else\n              # Download app\n', start)
        elif source == 'outer':
            start = workflow.index(extraction)
            end = workflow.index('\n                else\n', start)
        else:
            start = workflow.rindex(extraction)
            end = workflow.index('\n                else\n', start)
        original = b'{"url":"vendor","bundleId":"old.id","version":"1"}'
        path = self.root / 'Apps' / f'{key}.json'
        path.write_bytes(original)
        (path.parent / 'next.json').write_bytes(original)
        self.app('next-payload/Payload/Applications/Next.app', 'org.example.next')
        next_pkg = 'if [[ "$2" == next_1.pkg ]]; then cp -R expanded/next-payload "$3"; exit $?; fi\n'
        for command, body in {
            'pkgutil': next_pkg + ('cp -R expanded "$3"' if expand else 'exit 1'),
            'plutil': 'echo helper.id',
            'az': 'echo "$@" >> uploads',
        }.items():
            executable = self.root / command
            executable.write_text('#!/bin/bash\n' + body + '\n')
            executable.chmod(0o755)
        script = helpers + """
          WORKSPACE_DIR=$PWD
          version=1
          xar() { return 0; }
          hdiutil() { echo "$@" >> mounts; }
          delete_superseded_blobs() { :; }
          for app_name in "$1" next; do
            json_path="Apps/$app_name.json"
            download_path="vendor-$app_name"
            temp_dir="${app_name}_extracted"
            case "$2" in
              dmg)
                mkdir "${download_path}_mount"
                pkg_file="${download_path}_mount/input.pkg"
                touch "$pkg_file" "$download_path.dmg" ;;
              outer)
                mkdir "$temp_dir"
                touch "$download_path.pkg" "${app_name}_1.pkg" ;;
              archive)
                mkdir "$temp_dir"
                touch "${app_name}_1.pkg" ;;
            esac
        """ + workflow[start:end] + """
          done
          echo "${FAILED_APPS[*]}" > failed
          echo "${ERROR_LOG[*]}" > errors
        """
        env = dict(os.environ, PATH=f'{self.root}:{Path(sys.executable).parent}:{os.environ["PATH"]}')
        result = subprocess.run(['bash', '-ec', script, 'test', key, source], cwd=self.root,
                                env=env, check=True, capture_output=True, text=True)
        if source == 'dmg':
            self.assertEqual((self.root / 'mounts').read_text().count('detach'), 2)
            self.assertFalse(list(self.root.glob('*_mount')))
        self.assertFalse(list(self.root.glob('vendor-' + key + '.*')))
        self.assertFalse((self.root / (key + '_extracted')).exists())
        self.assertNotIn('Traceback', result.stderr)
        uploads = (self.root / 'uploads').read_text()
        self.assertIn('next_1.pkg', uploads)
        if expected:
            self.assertEqual(json.loads(path.read_text())['bundleId'], expected)
            self.assertIn(key + '_1.pkg', uploads)
        else:
            self.assertEqual(path.read_bytes(), original)
            self.assertIn(error or 'Cannot verify package bundle ID for ' + key, result.stderr)
            self.assertNotIn(key + '_1.pkg', uploads)
            self.assertEqual((self.root / 'failed').read_text().strip(), key)
            self.assertIn(key + ':', (self.root / 'errors').read_text())

    def test_version_gate_before_upload(self):
        manifest = self.root / 'Apps/blurscreen.json'
        package = self.root / 'input.pkg'
        package.touch()
        for version in ('0', '2', '1.0', '1 ', 1, ['1'], '1\r\n::error::x##[warning]'):
            with self.subTest(version=version):
                original = b'{"version":"1","url":"vendor"}'
                manifest.write_bytes(original)
                shutil.rmtree(self.payload / 'Payload/Applications/Main.app', ignore_errors=True)
                self.app('Payload/Applications/Main.app', EXPECTED_IDS['blurscreen'], version)
                with patch.object(subprocess, 'run', side_effect=self.expand) as run:
                    with self.assertRaises(publish_app_package.VerificationError) as error:
                        publish_app_package.publish(package, manifest, '')
                    run.assert_called_once()
                message = str(error.exception)
                self.assertIn('blurscreen', message)
                self.assertIn('catalog', message)
                self.assertIn('package', message)
                self.assertEqual(len(message.splitlines()), 1)
                self.assertNotIn('::', message)
                self.assertNotIn('##[', message)
                self.assertEqual(manifest.read_bytes(), original)

    def expand(self, command, **kwargs):
        self.assertEqual(command[0], 'pkgutil')
        shutil.copytree(self.payload, command[-1])

    def test_missing_short_version(self):
        self.app('Payload/Applications/Main.app', EXPECTED_IDS['blurscreen'], None)
        self.build('blurscreen', error='catalog "1", package <missing>')

    def test_empty_short_version(self):
        self.app('Payload/Applications/Main.app', EXPECTED_IDS['blurscreen'], '')
        self.build('blurscreen', error='catalog "1", package ""')

    def test_version_prefix_is_not_equal(self):
        for catalog, package in [('2.10.26', '2.10'), ('2.10', '2.10.26')]:
            with self.subTest(catalog=catalog):
                self.app('Payload/Applications/Main.app', EXPECTED_IDS['blurscreen'], package)
                with patch.object(subprocess, 'run', side_effect=self.expand):
                    with self.assertRaisesRegex(publish_app_package.VerificationError, 'Cannot verify version'):
                        publish_app_package.verify('blurscreen', 'input.pkg', {'version': catalog})
                shutil.rmtree(self.payload / 'Payload')

    def test_non_string_id_blocks_matching_app(self):
        self.app('Payload/Applications/Main.app', EXPECTED_IDS['blurscreen'])
        self.app('Payload/Applications/Bad.app', 42)
        self.build('blurscreen')

    def test_scripts_copy_is_not_installed(self):
        self.app('Scripts/BlurScreen.app', EXPECTED_IDS['blurscreen'])
        self.build('blurscreen')

    def test_scripts_copy_cannot_override_payload(self):
        self.app('Scripts/Payload/BlurScreen.app', EXPECTED_IDS['blurscreen'], '2')
        self.app('Scripts/BlurScreen.app', EXPECTED_IDS['blurscreen'], '2')
        self.app('Payload/Applications/BlurScreen.app', EXPECTED_IDS['blurscreen'])
        (self.payload / 'PackageInfo').write_text('<pkg-info install-location="/"/>')
        self.build('blurscreen', EXPECTED_IDS['blurscreen'])

    def test_missing_install_location_defaults_to_root(self):
        self.app('Payload/Applications/BlurScreen.app', EXPECTED_IDS['blurscreen'])
        (self.payload / 'PackageInfo').write_text('<pkg-info/>')
        self.build('blurscreen', EXPECTED_IDS['blurscreen'])

    def test_empty_install_location_is_invalid(self):
        self.app('Payload/Applications/BlurScreen.app', EXPECTED_IDS['blurscreen'])
        (self.payload / 'PackageInfo').write_text('<pkg-info install-location=""/>')
        self.build('blurscreen')

    @unittest.skipUnless(shutil.which('pkgbuild') and shutil.which('pkgutil'), 'requires macOS package tools')
    def test_pkgbuild_default_install_location(self):
        self.app('root/Applications/Fixture.app', EXPECTED_IDS['blurscreen'])
        package = self.root / 'fixture.pkg'
        subprocess.run(['pkgbuild', '--root', self.payload / 'root', '--identifier',
                        'test.fixture', '--version', '1', package], check=True, stdout=subprocess.PIPE)
        self.assertEqual(publish_app_package.verify('blurscreen', package, {'version': '1'}), '1')

    def test_component_names_need_no_extension(self):
        for name in ('foo', 'Bar.PKG'):
            with self.subTest(name=name):
                self.app(f'{name}/Payload/BlurScreen.app', EXPECTED_IDS['blurscreen'])
                (self.payload / name / 'PackageInfo').write_text('<pkg-info install-location="/Applications"/>')
                with patch.object(subprocess, 'run', side_effect=self.expand):
                    self.assertEqual(publish_app_package.verify('blurscreen', 'input.pkg'), '1')
                shutil.rmtree(self.payload / name)

    def test_imitation_components_are_ignored(self):
        component = self.payload / 'Outer.pkg'
        (component / 'Payload').mkdir(parents=True)
        (component / 'PackageInfo').write_text('<pkg-info install-location="/"/>')
        for folder in ('Scripts', 'Resources', 'Payload', 'Wrapper'):
            with self.subTest(folder=folder):
                fake = component / folder / 'Fake.pkg'
                if folder in ('Scripts', 'Resources'):
                    (fake.parent / 'Payload').mkdir(parents=True)
                    (fake.parent / 'PackageInfo').write_text('<pkg-info install-location="/"/>')
                self.app(fake / 'Payload/BlurScreen.app', EXPECTED_IDS['blurscreen'])
                (fake / 'PackageInfo').write_text('<pkg-info install-location="/Applications"/>')
                matches = list(publish_app_package.app_versions(self.payload, EXPECTED_IDS['blurscreen']))
                shutil.rmtree(fake)
                self.assertEqual(matches, [])

    def test_package_info_symlink_is_refused(self):
        self.app('Payload/Applications/BlurScreen.app', EXPECTED_IDS['blurscreen'])
        (self.payload / 'target').write_text('<pkg-info install-location="/"/>')
        (self.payload / 'PackageInfo').symlink_to('target')
        with self.assertRaisesRegex(ValueError, 'PackageInfo symlink'):
            list(publish_app_package.app_versions(self.payload, EXPECTED_IDS['blurscreen']))

    def test_relative_component_location(self):
        self.app('Payload/BlurScreen.app', EXPECTED_IDS['blurscreen'])
        (self.payload / 'PackageInfo').write_text('<pkg-info install-location="../Applications"/>')
        self.build('blurscreen')

    def test_relative_app_location(self):
        self.app('Payload', EXPECTED_IDS['blurscreen'])
        (self.payload / 'PackageInfo').write_text('<pkg-info install-location="relative/BlurScreen.app"/>')
        self.build('blurscreen')

    def test_parent_traversal_in_absolute_location(self):
        self.app('Payload/BlurScreen.app', EXPECTED_IDS['blurscreen'])
        (self.payload / 'PackageInfo').write_text('<pkg-info install-location="/tmp/../Applications"/>')
        self.build('blurscreen')

    def test_duplicate_id_requires_one_installed_app(self):
        key = 'blurscreen'
        for component, version in [('Copy', '1'), ('Main', '2')]:
            self.app(f'{component}.pkg/Payload/Client.app', EXPECTED_IDS[key], version)
        self.app('Main.pkg/Payload/Client.app/Contents/Other.app', EXPECTED_IDS[key])
        with patch.object(subprocess, 'run', side_effect=self.expand):
            for main, copy in [('/Applications', '/Library'), ('/Applications', '/Applications'),
                               ('/Library', '/Library'), ('', '/Applications')]:
                with self.subTest(main=main, copy=copy):
                    for component, location in [('Main', main), ('Copy', copy)]:
                        (self.payload / f'{component}.pkg/PackageInfo').write_text(
                            f'<pkg-info install-location="{location}"/>')
                    if main == '/Applications' and copy == '/Library':
                        self.assertEqual(publish_app_package.verify(key, 'input.pkg'), '2')
                    else:
                        reason = 'no unique main app' if main else 'Cannot verify package bundle ID'
                        with self.assertRaisesRegex(publish_app_package.VerificationError, reason):
                            publish_app_package.verify(key, 'input.pkg')

    def test_omnissa_ignores_optional_preview(self):
        key = 'omnissa_horizon_client'
        for name, version in [('Omnissa Horizon Client Next', '1.0'), ('Omnissa Horizon Client', '8.20.1')]:
            self.app(f'{name}.pkg/Payload/{name}.app', EXPECTED_IDS[key], version)
            (self.payload / f'{name}.pkg/PackageInfo').write_text(
                '<pkg-info install-location="/Applications"/>')
        with patch.object(subprocess, 'run', side_effect=self.expand):
            self.assertEqual(publish_app_package.verify(key, 'input.pkg'), '8.20.1')
            shutil.rmtree(self.payload / 'Omnissa Horizon Client.pkg')
            with self.assertRaisesRegex(publish_app_package.VerificationError,
                                        'reviewed main app /Applications/Omnissa Horizon Client.app is missing'):
                publish_app_package.verify(key, 'input.pkg')

    def test_version_failure_continues_workflow(self):
        self.app('Payload/Applications/BlurScreen.app', EXPECTED_IDS['blurscreen'], '2')
        self.build('blurscreen', error='Cannot verify version for blurscreen: catalog "1", package "2"')

    def test_short_helper_loses_to_nested_component(self):
        self.app('Distribution.pkg/Keychain.pkg/Payload/GPG Keychain.app', 'org.gpgtools.gpgkeychain')
        (self.payload / 'Distribution.pkg/Payload').mkdir()
        for component in ('Distribution.pkg', 'Distribution.pkg/Keychain.pkg'):
            (self.payload / component / 'PackageInfo').write_text('<pkg-info install-location="/"/>')
        self.build('gpg_suite', 'org.gpgtools.gpgkeychain')

    def test_component_installed_at_app_root(self):
        self.app('Setup.pkg/Payload', 'com.jabra.directonline')
        (self.payload / 'Setup.pkg/PackageInfo').write_text(
            '<pkg-info install-location="/Applications/Jabra Direct.app"/>')
        self.build('jabra_direct', 'com.jabra.directonline')

    def test_component_installed_below_app_root_is_not_an_app(self):
        self.app('Setup.pkg/Payload', 'com.jabra.directonline')
        (self.payload / 'Setup.pkg/PackageInfo').write_text(
            '<pkg-info install-location="/Applications/Jabra Direct.app/Contents/Resources"/>')
        self.build('jabra_direct')

    def test_invalid_nested_plist_after_matching_app_blocks_publication(self):
        # os.walk visits the matching Contents before descending into Helpers.
        self.app('Payload/Applications/Main.app', EXPECTED_IDS['blurscreen'])
        helper = self.payload / 'Payload/Applications/Main.app/Contents/Helpers/Bad.app/Contents'
        helper.mkdir(parents=True)
        (helper / 'Info.plist').write_bytes(b'invalid plist')
        self.build('blurscreen')

    def test_missing_expected_app(self):
        self.build('blurscreen')

    def test_outer_pkg_failure(self):
        self.build('blurscreen', source='outer')

    def test_archive_failure(self):
        self.build('simplysign_desktop', source='archive')

    def test_expansion_failure(self):
        self.build('adobe_acrobat_reader', expand=False)

    def test_corrected_manifests_pin_exact_payload_evidence(self):
        overrides = json.loads((ROOT / '.github/data/bundle-id-overrides.json').read_text())['overrides']
        cache = json.loads((ROOT / '.github/data/bundle-id-cache.json').read_text())['apps']
        for key, app, identifier in [
                ('amazon_workspaces', 'WorkSpaces.app', 'com.amazon.workspaces'),
                ('battery', 'battery.app', 'co.palokaj.battery'),
                ('stillcolor', 'Stillcolor.app', 'com.makkuk.Stillcolor'),
                ('wordservice', 'WordService.app', 'org.grunenberg.WordService'),
                ('notesollama', 'NotesOllama.app', 'app.smallest.NotesOllama'),
                ('castr', 'Castr.app', 'com.todesktop.210610elr9v3cm6'),
                ('copilot_for_xcode', 'Copilot for Xcode.app', 'com.intii.CopilotForXcode'),
                ('locationsimulator', 'LocationSimulator.app', 'de.davidklopp.locationsimulator'),
                ('medis', 'Medis.app', 'li.zihua.medis2'),
                ('grids', 'Grids.app', 'com.thinktimecreations.Grids'),
                ('overflow', 'Overflow 3.app', 'com.stuntsoftware.Overflow3'),
                ('memory_tracker_by_timely', 'Memory.app', 'com.timeapp.devlpmp.Timely-Mac-Tracker'),
                ('prizmo', 'Prizmo.app', 'com.creaceed.prizmo2'),
                ('scrivener', 'Scrivener.app', 'com.literatureandlatte.scrivener3'),
                ('subethaedit', 'SubEthaEdit.app', 'de.codingmonkeys.SubEthaEdit.MacFULL'),
                ('the_unarchiver', 'The Unarchiver.app', 'com.macpaw.site.theunarchiver'),
                ('tripmode', 'TripMode.app', 'ch.tripmode.TripMode'),
                ('iconjar', 'IconJar.app', 'com.iconjar.iconjar2')]:
            data = json.loads((ROOT / 'Apps' / (key + '.json')).read_text())
            self.assertEqual(overrides[key], identifier)
            self.assertEqual(cache[key]['bundle_id'], identifier)
            self.app('Payload/Applications/' + app, identifier, data['version'])
            with patch.object(subprocess, 'run', side_effect=self.expand):
                identity = publish_app_package.inspect_identity(key, 'input.pkg', data)
            self.assertEqual(data['bundleIdEvidence'], dict(identity, inspector='pkgutil-v1',
                             artifactSha256=data['sha'], url=data['url']))

    def test_reviewed_application_in_multi_app_payload(self):
        for key, path, other, identifier in [
                ('adobe_acrobat_pro_dc', 'Applications/Adobe Acrobat Next Pro/Adobe Acrobat.app',
                 'Library/PDF Services/Save as Adobe PDF.app', 'com.adobe.Automator.Save-as-Adobe-PDF'),
                ('aws_client_vpn', 'Applications/AWS VPN Client/AWS VPN Client.app',
                 'Applications/AWS VPN Client/Uninstall AWS VPN Client.app', 'com.amazonaws.Uninstall-AWS-VPN-Client'),
                ('crashplan', 'Applications/CrashPlan.app',
                 'Library/Application Support/CrashPlan/Uninstall.app', 'com.crashplan.uninstaller'),
                ('fontagent', 'Applications/FontAgent 10/FontAgent.app',
                 'Applications/FontAgent 10/Uninstaller.app', 'com.insidersoftware.v9.uninstaller'),
                ('freefilesync', 'Applications/FreeFileSync.app',
                 'Applications/RealTimeSync.app', 'org.freefilesync.RealTimeSync'),
                ('nota_gyazo_gif', 'Applications/Gyazo.app', 'Applications/Gyazo Video.app', 'com.gyazo.gif'),
                ('wacom_tablet', 'Applications/Wacom Tablet.localized/Wacom Center.app',
                 'Library/PrivilegedHelperTools/Wacom_IOManager.app', 'com.wacom.IOManager'),
                ('monotype_desktop_app', 'Applications/Monotype Fonts/Application/Monotype Fonts.app',
                 'Applications/Monotype Fonts/.Components/Manager/Monotype Fonts Manager.app',
                 'com.monotype.uninstaller')]:
            data = json.loads((ROOT / 'Apps' / (key + '.json')).read_text())
            self.app('Payload/' + other, identifier, data['version'])
            with patch.object(subprocess, 'run', side_effect=self.expand):
                with self.assertRaises(publish_app_package.VerificationError):
                    publish_app_package.inspect_identity(key, 'input.pkg', data)
                self.app('Payload/' + path, data['bundleId'], data['version'])
                identity = publish_app_package.inspect_identity(key, 'input.pkg', data)
            self.assertEqual(identity['installPath'], '/' + path)
            self.assertEqual(data['bundleIdEvidence'], dict(identity, inspector='pkgutil-v1',
                             artifactSha256=data['sha'], url=data['url']))

    def test_vagrant_requires_referenced_component_and_matching_version(self):
        data = json.loads((ROOT / 'Apps/vagrant.json').read_text())
        metadata = self.payload / 'core.pkg/PackageInfo'
        metadata.parent.mkdir()
        metadata.write_text(f'<pkg-info identifier="com.vagrant.vagrant" version="{data["version"]}"/>')
        distribution = self.payload / 'Distribution'
        with patch.object(subprocess, 'run', side_effect=self.expand):
            for reference in ('other.pkg', 'core.pkg'):
                distribution.write_text(f'<installer-gui-script><pkg-ref id="com.vagrant.vagrant">#{reference}</pkg-ref></installer-gui-script>')
                if reference == 'other.pkg':
                    with self.assertRaises(publish_app_package.VerificationError):
                        publish_app_package.inspect_identity('vagrant', 'input.pkg', data)
            identity = publish_app_package.inspect_identity('vagrant', 'input.pkg', data)
            self.assertEqual(data['bundleIdEvidence'], dict(identity, inspector='pkgutil-v1',
                             artifactSha256=data['sha'], url=data['url']))
            for changed in [dict(data, version='0'), dict(data, bundleId='other.id')]:
                with self.assertRaises(publish_app_package.VerificationError):
                    publish_app_package.inspect_identity('vagrant', 'input.pkg', changed)

    def test_installer_only_oversight_is_withdrawn_until_rebuilt(self):
        manifest = json.loads((ROOT / 'Apps/oversight.json').read_text())
        self.assertTrue(manifest['deprecated'])
        self.assertEqual(collect_app_info.WITHDRAWN_CASKS['oversight'], manifest['deprecation_reason'])
        self.assertNotIn('oversight', json.loads((ROOT / 'supported_apps.json').read_text()))
        self.app('Payload/Applications/OverSight Installer.app', 'com.objective-see.oversight.installer')
        with patch.object(subprocess, 'run', side_effect=self.expand):
            with self.assertRaisesRegex(publish_app_package.VerificationError, 'installer'):
                publish_app_package.inspect_identity('oversight', 'input.pkg', manifest)

    def test_native_plist_conversion_preserves_the_original_file(self):
        self.app('Payload/Applications/Grids.app', EXPECTED_IDS['grids'])
        info = self.payload / 'Payload/Applications/Grids.app/Contents/Info.plist'
        original = b'{ CFBundleIdentifier = "com.thinktimecreations.Grids"; }'
        info.write_bytes(original)
        converted = plistlib.dumps({'CFBundleIdentifier': EXPECTED_IDS['grids']})
        with patch.object(subprocess, 'run', return_value=MagicMock(stdout=converted)) as native:
            self.assertEqual(list(publish_app_package.app_versions(self.payload, None)),
                             [(Path('/Applications/Grids.app'), EXPECTED_IDS['grids'], None)])
        self.assertEqual(native.call_args.args[0], ['/usr/bin/plutil', '-convert', 'xml1', '-o', '-', info])
        self.assertEqual(info.read_bytes(), original)

    def test_withdrawn_packages_are_not_offered_for_installation(self):
        supported = json.loads((ROOT / 'supported_apps.json').read_text())
        state = json.loads((ROOT / 'catalog-sync.json').read_text())
        self.assertEqual(state['appCount'], len(supported))
        for key in """
            appgate_sdp_client_for_macos clickshare crossover devtoys elan etrecheck
            freemacsoft_appcleaner istats_menus jump_desktop mailmate oversight paintbrush
            parallels_client philips_hue_sync plex plex_htpc plistedit_pro private_internet_access
            chrome_remote_desktop github_desktop google_drive logitech_g_hub malwarebytes_for_mac
            mimecast_for_mac mitmproxy plex_media_server positron stellarium twingate
            sublime_merge sublime_text syncmate tabula vpn_tracker_365 wezterm
        """.split():
            data = json.loads((ROOT / 'Apps' / (key + '.json')).read_text())
            self.assertEqual(data['deprecation_reason'], collect_app_info.WITHDRAWN_CASKS[data['homebrew_cask']])
            self.assertTrue(data['deprecated'])
            self.assertNotIn(key, supported)
            self.assertIn({'app': key, 'name': data['name']}, state['withdrawnApps'])

    def test_receipt_only_and_bootstrap_recipes(self):
        info = self.payload / 'PackageInfo'
        for key in ('1password_cli', 'android_sdk_commandline_tools', 'android_sdk_platformtools',
                    'azure_cli', 'codex_cli', 'git_gui', 'github_copilot_cli', 'sentinel',
                    'logitech_options'):
            data = json.loads((ROOT / 'Apps' / (key + '.json')).read_text())
            receipt = data.get('packageIdentifier')
            if key == 'logitech_options':
                receipt = 'com.intunebrew.logitech_options'
                self.app('Payload/usr/local/lib/intunebrew/logitech_options/logioptionsplus_installer.app',
                         'com.logi.optionsplus.installer', 'different-bootstrap-version')
            with self.subTest(key=key), patch.object(subprocess, 'run', side_effect=self.expand):
                info.unlink(missing_ok=True)
                with self.assertRaises(publish_app_package.VerificationError):
                    publish_app_package.inspect_identity(key, 'input.pkg', data)
                for attrs in [f'identifier="{receipt}"', f'identifier="{receipt}" version=""',
                              f'identifier="{receipt}" version="1.0"', f'version="{data["version"]}"',
                              f'identifier="wrong" version="{data["version"]}"']:
                    info.write_text(f'<pkg-info {attrs}/>')
                    with self.assertRaises(publish_app_package.VerificationError):
                        publish_app_package.inspect_identity(key, 'input.pkg', data)
                info.write_text(f'<other identifier="{receipt}" version="{data["version"]}"/>')
                with self.assertRaises(publish_app_package.VerificationError):
                    publish_app_package.inspect_identity(key, 'input.pkg', data)
                info.write_text(f'<pkg-info identifier="{receipt}" version="{data["version"]}"/>')
                wrong = dict(data, packaging_recipe='wrong') if key == 'logitech_options' else dict(
                    data, packageIdentifier='wrong')
                with self.assertRaises(publish_app_package.VerificationError):
                    publish_app_package.inspect_identity(key, 'input.pkg', wrong)
                identity = publish_app_package.inspect_identity(key, 'input.pkg', data)
                self.assertEqual(identity['packageVersion'], data['version'])
                self.assertEqual(data['bundleIdEvidence'], dict(identity, inspector='pkgutil-v1',
                                 artifactSha256=data['sha'], url=data['url']))
                with self.assertRaises(publish_app_package.VerificationError):
                    publish_app_package.inspect_identity(key, 'input.pkg', dict(data, version=None))

    @unittest.skipUnless(shutil.which('pkgbuild') and shutil.which('pkgutil'), 'requires macOS package tools')
    def test_real_cli_receipt_version_checked_after_checksum(self):
        from audit_package_identity import audit
        data = json.loads((ROOT / 'Apps/azure_cli.json').read_text())
        package = self.root / data['fileName']
        payload = self.root / 'cli'
        payload.mkdir()
        (payload / 'az').write_text('fixture')
        for version in ('1.0', data['version']):
            subprocess.run(['pkgbuild', '--root', payload, '--identifier', data['packageIdentifier'],
                            '--version', version, package], check=True, stdout=subprocess.PIPE)
            data['sha'] = hashlib.sha256(package.read_bytes()).hexdigest()
            data['url'] = publish_app_package.PACKAGE_ROOT + f'packages/{data["sha"]}/{package.name}'
            if version == data['version']:
                self.assertEqual(audit(Path('azure_cli.json'), data, self.root)['packageVersion'], version)
            else:
                with self.assertRaisesRegex(publish_app_package.VerificationError, 'Cannot verify version'):
                    audit(Path('azure_cli.json'), data, self.root)

    def test_main_app_cannot_replace_cli_receipt(self):
        data = json.loads((ROOT / 'Apps/azure_cli.json').read_text())
        self.app('Payload/Applications/Azure.app', data['bundleId'], data['version'])
        with patch.object(subprocess, 'run', side_effect=self.expand):
            with self.assertRaises(publish_app_package.VerificationError):
                publish_app_package.inspect_identity('azure_cli', 'input.pkg', data)
        previous = dict(data)
        app = dict(bundleId=data['bundleId'], appName='Azure.app',
                   installPath='/Applications/Azure.app', appVersion=data['version'])
        publish_app_package.record_identity(previous, app, data['url'], data['sha'])
        self.assertFalse(reuse_cached_package.reusable_app_evidence(data, previous, 'azure_cli', data['url']))

    def test_unlisted_uses_payload_and_ignores_nested_helpers(self):
        self.app('Payload/Applications/Long Name.app', 'main.id')
        self.app('Payload/Applications/Long Name.app/Contents/Helper.app', 'helper.id')
        self.build('unlisted', 'main.id')

    def test_unlisted_requires_explicit_choice_for_multiple_apps(self):
        self.app('Payload/Applications/Long Name.app', 'main.id')
        self.app('Payload/Applications/H.app', 'helper.id')
        self.build('unlisted', error='2 main apps require a reviewed selection')

    def test_unlisted_requires_matching_version_before_publish(self):
        self.app('Payload/Applications/Example.app', 'org.example.app', '0.9')
        self.build('unlisted', error='Cannot verify version for unlisted')

    def test_unlisted_wrong_version_refused_on_cache_hit_and_audit(self):
        from audit_package_identity import audit
        self.app('Payload/Applications/Example.app', 'org.example.app', '0.9')
        package = self.root / 'example_1.pkg'
        raw = b'xar!' + b'0' * 64
        package.write_bytes(raw)
        url = publish_app_package.PACKAGE_ROOT + package.name
        data = dict(fileName=package.name, version='1', bundleId='org.example.app',
                    url=url, sha=hashlib.sha256(raw).hexdigest())
        session = MagicMock()
        session.get.return_value.__enter__.return_value.iter_content.return_value = [raw]
        with patch.object(subprocess, 'run', side_effect=self.expand):
            with self.assertRaisesRegex(publish_app_package.VerificationError, 'Cannot verify version'):
                audit(self.root / 'example.json', data, self.root)
            with self.assertRaisesRegex(publish_app_package.VerificationError, 'Cannot verify version'):
                reuse_cached_package.update_cached_package(data, data, url, session)

    def test_cache_requires_matching_previous_and_collected_ids(self):
        key = 'blurscreen'
        filename = 'blurscreen_1.pkg'
        good = dict(version='1', fileName=filename, sha='a' * 64, type='pkg_in_pkg',
                    url=reuse_cached_package.PACKAGE_ROOT + filename, vendor_url='vendor',
                    homebrew_cask=key, bundleId='com.sanskar.blurscreen')
        bad = dict(good, bundleId='com.blurscreen')
        select = reuse_cached_package.published_package_url
        self.assertIsNone(select(bad, bad, key))
        self.assertIsNone(select(bad, good, key))
        self.assertIsNone(select(good, bad, key))
        self.assertEqual(select(good, good, key), good['url'])

    def test_bundle_updater_skips_exactly_the_reviewed_apps(self):
        script = (SCRIPTS / 'update-bundle-ids.js').read_text()
        keys = script.split('const REVIEWED_PKG_APPS = new Set(', 1)[1].split(');', 1)[0]
        self.assertCountEqual(ast.literal_eval(keys), EXPECTED_IDS.keys())

    def test_verify_only_never_uploads(self):
        self.app('Payload/Applications/BlurScreen.app', 'com.sanskar.blurscreen')
        for tool, body in [('pkgutil', 'cp -R expanded "$3"'), ('az', 'touch uploaded')]:
            executable = self.root / tool
            executable.write_text('#!/bin/bash\n' + body + '\n')
            executable.chmod(0o755)
        package = self.root / 'input.pkg'
        package.touch()
        manifest = self.root / 'Apps/blurscreen.json'
        manifest.write_text('{"version":"2"}')
        for key, extra, status in [('blurscreen', [], 0), ('jabra_direct', [], 1),
                                   ('blurscreen', [manifest], 1)]:
            result = subprocess.run([sys.executable, SCRIPTS / 'publish_app_package.py',
                                     '--verify-only', key, package, *extra], cwd=self.root, capture_output=True,
                                    text=True, env=dict(os.environ, PATH=f'{self.root}:/bin:/usr/bin'))
            self.assertEqual(result.returncode, status, result.stderr)
            if extra:
                self.assertIn('catalog', result.stderr)
                self.assertIn('2', result.stderr)
                self.assertIn('1', result.stderr)
                self.assertEqual(manifest.read_text(), '{"version":"2"}')
            else:
                self.assertIn(EXPECTED_IDS[key], result.stderr if status else result.stdout)
                if not status:
                    self.assertIn('1', result.stdout)
            self.assertFalse((self.root / 'uploaded').exists())

    def test_force_recheck_cannot_replace_verified_id(self):
        scripts = self.root / 'fixture/.github/scripts'
        scripts.mkdir(parents=True)
        shutil.copy(SCRIPTS / 'update-bundle-ids.js', scripts)
        data = scripts.parent / 'data'
        data.mkdir()
        overrides = data / 'bundle-id-overrides.json'
        overrides.write_text(json.dumps({'overrides': {'blurscreen': 'wrong.id'}}))
        manifest = self.root / 'fixture/Apps/blurscreen.json'
        manifest.parent.mkdir()
        original = b'{"name":"BlurScreen","bundleId":"com.sanskar.blurscreen"}'
        manifest.write_bytes(original)
        subprocess.run(['node', scripts / 'update-bundle-ids.js'], check=True,
                       env={'PATH': os.environ['PATH'], 'FORCE_RECHECK': 'true'}, stdout=subprocess.PIPE)
        self.assertTrue((data / 'unknown-apps.json').exists())
        self.assertEqual(manifest.read_bytes(), original)

    def test_active_reviewed_entries_already_have_the_expected_id(self):
        for key, expected in EXPECTED_IDS.items():
            entry = json.loads((ROOT / 'Apps' / f'{key}.json').read_text())
            if collect_app_info.source_token(entry) not in collect_app_info.WITHDRAWN_CASKS:
                self.assertEqual(entry['bundleId'], expected, key)

    def test_reenable_reuse_rebuild_and_failed_rebuild(self):
        # Run one of each in the same snapshot so the failure must be isolated.
        reuse, rebuild, fail = 'adobe_acrobat_reader', 'blurscreen', 'jabra_direct'
        prior, responses = {}, {}
        sources = {'pkg_in_pkg': [], 'pkg_in_dmg': []}
        wrong = 'wrong.helper.id'
        for key in (reuse, rebuild, fail):
            path = Path('Apps', key + '.json')
            entry = json.loads((ROOT / path).read_text())
            token = entry['homebrew_cask']
            entry.update(version='1', deprecated=True, deprecation_reason='withdrawn',
                         fileName=key + '_1.pkg', sha=hashlib.sha256(b'xar!' + bytes(24)).hexdigest(),
                         url=reuse_cached_package.PACKAGE_ROOT + key + '_1.pkg',
                         vendor_url='https://example.test/' + key + '.dmg')
            prior[path] = json.dumps(entry).encode()
            (self.root / path).write_bytes(prior[path])
            url = f'https://formulae.brew.sh/api/cask/{token}.json'
            sources[entry['type']].append(url)
            payload = dict(token=token, name=[entry['name']], desc='Fixture',
                           version='1' if key == reuse else '2', homepage='https://example.test/',
                           url=entry['vendor_url'], sha256='a' * 64,
                           artifacts=[{'uninstall': [{'pkgutil': wrong}]}])
            self.assertEqual(collect_app_info.find_bundle_id(json.dumps(payload)), wrong)
            responses[url] = cask_response(payload)

        def check_catalog():
            for path in [*Path('Apps').glob('*.json'), *Path('.').glob('*.json')]:
                self.assertNotIn(wrong, path.read_text(), path)
            for path in prior:
                self.assertEqual(json.loads(path.read_text())['bundleId'], EXPECTED_IDS[path.stem])

        self.app('Payload/Applications/Reader.app', EXPECTED_IDS[reuse])
        self.app('Payload/Applications/BlurScreen.app', EXPECTED_IDS[rebuild], '2')
        uploads = []

        def run(command, **kwargs):
            if command[0] == 'pkgutil':
                shutil.copytree(self.payload, command[-1])
            else:
                self.assertEqual(command[0], 'az')
                uploads.append(command[command.index('--file') + 1])
            return subprocess.CompletedProcess(command, 0)

        with run_collector(self.root, [], session=CountingSession(responses)), \
                patch.object(collect_app_info, 'pkg_in_pkg_urls', sources['pkg_in_pkg']), \
                patch.object(collect_app_info, 'pkg_in_dmg_urls', sources['pkg_in_dmg']), \
                patch.object(publish_catalog, 'original', side_effect=prior.get):
            collect_app_info.main()
            check_catalog()
            Path('README.md').touch()
            workflow = (ROOT / '.github/workflows/build-app-packages.yml').read_text()
            step = workflow.split('      - name: Create supported_apps.json\n', 1)[1]
            script = step.split('        run: |\n', 1)[1].split('      - name:', 1)[0]
            env = dict(os.environ, PATH=f'{Path(sys.executable).parent}:{os.environ["PATH"]}')
            subprocess.run(['bash', '-ec', textwrap.dedent(script)], check=True, env=env,
                           stdout=subprocess.PIPE)
            index = Path('supported_apps.json')
            self.assertCountEqual(json.loads(index.read_text()), [reuse, rebuild, fail])
            check_catalog()
            for path, original in prior.items():
                current, previous = json.loads(path.read_text()), json.loads(original)
                self.assertNotIn('deprecated', current)
                self.assertNotIn('deprecation_reason', current)
                cached = reuse_cached_package.published_package_url(current, previous, path.stem)
                if path.stem == reuse:
                    self.assertEqual(cached, previous['url'])
                    session = MagicMock()
                    session.get.return_value.__enter__.return_value.iter_content.return_value = [b'xar!' + bytes(24)]
                    with patch.object(subprocess, 'run', side_effect=run):
                        updated = reuse_cached_package.update_cached_package(current, previous, cached, session)
                    path.write_text(json.dumps(updated))
                else:
                    self.assertIsNone(cached)
                    self.assertEqual(current['version'], '2')
                    package = Path(path.stem + '_2.pkg')
                    package.write_bytes(b'xar!' + bytes(24))
                    with patch.object(subprocess, 'run', side_effect=run):
                        if path.stem == fail:
                            with self.assertRaises(publish_app_package.VerificationError):
                                publish_app_package.publish(package, path, wrong)
                            Path('packaging-failed-apps.txt').write_text(fail + '\n')
                        else:
                            publish_app_package.publish(package, path, wrong)
                check_catalog()
            self.assertEqual(uploads, [rebuild + '_2.pkg'])
            publish_catalog.publish()
            check_catalog()
            self.assertCountEqual(json.loads(index.read_text()), [reuse, rebuild])
            failed = Path('Apps', fail + '.json')
            self.assertEqual(failed.read_bytes(), prior[failed])
            self.assertTrue(json.loads(failed.read_text())['deprecated'])
            self.assertEqual(json.loads(Path('Apps', rebuild + '.json').read_text())['version'], '2')

    def test_unreadable_plist_fails_even_with_a_match(self):
        self.app('Payload/Applications/BlurScreen.app', 'com.sanskar.blurscreen')
        (self.payload / 'H.app/Contents/Info.plist').write_bytes(b'broken')
        self.build('blurscreen')

    def test_malformed_xml_plist(self):
        (self.payload / 'H.app/Contents/Info.plist').write_bytes(b'<?xml version="1.0"?><plist>')
        self.build('omnissa_horizon_client')

    def test_missing_pkgutil_reports_expected_id_without_upload(self):
        manifest = self.root / 'Apps/blurscreen.json'
        original = b'{"url":"vendor"}'
        manifest.write_bytes(original)
        package = self.root / 'unrelated.pkg'
        package.touch()
        az = self.root / 'az'
        az.write_text('#!/bin/bash\necho upload > uploads\n')
        az.chmod(0o755)
        result = subprocess.run([sys.executable, SCRIPTS / 'publish_app_package.py',
                                 package, manifest, 'com.sanskar.blurscreen'],
                                cwd=self.root, env={'PATH': str(self.root), 'PYTHONDONTWRITEBYTECODE': '1'},
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stderr.strip(),
                         'Cannot verify package bundle ID for blurscreen (expected com.sanskar.blurscreen).')
        self.assertFalse((self.root / 'uploads').exists())
        self.assertEqual(manifest.read_bytes(), original)
