"""Synthetic fixtures and recorded strings; none are live installation evidence."""
import ast
import json
from dataclasses import fields, replace
import sys
from pathlib import Path
import unittest

SCRIPTS = Path(__file__).resolve().parents[1] / '.github/scripts'
sys.path.insert(0, str(SCRIPTS))
import version_relation as policy

SHA = 'a' * 64
BUNDLE = 'org.example.fixture'


def request(raw='2.0,2', short='2.0+2', prior='1.0', caps=policy.CATALOG_CONSUMER_CAPABILITIES):
    return policy.ReconcileInput(raw, policy.generic_legacy_truncate(raw), SHA,
                                 'https://example.invalid/app.dmg', BUNDLE,
                                 policy.PriorEntry(prior, 'b' * 64, 'https://example.invalid/old.dmg') if prior else None,
                                 policy.BundleObservation(SHA, BUNDLE, short), caps)


class RelationshipTests(unittest.TestCase):
    def test_recorded_and_generic_relationships(self):
        cases = [('0.4.28,2', '0.4.28+2', 'RENDER_PLUS'),
                 ('10.0.2,6590', '10.0.2 (build 6590)', 'RENDER_PAREN_BUILD'),
                 ('2.152.0,stable.3,8636580', '2.152.0-stable.3', 'RENDER_CHANNEL'),
                 ('1.207.0.0', '1.207.0', 'PAD'), ('0.99.0.0', '0.99', 'PAD'),
                 ('3.1,77', '3.1+77', 'RENDER_PLUS'), ('5.0,12', '5.0 (build 12)', 'RENDER_PAREN_BUILD'),
                 ('9.9.9,stable', '9.9.9-stable', 'RENDER_CHANNEL'), ('7.84', '7.84.0', 'PAD')]
        for raw, short, relation in cases:
            with self.subTest(raw=raw, short=short):
                self.assertEqual(policy.relationship(raw, short), relation)

    def test_unproven_channels_builds_dialects_and_near_misses(self):
        cases = [('6.6.1', '6.6.1-demo'), ('6.6.1,demo', '6.6.1-demo'),
                 ('2.0,beta.1', '2.0-beta.1'), ('2,1', '2+1'),
                 ('2.0,02', '2.0+02'), ('2.0,2', '2.0+3'),
                 ('2.0,2,3', '2.0+3'), ('2.0,2,beta', '2.0+2'),
                 ('2.0,stable.3,trial', '2.0-stable.3'),
                 ('2.0,2', '2.0(build 2)'), ('2.0,2', '2.0 (Build 2)'),
                 ('2.0,2', '2.0 (build 2) '), ('2.0,٢', '2.0+٢'), ('2.0_2', '2.0+2'),
                 ('18.7.0', '18.6.6'), ('2026.11.03.912', '2026.11.05'),
                 ('26.8.2', '26.8.2.2'), ('12.11.12', '12.11.12.2'), ('4.5', '4.5.102000'),
                 ('1.207.0', '1.207.0.1'), ('1.207.0', '1.207.00'), ('1.207.0,2', '1.207.0.0'),
                 ('1.99.55.0', '157.1.99.55'), ('160.0b5', '160.0'),
                 ('5.8.2', '5.8.2(095C)'), ('7.85', '7.85.0_19ce87au')]
        for raw, short in cases:
            with self.subTest(raw=raw, short=short):
                self.assertIsNone(policy.relationship(raw, short))

    def test_legacy_truncation_parity(self):
        for raw in ['1.2.3,45', '1.2_45', '1.2_45,67', '1.2+3', '1.2-stable.3', 'opaque']:
            self.assertEqual(policy.generic_legacy_truncate(raw), raw.split(',')[0].split('_')[0])


