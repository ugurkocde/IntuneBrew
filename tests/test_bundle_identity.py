"""Known bundle identities require exact artifact-bound evidence, not old metadata."""
import copy
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
import test_bundle_id_discovery as discovery

c = discovery.c
SHA = discovery.DIGEST


class IdentityPlanTests(unittest.TestCase):
    def test_every_artifact_selection_binding_is_required(self):
        evidence = dict(inspector=c.IDENTITY_INSPECTOR_VERSION, artifactSha256=SHA,
                        url='https://example.test/app.dmg', appName='Fixture.app', bundleId='org.example.fixture')
        args = (evidence, evidence['url'], SHA, SHA, evidence['appName'], evidence['bundleId'])
        self.assertEqual(c.identity_plan(*args), 'REUSE')
        self.assertEqual(c.identity_plan(evidence, evidence['url'], None, SHA, evidence['appName'], evidence['bundleId']), 'REUSE')
        for field in evidence:
            changed = {**evidence, field: 'different'}
            self.assertEqual(c.identity_plan(changed, *args[1:]), 'INSPECT', field)
        self.assertEqual(c.identity_plan(evidence, evidence['url'], 'b'*64, SHA, evidence['appName'], evidence['bundleId']), 'INSPECT')
        self.assertEqual(c.identity_plan(evidence, evidence['url'], None, 'b'*64, evidence['appName'], evidence['bundleId']), 'INSPECT')
        self.assertEqual(c.identity_plan(None, *args[1:]), 'INSPECT')

    def test_build_only_evidence_requires_same_release_and_declared_checksum(self):
        version = '11.0.0.4150'
        evidence = dict(inspector=c.IDENTITY_INSPECTOR_VERSION, artifactSha256=SHA,
                        url='https://example.test/app.dmg', appName='Fixture.app',
                        bundleId='org.example.fixture', buildOnlyVersion=version)
        for declared, expected, action in [
                (SHA, version, 'REUSE'), (SHA, '11.0.0.4151', 'INSPECT'),
                (None, version, 'INSPECT'), ('no_check', version, 'INSPECT'),
                ('b' * 64, version, 'INSPECT'), (SHA, None, 'INSPECT')]:
            with self.subTest(declared=declared, expected=expected):
                self.assertEqual(c.identity_plan(evidence, evidence['url'], declared, SHA,
                    evidence['appName'], evidence['bundleId'], expected_build=expected), action)

    def test_budget_bounds_attempts_bytes_and_time(self):
        with patch.object(c.time, 'monotonic', return_value=10):
            budget = c.IdentityBudget(artifacts=1, byte_limit=4, seconds=2)
            self.assertTrue(budget.reserve())
            self.assertFalse(budget.reserve())
            budget.charge(4)
            with self.assertRaises(c._IdentityBudgetExceeded):
                budget.charge(1)
        with patch.object(c.time, 'monotonic', return_value=13):
            self.assertFalse(budget.reserve())
            with self.assertRaises(c._IdentityBudgetExceeded):
                budget.charge(0)