class DecisionTests(unittest.TestCase):
    def test_newer_proven_release_and_new_app(self):
        for i in [request(), request(prior=None), request('1.207.0.0', '1.207.0', '1.202.0.0')]:
            with self.subTest(i=i):
                d = policy.reconcile(i)
                self.assertEqual(d.action, 'WRITE')
                self.assertEqual(d.version, i.observation.short_version)
                self.assertTrue(d.verified)

    def test_verified_caps_and_explicit_missing_caps_do_not_release_rows(self):
        self.assertIn('plus_build', policy.CATALOG_CONSUMER_CAPABILITIES)
        self.assertIn('decorated_text', policy.CATALOG_CONSUMER_CAPABILITIES)
        for raw, short in [('2.0,2', '2.0+2'), ('2.0,2', '2.0 (build 2)'), ('2.0,stable.3', '2.0-stable.3')]:
            d = policy.reconcile(request(raw, short, caps=frozenset()))
            self.assertEqual((d.action, d.reason), ('HOLD', 'CONSUMER_CAPABILITY_PENDING'))

    def test_checksum_or_prefix_is_never_semantic_proof(self):
        for raw, short in [('2.0', '2.0-demo'), ('2.0', '2.0.99'), ('18.7.0', '18.6.6')]:
            d = policy.reconcile(request(raw, short))
            self.assertEqual((d.action, d.reason), ('HOLD', 'RELATION_UNPROVEN'))

    def test_order_and_detection_string_are_distinct(self):
        for i, reason in [(request('1.207.0.0', '1.207.0', '1.207.0.0'), 'EQUAL_ORDER_TEXT_DIFFERS'),
                          (request('0.4.28', '0.4.28', '0.4.28+2'), 'EQUAL_ORDER_TEXT_DIFFERS'),
                          (request('2.0', '2.0', '3.0'), 'DETECTION_REGRESSION'),
                          (request('2.0,2', '2.0+2', 'opaque'), 'PRIOR_ORDER_UNKNOWN')]:
            d = policy.reconcile(i)
            self.assertEqual((d.action, d.reason), ('HOLD', reason))

    def test_refresh_requires_identical_detection_text(self):
        i = request(prior='2.0+2')
        self.assertEqual(policy.reconcile(i).action, 'REFRESH')
        same = replace(i, prior=policy.PriorEntry('2.0+2', SHA, i.url))
        self.assertEqual(policy.reconcile(same).action, 'NOOP')

    def test_no_positive_cache_and_no_check_is_fresh(self):
        i = request(prior='2.0+2')
        same = replace(i, prior=policy.PriorEntry('2.0+2', SHA, i.url))
        self.assertEqual(policy.plan(same).reason, 'SAME_PINNED_ARTIFACT')
        self.assertEqual(policy.plan(replace(same, declared_sha256=None)).action, 'INSPECT')
        self.assertEqual(policy.plan(replace(same, url='https://example.invalid/new.dmg')).action, 'INSPECT')
        self.assertEqual(policy.plan(request('2.0', '2.0', '2.0')).action, 'LEGACY')

    def test_refusals_and_observation_binding(self):
        i = request()
        for obs in [policy.InspectionRefusal('AMBIGUOUS', True),
                    policy.InspectionRefusal('CHECKSUM_MISMATCH', True)]:
            self.assertEqual(policy.reconcile(replace(i, observation=obs)).action, 'HOLD')
        legacy = policy.reconcile(replace(i, observation=policy.InspectionRefusal('MOUNT_FAILED', False, SHA)))
        self.assertEqual((legacy.action, legacy.version, legacy.verified), ('LEGACY_PASS', '2.0', False))
        for obs in [replace(i.observation, bundle_id='org.example.wrong'),
                    replace(i.observation, artifact_sha256='b' * 64), replace(i.observation, inspector='old')]:
            self.assertEqual(policy.reconcile(replace(i, observation=obs)).reason, 'OBSERVATION_INCONSISTENT')

    def test_existing_transform_requires_exact_bundle(self):
        i = replace(request('2.0,90', '90'), legacy_version='90')
        self.assertEqual(policy.reconcile(i).relation, 'BRANCH_EXACT')
        self.assertEqual(policy.reconcile(replace(i, observation=replace(i.observation, short_version='2.0+90'))).action, 'HOLD')

    def test_pure_module_and_no_tenant_authority(self):
        tree = ast.parse((SCRIPTS / 'version_relation.py').read_text())
        imports = {node.module for node in ast.walk(tree) if isinstance(node, ast.ImportFrom)}
        imports |= {alias.name for node in ast.walk(tree) if isinstance(node, ast.Import) for alias in node.names}
        self.assertEqual(imports, {'re', 'dataclasses'})
        self.assertEqual({f.name for f in fields(policy.Decision)}, {'action', 'version', 'sha', 'relation', 'reason', 'verified'})
        self.assertEqual(policy.reconcile(request()), policy.reconcile(request()))