class KnownIdentityCollectorTests(unittest.TestCase):
    def collect(self, data, observation, prior):
        return discovery.DiscoveryCollectorTests().collect(data, observation, prior)

    def prior(self, data):
        return dict(name=data['name'][0], homebrew_cask=data['token'], version=data['version'],
                    bundleId='org.example.old', url=data['url'], sha=SHA)

    def test_same_pinned_artifact_corrects_id_without_asserting_prefix_version_relation(self):
        data = discovery.fixture(); prior = self.prior(data)
        obs = c.BundleObservation(SHA, 'org.example.new', 'v1.2.3', 'v1.2.3')
        raw, _, failures, calls, hashes = self.collect(data, obs, prior)
        result = json.loads(raw)
        self.assertEqual(result['bundleId'], obs.bundle_id)
        self.assertEqual((result['version'], result['sha'], result['url']), (prior['version'], SHA, prior['url']))
        self.assertEqual(result['bundleIdEvidence']['appName'], 'Future One.app')
        self.assertEqual((len(calls), hashes, failures), (1, 0, []))
        self.assertEqual(c.version_evidence[-1]['action'], 'IDENTITY_CORRECTION')
        self.assertFalse(c.version_evidence[-1]['versionVerified'])
        self.assertEqual(c.identity_evidence[-1]['status'], 'CORRECTED')

    def test_bound_evidence_reuse_and_stale_evidence_invalidated_before_version_shortcut(self):
        data = discovery.fixture(); prior = self.prior(data)
        prior['bundleIdEvidence'] = dict(inspector=c.IDENTITY_INSPECTOR_VERSION, artifactSha256=SHA,
            url=data['url'], appName='Future One.app', bundleId=prior['bundleId'])
        obs = c.BundleObservation(SHA, prior['bundleId'], '1.2.3', '7')
        raw, _, failures, calls, _ = self.collect(data, obs, prior)
        self.assertEqual((len(calls), failures), (0, []))
        self.assertEqual(json.loads(raw)['bundleIdEvidence'], prior['bundleIdEvidence'])
        changed = copy.deepcopy(prior); changed['bundleIdEvidence']['appName'] = 'Helper.app'
        raw, _, failures, calls, _ = self.collect(data, obs, changed)
        self.assertEqual((len(calls), failures), (1, []))
        self.assertEqual(json.loads(raw)['bundleIdEvidence']['appName'], 'Future One.app')

    def test_changed_artifact_unproven_version_preserves_previous_file(self):
        data = discovery.fixture(); prior = self.prior(data); prior['sha'] = 'b'*64
        obs = c.BundleObservation(SHA, 'org.example.new', 'v1.2.3', 'v1.2.3')
        raw, before, failures, calls, _ = self.collect(data, obs, prior)
        self.assertEqual(raw, before)
        self.assertEqual(failures[0]['reason'], 'IDENTITY_MISMATCH_HELD')
        self.assertEqual(len(calls), 1)
        self.assertEqual(c.identity_evidence[-1]['status'], 'REFUSED')

    def test_known_id_integrity_or_missing_root_refusals_preserve_file(self):
        data = discovery.fixture(); prior = self.prior(data)
        for code, integrity in [('CHECKSUM_MISMATCH', True), ('NOT_FOUND', False), ('CLEANUP_INCOMPLETE', True)]:
            with self.subTest(code=code):
                raw, before, failures, _, _ = self.collect(data, c.InspectionRefusal(code, integrity), prior)
                self.assertEqual(raw, before)
                self.assertEqual(failures[0]['reason'], 'BUNDLE_ID_' + code)

    def test_unavailable_download_defers_without_fabricating_proof(self):
        data = discovery.fixture(); prior = self.prior(data)
        raw, _, failures, calls, _ = self.collect(data, c.InspectionRefusal('DOWNLOAD_FAILED', False), prior)
        self.assertEqual(failures, [])
        self.assertEqual(len(calls), 1)
        self.assertNotIn('bundleIdEvidence', json.loads(raw))
        self.assertEqual(c.identity_evidence[-1]['status'], 'DEFERRED')

    def test_changed_artifact_with_proven_version_updates_id_and_version_once(self):
        data = discovery.fixture(); prior = self.prior(data); prior['version'] = '1.2.2'; prior['sha'] = 'b'*64
        obs = c.BundleObservation(SHA, 'org.example.new', '1.2.3', '7')
        raw, _, failures, calls, _ = self.collect(data, obs, prior)
        result = json.loads(raw)
        self.assertEqual((result['bundleId'], result['version'], result['sha']), (obs.bundle_id, '1.2.3', SHA))
        self.assertEqual((len(calls), failures), (1, []))
        self.assertTrue(c.version_evidence[-1]['versionVerified'])

    def test_zero_backfill_budget_preserves_entry_without_attaching_evidence(self):
        data = discovery.fixture(); prior = self.prior(data)
        with patch.object(c.IdentityBudget, 'reserve', return_value=False):
            raw, _, failures, calls, _ = self.collect(data, None, prior)
        self.assertEqual((len(calls), failures), (0, []))
        self.assertEqual(json.loads(raw)['bundleId'], prior['bundleId'])
        self.assertNotIn('bundleIdEvidence', json.loads(raw))
        self.assertEqual(c.identity_evidence[-1]['status'], 'DEFERRED')

    def test_same_id_same_artifact_records_identity_without_inventing_version_proof(self):
        data = discovery.fixture(); prior = self.prior(data)
        obs = c.BundleObservation(SHA, prior['bundleId'], 'v1.2.3', 'v1.2.3')
        raw, _, failures, calls, _ = self.collect(data, obs, prior)
        result = json.loads(raw)
        self.assertEqual((len(calls), failures), (1, []))
        self.assertEqual(result['version'], prior['version'])
        self.assertEqual(result['bundleIdEvidence']['bundleId'], prior['bundleId'])
        self.assertFalse(c.version_evidence[-1]['versionVerified'])

    def test_no_check_same_bytes_correct_or_confirm_identity_without_version_claim(self):
        data = discovery.fixture(checksum='no_check'); prior = self.prior(data)
        for bundle in [prior['bundleId'], 'org.example.new']:
            with self.subTest(bundle=bundle):
                obs = c.BundleObservation(SHA, bundle, 'v1.2.3', 'v1.2.3')
                raw, _, failures, calls, hashes = self.collect(data, obs, prior)
                result = json.loads(raw)
                self.assertEqual((failures, len(calls), hashes), ([], 1, 0))
                self.assertEqual((result['version'], result['sha'], result['bundleId']),
                                 (prior['version'], SHA, bundle))
                self.assertFalse(c.version_evidence[-1]['versionVerified'])

    def test_matching_identity_does_not_add_hold_to_unchanged_version_legacy_lane(self):
        for checksum in [SHA, 'no_check']:
            with self.subTest(checksum=checksum):
                data = discovery.fixture(checksum=checksum); prior = self.prior(data); prior['sha'] = 'b'*64
                obs = c.BundleObservation(SHA, prior['bundleId'], 'v1.2.3', 'v1.2.3')
                raw, _, failures, calls, hashes = self.collect(data, obs, prior)
                result = json.loads(raw)
                self.assertEqual((failures, len(calls), hashes), ([], 1, 0))
                self.assertEqual((result['version'], result['sha']), (prior['version'], SHA))
                self.assertEqual(result['bundleIdEvidence']['artifactSha256'], SHA)
                self.assertFalse(c.version_evidence[-1]['versionVerified'])

    def test_no_check_reuses_prior_catalog_evidence_but_invalidates_after_fresh_hash_change(self):
        data = discovery.fixture(checksum='no_check'); prior = self.prior(data)
        prior['bundleIdEvidence'] = dict(inspector=c.IDENTITY_INSPECTOR_VERSION, artifactSha256=SHA,
            url=data['url'], appName='Future One.app', bundleId=prior['bundleId'])
        # run_collector's fresh legacy hash fixture returns zeroes; identity reuse
        # must not suppress that read, nor carry the old proof onto those new bytes.
        raw, _, failures, calls, hashes = self.collect(data, None, prior)
        result = json.loads(raw)
        self.assertEqual((failures, len(calls), hashes), ([], 0, 1))
        self.assertEqual(result['sha'], '0'*64)
        self.assertNotIn('bundleIdEvidence', result)
        self.assertEqual(c.identity_evidence[-1]['status'], 'DEFERRED')

    def test_no_check_second_collection_reuses_identity_for_unchanged_catalog_hash(self):
        data = discovery.fixture(checksum='no_check'); prior = self.prior(data)
        obs = c.BundleObservation('0'*64, prior['bundleId'], 'v1.2.3', 'v1.2.3')
        raw, _, failures, calls, _ = self.collect(data, obs, prior)
        self.assertEqual((failures, len(calls)), ([], 1))
        raw, _, failures, calls, hashes = self.collect(data, None, json.loads(raw))
        result = json.loads(raw)
        self.assertEqual((failures, len(calls), hashes), ([], 0, 1))
        self.assertEqual(result['bundleIdEvidence']['artifactSha256'], result['sha'])
        self.assertEqual(c.identity_evidence[-1]['reason'], 'BOUND_EVIDENCE_REUSED')