class AnkiMonthPaddingTests(unittest.TestCase):
    def test_only_the_pinned_anki_month_spelling_can_advance(self):
        i = replace(request('26.09.5', '26.9.5', '26.09.4'), source_cask='anki')
        cases = [
            ('patch change', replace(i, observation=replace(i.observation, short_version='26.9.4')),
             'RELATION_UNPROVEN'),
            ('month change', replace(i, observation=replace(i.observation, short_version='26.10.5')),
             'RELATION_UNPROVEN'),
            ('other cask', replace(i, source_cask='another-cask'), 'RELATION_UNPROVEN'),
            ('wrong bundle', replace(i, observation=replace(i.observation, bundle_id='org.example.wrong')),
             'OBSERVATION_INCONSISTENT'),
            ('empty bundle', replace(i, bundle_id='', observation=replace(i.observation, bundle_id='')),
             'RELATION_UNPROVEN'),
            ('missing pin', replace(i, declared_sha256=None), 'RELATION_UNPROVEN'),
            ('wrong pin', replace(i, declared_sha256='c' * 64), 'OBSERVATION_INCONSISTENT'),
            ('newer prior', replace(i, prior=replace(i.prior, version='26.09.6')), 'DETECTION_REGRESSION'),
            ('equal prior', replace(i, prior=replace(i.prior, version='26.09.5')), 'EQUAL_ORDER_TEXT_DIFFERS'),
        ]
        for case, inputs, reason in cases:
            with self.subTest(case=case):
                decision = policy.reconcile(inputs)
                self.assertEqual((decision.action, decision.reason), ('HOLD', reason))

    def test_anki_month_padding_requires_bounded_canonical_year_and_patch(self):
        for year, patch in [('026', '5'), ('26', '05'), ('1000000000', '5'),
                            ('26', '9007199254740992'), ('26', '9007199254740993')]:
            with self.subTest(year=year, patch=patch):
                i = request(f'{year}.09.{patch}', f'{year}.9.{patch}', f'{year}.09.4')
                decision = policy.reconcile(replace(i, source_cask='anki'))
                self.assertEqual((decision.action, decision.reason), ('HOLD', 'RELATION_UNPROVEN'))

        bounded = request('999999999.09.999999999', '999999999.9.999999999', '999999999.9.999999998')
        decision = policy.reconcile(replace(bounded, source_cask='anki'))
        self.assertEqual((decision.action, decision.relation), ('WRITE', 'SOURCE_ANKI_MONTH_PADDING'))

    def test_anki_month_padding_respects_custom_legacy_transform(self):
        i = replace(request('26.09.5', '26.9.5', '26.09.4'), source_cask='anki')
        decision = policy.reconcile(replace(i, legacy_version='26.9.6'))
        self.assertEqual((decision.action, decision.reason), ('HOLD', 'RELATION_UNPROVEN'))
        exact = policy.reconcile(replace(i, legacy_version='26.9.5'))
        self.assertEqual((exact.action, exact.relation), ('WRITE', 'BRANCH_EXACT'))

    def test_anki_month_padding_respects_exact_and_opaque_priors(self):
        i = replace(request('26.09.5', '26.9.5', '26.9.5'), source_cask='anki')
        for prior, action, reason in [
            (i.prior, 'REFRESH', 'EXACT_TEXT_UNCHANGED'),
            (replace(i.prior, sha=SHA, url=i.url), 'NOOP', 'EXACT_TEXT_UNCHANGED'),
            (replace(i.prior, version='opaque'), 'HOLD', 'PRIOR_ORDER_UNKNOWN'),
        ]:
            with self.subTest(action=action):
                decision = policy.reconcile(replace(i, prior=prior))
                self.assertEqual((decision.action, decision.reason, decision.relation),
                                 (action, reason, 'SOURCE_ANKI_MONTH_PADDING'))

    def test_utm_replacement_bytes_at_same_short_remain_held(self):
        i = request('5.0.9-2', '5.0.9', '5.0.9')
        i = replace(i, source_cask='utm', observation=replace(i.observation, bundle_version='132'))
        self.assertNotEqual(i.prior.sha, i.observation.artifact_sha256)
        decision = policy.reconcile(i)
        self.assertEqual((decision.action, decision.reason), ('HOLD', 'RELATION_UNPROVEN'))