class IdentityStreamingAndProgressTests(unittest.TestCase):
    def test_stream_charges_all_attempts_against_one_cumulative_budget(self):
        import contextlib
        import io
        from types import SimpleNamespace
        budget = c.IdentityBudget(byte_limit=5)
        response = SimpleNamespace(headers={}, raise_for_status=lambda: None,
                                   iter_content=lambda **kw: iter([b'ab', b'cd']))
        with patch.object(c, '_https_discovery_response', side_effect=lambda *a: contextlib.nullcontext(response)):
            self.assertEqual(c._stream_to_temp_file('https://example.test/a.dmg', 'fixture', io.BytesIO(), https_only=True, charge=budget.charge), 4)
            with self.assertRaises(c._IdentityBudgetExceeded):
                c._stream_to_temp_file('https://example.test/a.dmg', 'second-agent', io.BytesIO(), https_only=True, charge=budget.charge)
        self.assertEqual(budget.bytes_left, 1)

    def test_progress_rotates_after_actual_attempt_so_a_failed_first_vendor_cannot_starve_later_apps(self):
        import tempfile
        import pathlib
        import os
        with tempfile.TemporaryDirectory() as root:
            previous = os.getcwd()
            try:
                os.chdir(root); pathlib.Path('Apps').mkdir()
                urls = ['https://example.test/' + token + '.json' for token in ['a', 'b', 'c']]
                self.assertEqual(c.identity_scan_order(urls, 'Apps'), urls)
                pathlib.Path('catalog-sync.json').write_text(json.dumps({'identityBackfill': {'lastAttempted': 'b'}}))
                self.assertEqual(c.identity_scan_order(urls, 'Apps'), [urls[2], urls[0], urls[1]])
                pathlib.Path('catalog-sync.json').write_text(json.dumps({'identityBackfill': None}))
                self.assertEqual(c.identity_scan_order(urls, 'Apps'), urls)
            finally:
                os.chdir(previous)

    def test_metadata_id_conflicts_set_priority_but_do_not_supply_identity(self):
        import tempfile
        import pathlib
        import os
        with tempfile.TemporaryDirectory() as root:
            previous = os.getcwd()
            try:
                os.chdir(root); pathlib.Path('Apps').mkdir()
                urls = ['https://example.test/a.json', 'https://example.test/z.json']
                pathlib.Path('Apps/z.json').write_text(json.dumps({'homebrew_cask': 'z', 'bundleId': 'org.example.old'}))
                with patch.dict(c.cask_cache, {urls[1]: {'artifacts': [{'uninstall': [{'quit': 'org.example.new'}]}]}}, clear=True):
                    self.assertEqual(c.identity_scan_order(urls, 'Apps'), urls[::-1])
                self.assertEqual(json.loads(pathlib.Path('Apps/z.json').read_text())['bundleId'], 'org.example.old')
            finally:
                os.chdir(previous)

    def test_only_exact_catalog_identity_prioritizes_pale_moon_after_rotation(self):
        import contextlib
        import os
        from pathlib import Path
        import tempfile
        with tempfile.TemporaryDirectory() as root, contextlib.chdir(root), patch.dict(c.cask_cache, {}, clear=True):
            Path('Apps').mkdir()
            urls = {token: f'https://example.test/{token}.json'
                    for token in ('a', 'b', 'pale-moon', 'pale-moon-other', 'z')}
            Path('catalog-sync.json').write_text(json.dumps({'identityBackfill': {'lastAttempted': 'pale-moon'}}))
            Path('Apps/other.json').write_text(json.dumps(dict(
                name='Pale Moon', homebrew_cask='pale-moon-other', bundleId=discovery.PALE_MOON_ID)))
            pale_moon = Path('Apps/pale_moon.json')
            prior = dict(name='Pale Moon', homebrew_cask='pale-moon', bundleId='org.palemoon.PaleMoon')
            pale_moon.write_text(json.dumps(prior))
            with patch.dict(os.environ, {'GITHUB_EVENT_NAME': 'schedule'}):
                baseline = c.identity_scan_order(urls.values(), 'Apps')
                self.assertEqual(baseline, [urls[token] for token in ('pale-moon-other', 'z', 'a', 'b', 'pale-moon')])
            pale_moon.write_text(json.dumps({**prior, 'bundleId': discovery.PALE_MOON_ID}))
            for event in ('schedule', 'push'):
                with self.subTest(event=event), patch.dict(os.environ, {'GITHUB_EVENT_NAME': event}):
                    self.assertEqual(c.identity_scan_order(urls.values(), 'Apps'), baseline[-1:] + baseline[:-1])

            with patch.dict(os.environ, {'GITHUB_EVENT_NAME': 'workflow_dispatch', 'GITHUB_EVENT_PATH': 'event.json'}):
                for requested in ('b z', 'b z pale-moon'):
                    with self.subTest(requested=requested):
                        Path('event.json').write_text(json.dumps({'inputs': {'casks': requested}}))
                        self.assertEqual(c.identity_scan_order(urls.values(), 'Apps'),
                                         [urls[token] for token in ('z', 'b', 'pale-moon', 'pale-moon-other', 'a')])

    def test_pale_moon_uses_one_backfill_slot_without_advancing_cursor(self):
        import contextlib
        import os
        from pathlib import Path
        import tempfile
        from test_collect_app_info import CountingSession, cask_response, run_collector

        regular = [discovery.fixture(f'regular-{i:02}', f'Regular {i:02}') for i in range(41)]
        pale_moon = discovery.fixture('pale-moon', 'Pale Moon')
        casks = regular + [pale_moon]
        urls = [f"https://formulae.brew.sh/api/cask/{data['token']}.json" for data in casks]
        session = CountingSession(dict(zip(urls, map(cask_response, casks))))
        with tempfile.TemporaryDirectory() as root, contextlib.chdir(root):
            Path('Apps').mkdir()
            for data in casks:
                bundle_id = discovery.PALE_MOON_ID if data is pale_moon else 'org.example.old'
                prior = dict(name=data['name'][0], homebrew_cask=data['token'], version=data['version'],
                             bundleId=bundle_id, url=data['url'], sha=SHA)
                Path('Apps', c.sanitize_filename(prior['name']) + '.json').write_text(json.dumps(prior))
            Path('catalog-sync.json').write_text(json.dumps(
                {'identityBackfill': {'lastAttempted': 'regular-01'}}))

            def observe(url, *args, **kwargs):
                if url == pale_moon['url']:
                    return c.SignedBundleObservation(SHA, discovery.PALE_MOON_ID, '1.2.3', '7',
                                                     inspector=c.INSPECTOR_VERSION, team_id=discovery.PALE_MOON_TEAM)
                return c.BundleObservation(SHA, 'org.example.old', '1.2.3', '7')

            for candidates, expected, cursor in (
                    (urls, [pale_moon] + regular[2:], 'regular-40'),
                    (urls[-1:], [pale_moon], None)):
                with patch.dict(os.environ, {'GITHUB_EVENT_NAME': 'schedule',
                                             'CATALOG_COLLECTION_REPORT': 'collection-report.json'}), \
                        run_collector(root, candidates, session=session), \
                        patch.object(c.shutil, 'which', return_value='/usr/bin/hdiutil'), \
                        patch.object(c, '_stable_budget', return_value=contextlib.nullcontext()), \
                        patch.object(c, 'inspect_dmg_artifact', side_effect=observe) as inspect:
                    c.calculate_file_hash.return_value = SHA
                    c.main()
                self.assertEqual([call.args[0] for call in inspect.call_args_list], [data['url'] for data in expected])
                self.assertEqual(c.identity_budget.artifacts, 40 - len(expected))
                report = json.loads(Path('collection-report.json').read_text())
                self.assertEqual(report['identityBackfill']['lastAttempted'], cursor)
                self.assertEqual(report['failures'], [])

    def test_inspector_stops_agent_cascade_when_the_shared_byte_budget_is_exhausted(self):
        budget = c.IdentityBudget(byte_limit=5)
        def partial(*args, **kwargs):
            kwargs['charge'](4)
            return None
        with patch.object(c, '_stream_to_temp_file', side_effect=partial) as stream, patch.object(c.subprocess, 'run') as mount:
            observation = c.inspect_dmg_artifact('https://example.test/a.dmg', None, app_name='Fixture.app', _download_charge=budget.charge)
        self.assertEqual(observation.code, 'IDENTITY_BUDGET_EXHAUSTED')
        self.assertFalse(observation.integrity)
        self.assertEqual(stream.call_count, 2)
        mount.assert_not_called()