class CaskFormatTests(unittest.TestCase):
    eligible = {
        'hoppscotch': 'SOURCE_HOPPSCOTCH_ZERO_TAG',
    }
    held = {
        'android-studio': 'short 2026.2 and the AI build leave patch 2.11 unproven',
        'brave-browser': 'the Chromium-prefixed version is not orderable against recorded 1.x versions',
        'capcut': 'both bundle fields omit revision 4841',
        'cmux': 'build 113 does not prove revision .2 and the short equals the prior',
        'expandrive': 'both bundle fields omit revision 923',
        'filemaker-pro': 'both bundle fields omit revision 54',
        'firefox@developer-edition': 'neither short 162.0 nor build 16226.12.2 proves beta b5',
        'floorp': 'published version text <v>@<firefox> is not orderable by the catalog consumers',
        'goodsync': 'the cask omits .4 and the replay lacks the required vendor checksum',
        'hopper-disassembler': 'the installer identifies itself as the demo',
        'kdenlive': 'the short 26.08 is lower than prior 26.08.2 even though the build matches',
        'reaper': 'the _<hex>u revision suffix lacks consumer ordering and CVE support',
        'resilio-sync': 'both bundle fields omit revision 1080',
        'shottr': 'neither short 1.10.0 nor build 154 proves prerelease b',
        'sync': 'the cask omits .2 and the replay lacks the required vendor checksum',
        'utm': 'build 132 does not prove revision -2 and the short equals the prior',
        'wechat': 'build 270604 matches the comma field but the short omits release component .12',
        'xmind': ('the build timestamp distinguishes distinct builds of the same short version; '
                  'dropping it loses ordering between them'),
    }
    fixture = Path(__file__).parent / 'fixtures/full_sync_47392491386_version_holds.json'
    rows = json.loads(fixture.read_text())

    @staticmethod
    def replay_request(row):
        i = request(row['source'], row['short'], row['prior'])
        observation = replace(i.observation, bundle_version=row['build'])
        return replace(i, source_cask=row['cask'], observation=observation)

    def test_full_sync_hold_replay_qualifies_only_proven_formats(self):
        rows = self.rows
        self.assertEqual(len(rows), 31)
        self.assertEqual(len({row['cask'] for row in rows}), 31)
        expected = {'anki': 'SOURCE_ANKI_MONTH_PADDING', **self.eligible}
        eligible, held = [], []
        for row in rows:
            cask = row['cask']
            with self.subTest(cask=cask):
                i = self.replay_request(row)
                reason = 'RELATION_UNPROVEN'
                if cask == 'bambu-studio':
                    reason = 'BUILD_MALFORMED'
                    i = replace(i, observation=policy.InspectionRefusal(reason, True, SHA))
                decision = policy.reconcile(i)
                if cask in expected:
                    eligible.append(cask)
                    self.assertEqual((decision.action, decision.version, decision.sha,
                                      decision.relation, decision.verified),
                                     ('WRITE', row['short'], SHA, expected[cask], True))
                else:
                    self.assertEqual((decision.action, decision.reason), ('HOLD', reason))
                    held.append(cask)
        self.assertCountEqual(eligible, expected)
        self.assertEqual(len(held), 31 - len(expected))

    def test_class_a_rows_without_proof_stay_held(self):
        rows = [row for row in self.rows if row['cask'] in self.held]
        self.assertCountEqual([row['cask'] for row in rows], self.held)
        self.assertEqual(len(self.held) + len(self.eligible), 19)
        for row in rows:
            with self.subTest(cask=row['cask'], hold_reason=self.held[row['cask']]):
                decision = policy.reconcile(self.replay_request(row))
                self.assertEqual((decision.action, decision.reason), ('HOLD', 'RELATION_UNPROVEN'))

    def test_floorp_and_reaper_suffixes_stay_held_with_or_without_capabilities(self):
        rows = {row['cask']: row for row in self.rows}
        floorp = rows['floorp']
        floorp_patch = {**floorp, 'source': '12.21.10', 'short': '12.21.10@161.0'}
        cases = [
            {**floorp, 'short': '12.21.4@999.999', 'build': None},
            floorp_patch,
            {**floorp_patch, 'prior': '12.21.9@161.0'},
            rows['reaper'],
        ]
        for row in cases:
            i = self.replay_request(row)
            for caps in (policy.CATALOG_CONSUMER_CAPABILITIES, frozenset()):
                with self.subTest(cask=row['cask'], short=row['short'], prior=row['prior'], caps=caps):
                    decision = policy.reconcile(replace(i, consumer_caps=caps))
                    self.assertEqual((decision.action, decision.reason), ('HOLD', 'RELATION_UNPROVEN'))

    def test_format_rules_reject_mismatches_and_require_the_named_cask_and_pin(self):
        for row in self.rows:
            cask = row['cask']
            if cask not in self.eligible:
                continue
            i = self.replay_request(row)
            self.assertTrue(row['mismatches'], cask)
            checks = [('other cask', replace(i, source_cask='other'), 'RELATION_UNPROVEN'),
                      ('missing pin', replace(i, declared_sha256=None), 'RELATION_UNPROVEN'),
                      ('wrong pin', replace(i, declared_sha256='c' * 64), 'OBSERVATION_INCONSISTENT'),
                      ('empty bundle', replace(i, bundle_id='', observation=replace(i.observation, bundle_id='')),
                       'RELATION_UNPROVEN'),
                      ('wrong bundle', replace(i, observation=replace(i.observation, bundle_id='other')),
                       'OBSERVATION_INCONSISTENT')]
            checks += [(changes, self.replay_request({**row, **changes}), 'RELATION_UNPROVEN')
                       for changes in row['mismatches']]
            for case, inputs, reason in checks:
                with self.subTest(cask=cask, case=case):
                    decision = policy.reconcile(inputs)
                    self.assertEqual((decision.action, decision.reason), ('HOLD', reason))

    def test_hoppscotch_zero_tag_preserves_prior_order(self):
        i = self.replay_request(next(row for row in self.rows if row['cask'] == 'hoppscotch'))
        for prior, action, reason in [
            ('26.11.2-0', 'HOLD', 'DETECTION_REGRESSION'),
            ('26.11.0-0', 'WRITE', 'PROVEN_DETECTION_TEXT'),
            ('opaque', 'HOLD', 'PRIOR_ORDER_UNKNOWN'),
        ]:
            with self.subTest(prior=prior):
                decision = policy.reconcile(replace(i, prior=replace(i.prior, version=prior)))
                self.assertEqual((decision.action, decision.reason), (action, reason))

    def test_hoppscotch_zero_tag_never_writes_a_tie(self):
        i = self.replay_request(next(row for row in self.rows if row['cask'] == 'hoppscotch'))
        for prior, action, reason in [
            (replace(i.prior, version='26.11.1-0'), 'HOLD', 'EQUAL_ORDER_TEXT_DIFFERS'),
            (replace(i.prior, version='26.11.1'), 'REFRESH', 'EXACT_TEXT_UNCHANGED'),
            (policy.PriorEntry('26.11.1', SHA, i.url), 'NOOP', 'EXACT_TEXT_UNCHANGED'),
        ]:
            with self.subTest(prior=prior.version, expected_action=action):
                decision = policy.reconcile(replace(i, prior=prior))
                self.assertEqual((decision.action, decision.reason), (action, reason))

    def test_xmind_timestamped_builds_cannot_replace_the_same_short_version(self):
        import test_dmg_reconciliation as integration
        row = next(row for row in self.rows if row['cask'] == 'xmind')
        short = row['short']
        prior_url = f"https://example.invalid/xmind-{row['source']}.dmg"
        for timestamp in ('202611160639', '202611160641'):
            with self.subTest(timestamp=timestamp):
                source = f'{short}-{timestamp}'
                observation = policy.BundleObservation(integration.SHA, integration.BUNDLE,
                                                       short, f'{timestamp}0')
                old, new, report = integration.CollectorIntegrationTests.run_case(
                    self, observation, raw=source, prior=short, declared_sha=integration.SHA,
                    cask='xmind', prior_url=prior_url,
                    current_url=f'https://example.invalid/xmind-{source}.dmg')
                self.assertEqual(new, old)
                evidence = report['versionEvidence'][0]
                self.assertEqual((evidence['action'], evidence['reason']), ('HOLD', 'RELATION_UNPROVEN'))

    def test_pinned_formats_publish_the_observed_short_through_the_collector(self):
        import test_dmg_reconciliation as integration
        for row in self.rows:
            cask = row['cask']
            if cask not in self.eligible:
                continue
            with self.subTest(cask=cask):
                observation = policy.BundleObservation(integration.SHA, integration.BUNDLE,
                                                       row['short'], row['build'])
                _, new, report = integration.CollectorIntegrationTests.run_case(
                    self, observation, raw=row['source'], prior=row['prior'],
                    declared_sha=integration.SHA, cask=cask)
                data = json.loads(new)
                self.assertEqual((data['version'], data['sha']), (row['short'], integration.SHA))
                self.assertEqual(report['versionEvidence'][0]['relation'], self.eligible[cask])
                self.assertEqual(report['failures'], [])