class PinnedCaskChecksumHoldTests(unittest.TestCase):
    whispering_sha = "52b79ad24f14907fad55673761935ba90ce70c6d3248f804a7d302b62bfef828"
    dbgate_sha = "8a49185ffbca89838c8d719c39f4dfd97853457def69bff59814531cdd0c140d"

    def test_only_the_pinned_token_and_declared_checksum_are_held(self):
        for token, checksum, held in [
            ("whispering", self.whispering_sha, True),
            ("whispering", self.whispering_sha.upper(), True),
            ("whispering", SHA, False),
            ("other-cask", self.whispering_sha, False),
            ("dbgate", self.dbgate_sha, True),
            ("dbgate", self.dbgate_sha.upper(), True),
            ("dbgate", SHA, False),
            ("other-cask", self.dbgate_sha, False),
            ("whispering", self.dbgate_sha, False),
            ("dbgate", self.whispering_sha, False),
        ]:
            with self.subTest(token=token, checksum=checksum), tempfile.TemporaryDirectory() as directory:
                data = discovery.fixture(token, token, checksum)
                url = f"https://formulae.brew.sh/api/cask/{token}.json"
                session = discovery.CountingSession({url: discovery.cask_response(data)})
                path = Path(directory) / "Apps" / f"{c.sanitize_filename(token)}.json"
                path.parent.mkdir()
                before = json.dumps({
                    "name": token,
                    "homebrew_cask": token,
                    "version": "1.2.2",
                    "sha": self.dbgate_sha if token == "dbgate" else self.whispering_sha,
                    "deprecated": True,
                    "deprecation_reason": "held for checksum mismatch",
                }).encode()
                path.write_bytes(before)

                with discovery.run_collector(directory, [url], session=session), \
                        patch.object(c, "observe_bundle_identity", return_value=None) as observe, \
                        patch.object(c, "reconcile_vendor_dmg") as reconcile:
                    c.calculate_file_hash.return_value = checksum.lower()
                    c.main()
                    self.assertEqual(session.requested, [url])
                    if held:
                        c.calculate_file_hash.assert_not_called()
                        observe.assert_not_called()
                        reconcile.assert_not_called()
                        self.assertEqual(path.read_bytes(), before)
                        self.assertEqual(c.collection_failures, [{
                            "cask": token, "stage": "collection", "reason": "CASK_CHECKSUM_PINNED_MISMATCH",
                        }])
                    else:
                        observe.assert_called_once()
                        reconcile.assert_called_once()
                        c.calculate_file_hash.assert_called_once()
                        self.assertEqual(c.calculate_file_hash.call_args.args, (data["url"],))
                        self.assertEqual(c.collection_failures, [])
                        result = json.loads(path.read_bytes())
                        self.assertEqual(result["version"], data["version"])
                        self.assertEqual(result["sha"], checksum)
                        self.assertNotIn("deprecated", result)
                        self.assertNotIn("deprecation_reason", result)


class UnchangedArtifactVersionHoldTests(unittest.TestCase):
    def test_advanced_cask_text_with_identical_bytes_retains_prior_noop_version(self):
        data = discovery.fixture(); data['version'] = '1.2.4'
        prior = dict(name='Future One', homebrew_cask=data['token'], version='1.2.3',
                     bundleId='org.example.old', url=data['url'], sha=SHA)
        for changed in [False, True]:
            with self.subTest(changed=changed):
                obs = c.BundleObservation(SHA, 'org.example.new' if changed else prior['bundleId'], '1.2.3', '7')
                raw, before, failures, calls, hashes = discovery.DiscoveryCollectorTests().collect(data, obs, prior)
                self.assertEqual((len(calls), hashes), (1, 0))
                if changed:
                    self.assertEqual(raw, before)
                    self.assertEqual(failures[0]['reason'], 'IDENTITY_MISMATCH_HELD')
                else:
                    result = json.loads(raw)
                    self.assertEqual(failures, [])
                    self.assertEqual((result['version'], result['sha']), (prior['version'], prior['sha']))
                    self.assertEqual(result['bundleIdEvidence']['bundleId'], prior['bundleId'])
                    self.assertFalse(c.version_evidence[-1]['versionVerified'])

    def test_real_padded_same_artifact_is_not_held_with_matching_or_changed_id(self):
        for changed in [False, True]:
            data = discovery.fixture(); prior = dict(name='Future One', homebrew_cask=data['token'], version='1.2.3', bundleId='org.example.old', url=data['url'], sha=SHA)
            obs = c.BundleObservation(SHA, 'org.example.new' if changed else prior['bundleId'], '1.2.3.0', '7')
            raw, _, failures, calls, _ = discovery.DiscoveryCollectorTests().collect(data, obs, prior)
            result = json.loads(raw)
            self.assertEqual((failures, len(calls)), ([], 1))
            self.assertEqual((result['bundleId'], result['version'], result['sha']), (obs.bundle_id, prior['version'], SHA))
            self.assertFalse(c.version_evidence[-1]['versionVerified'])
            self.assertEqual(c.identity_evidence[-1]['status'], 'CORRECTED' if changed else 'VERIFIED_MATCH')

    def test_version_policy_holds_preserve_identity_only_and_unchanged_identity_legacy_boundaries(self):
        import version_relation as relation
        from dataclasses import replace
        prior = relation.PriorEntry('1.2.3', SHA, 'https://example.test/a.dmg')
        for changed in [False, True]:
            bundle = 'org.example.new' if changed else 'org.example.old'
            obs = relation.BundleObservation(SHA, bundle, '1.2.3.0', '7')
            request = relation.ReconcileInput('1.2.3', prior.version, SHA, prior.url, bundle, prior, obs)
            for reason in ['PRIOR_ORDER_UNKNOWN', 'DETECTION_REGRESSION', 'CONSUMER_CAPABILITY_PENDING']:
                with patch.object(relation, 'reconcile', return_value=relation.Decision('HOLD', reason=reason)):
                    decision = relation.reconcile_identity(request, 'org.example.old')
                    self.assertEqual((decision.action, decision.version, decision.sha, decision.verified), ('IDENTITY_CORRECTION', prior.version, SHA, False))
                    different = replace(request, declared_sha256='b'*64, observation=replace(obs, artifact_sha256='b'*64))
                    self.assertEqual(relation.reconcile_identity(different, 'org.example.old').action,
                                     'HOLD' if changed else 'LEGACY_PASS')
                    advanced = replace(different, legacy_version='1.2.4', source_release='1.2.4')
                    self.assertEqual(relation.reconcile_identity(advanced, 'org.example.old').action, 'HOLD')
            with patch.object(relation, 'reconcile', return_value=relation.Decision('HOLD', reason='OBSERVATION_INCONSISTENT')):
                self.assertEqual(relation.reconcile_identity(request, 'org.example.old').action, 'HOLD')