class StableOrdinalTests(unittest.TestCase):
    def stable_request(self, prior='2.152.0-stable.3', ordinal='4', core='2.152.0'):
        return request(core + ',stable.' + ordinal + ',8640929', core + '-stable.' + ordinal, prior)

    def test_same_core_stable_ordinal_order_is_numeric_and_verified(self):
        for old, new in [('3', '4'), ('9', '10'), ('0', '999999999')]:
            i = self.stable_request('2.152.0-stable.' + old, new)
            d = policy.reconcile(i)
            self.assertEqual((d.action, d.version, d.sha, d.relation, d.verified),
                             ('WRITE', i.observation.short_version, SHA, 'RENDER_CHANNEL', True))
            reverse = policy.reconcile(self.stable_request('2.152.0-stable.' + new, old))
            self.assertEqual((reverse.action, reverse.reason), ('HOLD', 'DETECTION_REGRESSION'))
        self.assertEqual(policy.parse_detection('2.152.0-stable.4'), (2, 152, 0))

    def test_same_text_refresh_noop_and_plan_are_unchanged(self):
        i = self.stable_request('2.152.0-stable.4')
        self.assertEqual(policy.reconcile(i).action, 'REFRESH')
        same = replace(i, prior=policy.PriorEntry(i.prior.version, SHA, i.url))
        self.assertEqual(policy.reconcile(same).action, 'NOOP')
        self.assertEqual(policy.plan(same).reason, 'SAME_PINNED_ARTIFACT')
        self.assertEqual(policy.plan(replace(same, declared_sha256=None)).action, 'INSPECT')

    def test_noncanonical_or_other_priors_do_not_gain_ordinal_order(self):
        equal = ['2.152.0-stable', '2.152.0', '2.152-stable.3', '02.152.0-stable.3',
                 '2.152.0-stable.1000000000', '2.152.0+3', '2.152.0 (build 3)']
        unknown = ['2.152.0-stable.03', '2.152.0-Stable.3', '2.152.0-beta.3', 'opaque']
        for reason, priors in [('EQUAL_ORDER_TEXT_DIFFERS', equal), ('PRIOR_ORDER_UNKNOWN', unknown)]:
            for prior in priors:
                with self.subTest(prior=prior):
                    d = policy.reconcile(self.stable_request(prior))
                    self.assertEqual((d.action, d.reason), ('HOLD', reason))
        for i, reason in [(self.stable_request(ordinal='04'), 'RELATION_UNPROVEN'),
                          (self.stable_request(ordinal='1000000000'), 'EQUAL_ORDER_TEXT_DIFFERS'),
                          (self.stable_request(core='2.152'), 'EQUAL_ORDER_TEXT_DIFFERS')]:
            d = policy.reconcile(i)
            self.assertEqual((d.action, d.reason), ('HOLD', reason))

    def test_other_relations_core_order_and_guards_are_unchanged(self):
        self.assertEqual(policy.reconcile(self.stable_request('2.151.0-stable.9')).action, 'WRITE')
        self.assertEqual(policy.reconcile(self.stable_request('2.153.0-stable.1')).reason, 'DETECTION_REGRESSION')
        self.assertEqual(policy.reconcile(self.stable_request(None)).action, 'WRITE')
        i = self.stable_request()
        self.assertEqual(policy.reconcile(replace(i, consumer_caps=frozenset())).reason, 'CONSUMER_CAPABILITY_PENDING')
        for observation in [replace(i.observation, bundle_id='org.example.wrong'),
                            replace(i.observation, artifact_sha256='b' * 64),
                            replace(i.observation, inspector='other')]:
            self.assertEqual(policy.reconcile(replace(i, observation=observation)).reason, 'OBSERVATION_INCONSISTENT')
        for raw, short in [('2.152.0,4', '2.152.0+4'), ('2.152.0,4', '2.152.0 (build 4)')]:
            self.assertEqual(policy.reconcile(request(raw, short, '2.152.0+3')).reason, 'EQUAL_ORDER_TEXT_DIFFERS')

    def test_collector_preserves_other_hold_bytes_and_publishes_exact_pitch(self):
        import test_dmg_reconciliation as integration
        rows = json.loads((Path(__file__).parent / 'fixtures/stable_ordinal_versions.json').read_text())
        for row in rows:
            obs = integration.c.BundleObservation(integration.SHA, integration.BUNDLE, row['short'], row['build'])
            old, new, report = integration.CollectorIntegrationTests.run_case(self, obs, raw=row['source'], prior=row['prior'])
            if row['case'] in {'pitch', 'steermouse', 'cursorsense'}:
                self.assertEqual((json.loads(new)['version'], json.loads(new)['sha']), (row['short'], integration.SHA))
                self.assertEqual(report['versionEvidence'][0]['relation'], 'RENDER_CHANNEL' if row['case'] == 'pitch' else 'SOURCE_PAREN_HEX_BUILD')
                self.assertEqual(report['failures'], [])
            else:
                self.assertEqual(old, new, row['case'])
                self.assertEqual(report['failures'][0]['reason'], row['prior_reason'])

    def test_recorded_hold_corpus_releases_only_proven_versions(self):
        rows = json.loads((Path(__file__).parent / 'fixtures/stable_ordinal_versions.json').read_text())
        self.assertEqual(len(rows), 19)
        self.assertEqual(len({r['case'] for r in rows}), 19)
        expected = {
            'pitch': 'RENDER_CHANNEL',
            'steermouse': 'SOURCE_PAREN_HEX_BUILD',
            'cursorsense': 'SOURCE_PAREN_HEX_BUILD',
            'hoppscotch': 'SOURCE_HOPPSCOTCH_ZERO_TAG',
        }
        writes = []
        for row in rows:
            cask = row['case']
            i = request(row['source'], row['short'], row['prior'])
            i = replace(i, source_cask=cask, observation=replace(i.observation, bundle_version=row['build']))
            d = policy.reconcile(i)
            if cask in expected:
                self.assertEqual((d.action, d.version, d.relation, d.verified),
                                 ('WRITE', row['short'], expected[cask], True))
                writes.append(cask)
                if cask == 'hoppscotch':
                    unpinned = policy.reconcile(replace(i, declared_sha256=None))
                    self.assertEqual((unpinned.action, unpinned.reason), ('HOLD', row['prior_reason']))
            else:
                self.assertEqual((d.action, d.reason), ('HOLD', row['prior_reason']), cask)
        self.assertCountEqual(writes, expected)


if __name__ == '__main__':
    unittest.main()