class ScopedIdentityPublicationTests(unittest.TestCase):
    def test_manual_scope_validation_and_nonmanual_events(self):
        import os
        import tempfile
        from pathlib import Path
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)/'event.json'
            with patch.dict(os.environ, {'GITHUB_EVENT_NAME': 'workflow_dispatch', 'GITHUB_EVENT_PATH': str(path)}):
                for payload in [{'inputs': {'casks': 'raspberry-pi-imager other other'}}, {'inputs': {}}, {'inputs': None}, {'inputs': {'casks': None}}, {}]:
                    path.write_text(json.dumps(payload))
                    expected = {'raspberry-pi-imager', 'other'} if (payload.get('inputs') or {}).get('casks') else set()
                    self.assertEqual(c.requested_identity_tokens(), expected)
                for payload in [{'inputs': {'casks': ['bad']}}, {'inputs': {'casks': 'bad;command'}}, {'inputs': []}, []]:
                    path.write_text(json.dumps(payload))
                    with self.assertRaisesRegex(RuntimeError, 'Could not read manual collection scope'):
                        c.requested_identity_tokens()
                path.write_text('not json')
                with self.assertRaisesRegex(RuntimeError, 'Could not read manual collection scope'):
                    c.requested_identity_tokens()
            with patch.dict(os.environ, {'GITHUB_EVENT_NAME': 'schedule', 'GITHUB_EVENT_PATH': str(path)}):
                self.assertEqual(c.requested_identity_tokens(), set())

    def test_requested_cask_is_inspected_before_budget_and_survives_scoped_publication_twice(self):
        # Exercise scoped inspection with the fixture cask re-enabled.
        self.enterContext(patch.dict(c.WITHDRAWN_CASKS))
        c.WITHDRAWN_CASKS.pop('raspberry-pi-imager', None)
        import contextlib
        import importlib
        import os
        from pathlib import Path
        import subprocess
        import tempfile
        from test_collect_app_info import CountingSession, cask_response, run_collector
        publisher = importlib.import_module('publish_catalog')
        reverter = importlib.import_module('revert_out_of_scope')
        with tempfile.TemporaryDirectory() as directory, contextlib.chdir(directory):
            subprocess.run(['git', 'init', '-q'], check=True)
            Path('Apps').mkdir(); Path('README.md').write_text('Fixture catalog\n')
            casks = [discovery.fixture('earlier-'+str(i).zfill(2), 'Earlier '+str(i).zfill(2)) for i in range(41)]
            casks.append(discovery.fixture('raspberry-pi-imager', 'Raspberry Pi Imager'))
            urls = ['https://formulae.brew.sh/api/cask/'+data['token']+'.json' for data in casks]
            for data in casks:
                prior = dict(name=data['name'][0], homebrew_cask=data['token'], version=data['version'],
                             bundleId='org.example.old', url=data['url'], sha=SHA)
                Path('Apps/'+c.sanitize_filename(data['name'][0])+'.json').write_text(json.dumps(prior))
            cursor = {'identityBackfill': {'lastAttempted': 'raspberry-pi-imager'}}
            Path('catalog-sync.json').write_text(json.dumps(cursor))
            Path('event.json').write_text(json.dumps({'inputs': {'casks': 'raspberry-pi-imager'}}))
            subprocess.run(['git', 'add', '.'], check=True)
            subprocess.run(['git', '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid', 'commit', '-qm', 'Fixture'], check=True)
            session = CountingSession(dict(zip(urls, [cask_response(data) for data in casks])))
            for cycle in range(2):
                inspected = []
                def observe(url, *args, **kwargs):
                    inspected.append(url)
                    bundle = 'com.raspberrypi.rpi-imager' if url.endswith('raspberry-pi-imager.dmg') else 'org.example.old'
                    return c.BundleObservation(SHA, bundle, 'v1.2.3', 'v1.2.3')
                with patch.dict(os.environ, {'GITHUB_EVENT_NAME': 'workflow_dispatch', 'GITHUB_EVENT_PATH': str(Path('event.json').resolve()), 'CATALOG_COLLECTION_REPORT': 'collection-report.json'}), \
                        run_collector(directory, urls, session=session), \
                        patch.object(c.shutil, 'which', return_value='/usr/bin/hdiutil'), \
                        patch.object(c, '_stable_budget', side_effect=lambda seconds: contextlib.nullcontext()), \
                        patch.object(c, 'inspect_dmg_artifact', side_effect=observe):
                    c.main()
                self.assertEqual(len(inspected), 40)
                if cycle == 0:
                    self.assertEqual(inspected[0], casks[-1]['url'])
                else:
                    self.assertNotIn(casks[-1]['url'], inspected)  # Reuse the persisted Pi proof.
                reverter.revert({'raspberry-pi-imager'})
                state, _ = publisher.publish('partial')
                pi = json.loads(Path('Apps/raspberry_pi_imager.json').read_text())
                self.assertEqual(pi['bundleId'], 'com.raspberrypi.rpi-imager')
                self.assertEqual(pi['bundleIdEvidence']['artifactSha256'], SHA)
                self.assertEqual(state['identityBackfill'], cursor['identityBackfill'])
                self.assertTrue(json.loads(Path('supported_apps.json').read_text())['raspberry_pi_imager'].endswith('/Apps/raspberry_pi_imager.json'))
                for path in Path('Apps').glob('earlier_*.json'):
                    self.assertNotIn('bundleIdEvidence', json.loads(path.read_text()))
