"""Pure, conservative relationships between cask releases and DMG detection text."""
from dataclasses import dataclass
import re


INSPECTOR_VERSION = "dmg-inspector/1"
IDENTITY_INSPECTOR_VERSION = "dmg-identity/1"
SIGNED_INSPECTOR_VERSION = "signed-dmg-inspector/1"
# Numeric builds are distributed at 0d32caa; strict hex core ordering is
# deployed and freshly verified in Website 5ef96c2, with Runbook CVE support.
CATALOG_CONSUMER_CAPABILITIES = frozenset({"decorated_text", "plus_build", "paren_hex", "unraid_revision"})
_CORE = r"[0-9]+(?:\.[0-9]+)*"
_CANON = r"(?:0|[1-9][0-9]*)"
_BOUNDED_COMPONENT = r"(?:0|[1-9][0-9]{0,8})"
_BOUNDED_TRIPLET = _BOUNDED_COMPONENT + r"(?:\." + _BOUNDED_COMPONENT + r"){2}"
_BRAVE_RELEASE = r"1\." + _BOUNDED_COMPONENT + r"\." + _BOUNDED_COMPONENT
_BRAVE_LEGACY = re.compile(_BRAVE_RELEASE + r"\.0")
_BRAVE_CASK = re.compile(rf"({_BRAVE_RELEASE})\.0,({_BOUNDED_COMPONENT}\.{_BOUNDED_COMPONENT})")
_BRAVE_BUNDLE = re.compile(rf"[1-9][0-9]{{2,8}}\.({_BRAVE_RELEASE})")
_HOPPSCOTCH_TAG = re.compile(rf"({_BOUNDED_TRIPLET})-0")
_XMIND_CASK = re.compile(r"([0-9]{2}\.[0-9]{2}\.[0-9]{5})-(20[0-9]{10})")
_PRERELEASE_CASK_PARTS = frozenset({"alpha", "beta", "dev", "developer", "canary", "nightly",
                                    "preview", "rc", "unstable", "insider", "insiders",
                                    "prerelease", "testing"})


@dataclass(frozen=True)
class BundleObservation:
    artifact_sha256: str
    bundle_id: str
    short_version: str
    bundle_version: str = None
    inspector: str = INSPECTOR_VERSION


@dataclass(frozen=True)
class SignedBundleObservation(BundleObservation):
    inspector: str = SIGNED_INSPECTOR_VERSION
    team_id: str = None


@dataclass(frozen=True)
class InspectionRefusal:
    code: str
    integrity: bool
    artifact_sha256: str = None


@dataclass(frozen=True)
class PriorEntry:
    version: str = None
    sha: str = None
    url: str = None


@dataclass(frozen=True)
class ReconcileInput:
    source_release: str
    legacy_version: str
    declared_sha256: str
    url: str
    bundle_id: str
    prior: PriorEntry = None
    observation: object = None
    consumer_caps: frozenset = CATALOG_CONSUMER_CAPABILITIES
    source_cask: str = None
    vendor_sha256: str = None


@dataclass(frozen=True)
class RecoveryInput:
    current_status: int
    source_release: str
    declared_sha256: str
    stable_url: str
    resolved_url: str
    bundle_id: str
    team_id: str
    observation: object
    vendor_sha256: str = None
    prior: PriorEntry = None


@dataclass(frozen=True)
class Decision:
    action: str
    version: str = None
    sha: str = None
    relation: str = None
    reason: str = ""
    verified: bool = False


def generic_legacy_truncate(raw):
    return raw.split(",")[0].split("_")[0]


def _sha(value):
    return isinstance(value, str) and re.fullmatch(r"[0-9a-f]{64}", value) is not None


def versioned_dmg_url(url, version):
    """Only explicit numeric release filenames, without encoded/ambiguous URL forms."""
    numeric = _BOUNDED_COMPONENT + r"(?:\." + _BOUNDED_COMPONENT + r")*"
    if (type(url) is not str or type(version) is not str or not 0 < len(version) <= 64
            or not re.fullmatch(numeric, version)
            or not re.fullmatch(r'https://[A-Za-z0-9.-]+(?::443)?/[A-Za-z0-9_./+~-]+\.dmg', url)):
        return False
    return re.search(r'(?<![0-9.])'+re.escape(version)+r'(?=\.dmg$|[^0-9.])',
                     url.rsplit('/', 1)[-1]) is not None


def availability_recovery(i):
    """The explicit availability rollback lane; ordinary reconciliation is unchanged."""
    obs = i.observation
    numeric = _BOUNDED_COMPONENT + r"(?:\." + _BOUNDED_COMPONENT + r")*"
    def number(value):
        if type(value) is str and 0 < len(value) <= 64 and re.fullmatch(numeric, value):
            return tuple(int(part) for part in value.split('.'))
        return None
    source = number(i.source_release)
    short = number(obs.short_version) if isinstance(obs, SignedBundleObservation) else None
    if (type(i.current_status) is not int or i.current_status not in {404, 410}
            or not _sha(i.declared_sha256) or not source or not short
            or obs.inspector != SIGNED_INSPECTOR_VERSION or not _sha(obs.artifact_sha256)
            or not i.bundle_id or obs.bundle_id != i.bundle_id
            or type(i.team_id) is not str or not re.fullmatch(r'[A-Z0-9]{10}', i.team_id)
            or obs.team_id != i.team_id or type(i.stable_url) is not str
            or type(i.resolved_url) is not str or i.stable_url == i.resolved_url
            or not versioned_dmg_url(i.resolved_url, obs.short_version)):
        return Decision('HOLD', reason='RECOVERY_UNPROVEN')
    if i.vendor_sha256 is not None and i.vendor_sha256 != obs.artifact_sha256:
        return Decision('HOLD', reason='VENDOR_CHECKSUM_MISMATCH')
    width = max(len(source), len(short))
    if short + (0,) * (width - len(short)) > source + (0,) * (width - len(source)):
        return Decision('HOLD', reason='RECOVERY_VERSION_AHEAD')
    action = 'WRITE'
    if i.prior and i.prior.version == obs.short_version:
        action = ('NOOP' if i.prior.sha == obs.artifact_sha256 and i.prior.url == i.resolved_url
                  else 'REFRESH')
    return Decision(action, obs.short_version, obs.artifact_sha256, 'AVAILABILITY_RECOVERY',
                    'VERIFIED_VENDOR_STABLE_RECOVERY', True)


def plan(i):
    """Called only for eligible vendor DMGs; never reuses positive metadata."""
    if i.source_cask == "unraid-usb-creator":
        # This source must prove its strict URL/build relation and capability,
        # including when prior catalog text or a checksum happens to match.
        return Decision("INSPECT", reason="UNRAID_REVISION_REQUIRES_OBSERVATION")
    if (i.prior and _sha(i.declared_sha256) and i.declared_sha256 == i.prior.sha
            and i.url == i.prior.url):
        return Decision("NOOP", i.prior.version, i.prior.sha, reason="SAME_PINNED_ARTIFACT")
    if i.prior and i.legacy_version == i.prior.version:
        return Decision("LEGACY", i.legacy_version, reason="UNCHANGED_LEGACY_VERSION")
    return Decision("INSPECT", reason="CHANGED_DETECTION_VERSION")


def identity_plan(evidence, url, declared, entry_sha, app_name, bundle_id):
    """Reuse only identity proof bound to the complete current artifact selection.

    For no_check sources this proves the catalog-pinned bytes, not today's URL
    contents. A changed catalog digest always invalidates that proof.
    """
    expected = {"inspector": IDENTITY_INSPECTOR_VERSION,
                "artifactSha256": entry_sha, "url": url,
                "appName": app_name, "bundleId": bundle_id}
    if (_sha(entry_sha) and (declared is None or declared == entry_sha)
            and type(bundle_id) is str and re.fullmatch(r'[A-Za-z0-9_.-]{1,200}', bundle_id)
            and isinstance(evidence, dict) and evidence == expected):
        return "REUSE"
    return "INSPECT"


def reconcile_identity(i, prior_bundle_id):
    """Keep version proof separate from a correction of the same pinned bytes."""
    decision = reconcile(i)
    known = (bool(prior_bundle_id) and isinstance(i.observation, BundleObservation)
             and i.observation.bundle_id == i.bundle_id)
    changed = known and i.bundle_id != prior_bundle_id
    same = (isinstance(i.observation, BundleObservation) and i.prior and _sha(i.prior.sha)
            and (i.declared_sha256 is None or i.declared_sha256 == i.prior.sha)
            and i.prior.sha == i.observation.artifact_sha256
            and i.url == i.prior.url and i.legacy_version == i.prior.version)
    version_policy_hold = decision.action == "HOLD" and decision.reason in {
        "RELATION_UNPROVEN", "EQUAL_ORDER_TEXT_DIFFERS", "PRIOR_ORDER_UNKNOWN",
        "DETECTION_REGRESSION", "CONSUMER_CAPABILITY_PENDING"}
    if (known and same and i.observation.inspector == INSPECTOR_VERSION
            and ((changed and decision.action in {"NOOP", "REFRESH"})
                 or version_policy_hold)):
        return Decision("IDENTITY_CORRECTION", i.prior.version, i.prior.sha,
                        decision.relation,
                        "IDENTITY_CHANGED_SAME_ARTIFACT" if decision.verified
                        else "IDENTITY_ONLY_VERSION_UNPROVEN", decision.verified)
    legacy = plan(i)
    if (known and not changed and version_policy_hold
            and legacy.action in {"NOOP", "LEGACY"}):
        # Observing an unchanged identity must not add a version claim or a
        # version hold to the pre-existing unchanged-version legacy lane.
        # NOOP may deliberately retain the prior version even when the cask's
        # text advanced. Preserve that exact decision, not the new cask text.
        return Decision("LEGACY_PASS", legacy.version, legacy.sha or i.observation.artifact_sha256,
                        reason="IDENTITY_MATCH_LEGACY_VERSION", verified=False)
    if changed and decision.action == "HOLD":
        return Decision("HOLD", reason="IDENTITY_MISMATCH_HELD")
    return decision


def relationship(raw, short):
    """Every accepted non-padding character is present in the raw release."""
    if not isinstance(raw, str) or not isinstance(short, str) or len(raw) > 256:
        return None
    if re.fullmatch(_CORE, raw) and re.fullmatch(_CORE, short):
        longer, shorter = sorted((raw, short), key=len, reverse=True)
        if longer.startswith(shorter) and re.fullmatch(r"(?:\.0)+", longer[len(shorter):]):
            return "PAD"
    fields = raw.split(",")
    if (len(fields) < 2 or not re.fullmatch(_CORE, fields[0])
            or not re.fullmatch(r"[A-Za-z0-9]+(?:\.[A-Za-z0-9]+)*", fields[1])
            or not all(re.fullmatch(_CANON, f) for f in fields[2:])):
        return None
    core, extra = fields[:2]
    if re.fullmatch(_CANON, extra):
        if "." in core and short == core + "+" + extra:
            return "RENDER_PLUS"
        if short == core + " (build " + extra + ")":
            return "RENDER_PAREN_BUILD"
    if re.fullmatch(r"stable(?:\." + _CANON + r")?", extra) and short == core + "-" + extra:
        return "RENDER_CHANNEL"
    return None


def build_relationship(raw, short, build):
    """Bind numeric source components to the same bundle's short and build text."""
    if (type(raw) is not str or type(short) is not str or type(build) is not str
            or len(raw) > 256 or len(short) > 64 or len(build) > 64
            or not build.isprintable()):
        return None
    numeric = _CANON + r"(?:\." + _CANON + r")*"
    if not re.fullmatch(_CANON + r"(?:\." + _CANON + r")+", short):
        return None
    if re.fullmatch(numeric, raw) and build == raw and raw.startswith(short + "."):
        return "SOURCE_BUILD_EXACT"
    fields = raw.split(",")
    if (len(fields) in {1, 2} and (len(fields) == 1 or fields[1] == short)
            and re.fullmatch(numeric, fields[0]) and re.fullmatch(_CANON, build)
            and fields[0] == short + "." + build):
        return "SOURCE_SHORT_DOT_BUILD"
    return None


def numeric_suffix_relationship(raw, short, build):
    """Recognize extra numeric bundle components; callers must bind a vendor hash."""
    if (type(raw) is not str or type(short) is not str or type(build) is not str
            or len(raw) > 64 or len(short) > 64 or short != build):
        return None
    numeric = _BOUNDED_COMPONENT + r"(?:\." + _BOUNDED_COMPONENT + r")*"
    if (re.fullmatch(numeric, raw) and re.fullmatch(numeric, short)
            and short.startswith(raw + ".")):
        return "VENDOR_CHECKED_NUMERIC_SUFFIX"
    return None


def hyphen_build_relationship(raw, short, build, cask):
    """Bind a stable cask's triplet-build release to exact same-file bundle text.

    The selected stable Homebrew cask is the accepted channel authority. Numeric
    suffixes alone cannot exclude prereleases: 1.2.3-1 may pass this rule and a
    later 1.2.3 final release would refresh, rather than offer another update.
    Explicit prerelease/versioned casks do not gain that channel assumption.
    """
    if (type(raw) is not str or type(short) is not str or type(build) is not str
            or type(cask) is not str or len(raw) > 256 or len(short) > 64
            or len(build) > 64 or len(cask) > 128 or not build.isprintable()
            or not re.fullmatch(r"[a-z0-9]+(?:-[a-z0-9]+)*", cask)
            or _PRERELEASE_CASK_PARTS.intersection(cask.split("-"))):
        return None
    match = re.fullmatch(r"(" + _BOUNDED_TRIPLET + r")-([1-9][0-9]{0,17})", raw)
    if match and short == match[1] and build in {match[2], short + "." + match[2]}:
        return "SOURCE_HYPHEN_BUILD"
    return None


def _paren_hex_core(value):
    """Read only the bounded canonical core of a strict uppercase hex annotation."""
    if type(value) is not str or len(value) > 64:
        return None
    core = _BOUNDED_COMPONENT + r"(?:\." + _BOUNDED_COMPONENT + r")+"
    match = re.fullmatch(r"(" + core + r")\(([0-9A-F]{4})\)", value)
    if match and re.search(r"[A-F]", match[2]):
        return tuple(int(part) for part in match[1].split("."))
    return None


def _cask_format_relationship(cask, raw, short, build):
    """Compare only documented spellings of the same vendor release."""
    if cask == "brave-browser":
        # The short version prefixes Brave's triplet with the Chromium major.
        # Homebrew appends .0 to the triplet and lists the Sparkle build after a comma.
        source, bundle = _BRAVE_CASK.fullmatch(raw), _BRAVE_BUNDLE.fullmatch(short)
        if source and bundle and source[1] == bundle[1] and source[2] == build:
            return "SOURCE_BRAVE_CHROMIUM_PREFIX"
    elif cask == "hoppscotch":
        # The desktop release tag adds a literal -0 to the version in Tauri's
        # config. Only that tag spelling and a match in both plist fields qualify.
        source = _HOPPSCOTCH_TAG.fullmatch(raw)
        if source and source[1] == short == build:
            return "SOURCE_HOPPSCOTCH_ZERO_TAG"
    elif cask == "xmind":
        # The DMG filename carries a minute-resolution timestamp. Match all
        # twelve digits in CFBundleVersion, which appends a literal zero.
        source = _XMIND_CASK.fullmatch(raw)
        if source and source[1] == short and source[2] + "0" == build:
            return "SOURCE_XMIND_BUILD_TIMESTAMP"
    return None


def paren_hex_build_relationship(raw, short, build):
    """Bind every release character to both same-file bundle version fields."""
    if (type(raw) is not str or type(short) is not str or type(build) is not str
            or len(raw) > 256 or len(short) > 64 or len(build) > 64 or build != raw):
        return None
    core = _BOUNDED_COMPONENT + r"(?:\." + _BOUNDED_COMPONENT + r")+"
    if (re.fullmatch(core, raw) and _paren_hex_core(short) is not None
            and re.fullmatch(re.escape(raw) + r"\([0-9A-F]{4}\)", short)):
        return "SOURCE_PAREN_HEX_BUILD"
    return None


def unraid_revision_relationship(raw, short, build, cask, url, declared, obs_sha):
    """One checksum-bound vendor spelling; never normalize its detection text."""
    if cask != "unraid-usb-creator" or not isinstance(raw, str):
        return None
    match = re.fullmatch(r"(" + _BOUNDED_COMPONENT + r"(?:\." + _BOUNDED_COMPONENT
                         + r"){3}),(" + _BOUNDED_COMPONENT + r")", raw)
    if not match or not _sha(declared) or declared != obs_sha:
        return None
    version = f"v{match[1]}-unraid.{match[2]}"
    expected_url = ("https://github.com/unraid/usb-creator-next/releases/download/"
                    + version + "/Unraid.USB.Creator-" + version + ".dmg")
    return ("SOURCE_UNRAID_REVISION" if url == expected_url and short == build == version
            else None)


def _unraid_revision_detection(value):
    if not isinstance(value, str):
        return None
    match = re.fullmatch(r"v(" + _BOUNDED_COMPONENT + r"(?:\." + _BOUNDED_COMPONENT
                         + r"){3})-unraid\.(" + _BOUNDED_COMPONENT + r")", value)
    return tuple(int(part) for part in match[1].split(".")) + (int(match[2]),) if match else None


def parse_detection(value):
    if not isinstance(value, str) or len(value) > 256:
        return None
    match = re.fullmatch(r"(" + _CORE + r")(?:\+" + _CANON
                         + r"| \(build " + _CANON + r"\)|-stable(?:\." + _CANON + r")?)?", value)
    return tuple(int(part) for part in match[1].split(".")) if match else None



def _stable_ordinal(value):
    """Order only canonical triplet stable ordinals, without widening detection parsing."""
    if type(value) is not str:
        return None
    match = re.fullmatch(r"(" + _BOUNDED_TRIPLET + r")-stable\.(" + _BOUNDED_COMPONENT + r")", value)
    return (tuple(int(part) for part in match[1].split(".")), int(match[2])) if match else None


def reconcile(i):
    obs = i.observation
    if isinstance(obs, InspectionRefusal):
        if obs.integrity or i.source_cask == "unraid-usb-creator":
            return Decision("HOLD", reason=obs.code)
        # Existing unreadable-artifact behavior, never a newly inferred version.
        return Decision("LEGACY_PASS", i.legacy_version, obs.artifact_sha256,
                        reason=obs.code, verified=False)
    if (not isinstance(obs, BundleObservation) or obs.bundle_id != i.bundle_id
            or obs.inspector != INSPECTOR_VERSION or not _sha(obs.artifact_sha256)
            or (i.declared_sha256 is not None and i.declared_sha256 != obs.artifact_sha256)):
        return Decision("HOLD", reason="OBSERVATION_INCONSISTENT")
    if (not isinstance(i.source_release, str) or not isinstance(obs.short_version, str)
            or not 0 < len(obs.short_version) <= 64 or not obs.short_version.isprintable()):
        return Decision("HOLD", reason="RELATION_UNPROVEN")
    if i.source_cask == "unraid-usb-creator":
        relation = unraid_revision_relationship(i.source_release, obs.short_version,
                                               obs.bundle_version, i.source_cask, i.url,
                                               i.declared_sha256, obs.artifact_sha256)
    elif i.legacy_version != generic_legacy_truncate(i.source_release):
        relation = "BRANCH_EXACT" if obs.short_version == i.legacy_version else None
    elif obs.short_version == i.legacy_version:
        relation = "EXACT"
    else:
        relation = (relationship(i.source_release, obs.short_version)
                    or build_relationship(i.source_release, obs.short_version, obs.bundle_version)
                    or hyphen_build_relationship(i.source_release, obs.short_version,
                                                 obs.bundle_version, i.source_cask)
                    or paren_hex_build_relationship(i.source_release, obs.short_version, obs.bundle_version)
                    or (numeric_suffix_relationship(i.source_release, obs.short_version, obs.bundle_version)
                        if _sha(i.vendor_sha256)
                        and i.vendor_sha256 == i.declared_sha256 == obs.artifact_sha256 else None)
                    or (_cask_format_relationship(i.source_cask, i.source_release, obs.short_version,
                                                  obs.bundle_version)
                        if i.bundle_id and i.declared_sha256 == obs.artifact_sha256 else None))
    if (relation is None and i.source_cask == "anki" and i.bundle_id
            and i.declared_sha256 == obs.artifact_sha256):
        match = re.fullmatch(r"([0-9]+)\.0([1-9])\.([0-9]+)", i.source_release)
        if match and obs.short_version == f"{match[1]}.{match[2]}.{match[3]}":
            relation = "SOURCE_ANKI_MONTH_PADDING"
    if relation is None:
        return Decision("HOLD", reason="RELATION_UNPROVEN")
    required = {"RENDER_PLUS": "plus_build", "RENDER_PAREN_BUILD": "decorated_text",
                "RENDER_CHANNEL": "decorated_text", "SOURCE_PAREN_HEX_BUILD": "paren_hex",
                "SOURCE_UNRAID_REVISION": "unraid_revision"}.get(relation)
    if required and required not in i.consumer_caps:
        return Decision("HOLD", relation=relation, reason="CONSUMER_CAPABILITY_PENDING")
    short, digest = obs.short_version, obs.artifact_sha256
    if i.prior:
        if short == i.prior.version:
            action = "NOOP" if digest == i.prior.sha and i.url == i.prior.url else "REFRESH"
            return Decision(action, short, digest, relation, "EXACT_TEXT_UNCHANGED", True)
        new, old = parse_detection(short), parse_detection(i.prior.version)
        if relation == "SOURCE_UNRAID_REVISION":
            new, old = _unraid_revision_detection(short), _unraid_revision_detection(i.prior.version)
        if relation == "SOURCE_PAREN_HEX_BUILD":
            new = _paren_hex_core(short)
            if old is None:
                old = _paren_hex_core(i.prior.version)
        if relation == "SOURCE_BRAVE_CHROMIUM_PREFIX" and old is not None:
            prior = i.prior.version
            new_release = new[1:]
            if _BRAVE_LEGACY.fullmatch(prior):
                old_release = old[:-1]
            elif _BRAVE_BUNDLE.fullmatch(prior):
                old_release = old[1:]
            else:
                old_release = None
            if old_release is None:
                old = None
            elif new_release <= old_release:
                # Check that the Brave release advances. The final numeric
                # tuple comparison also rejects a lower Chromium major.
                reason = "DETECTION_REGRESSION" if new_release < old_release else "EQUAL_ORDER_TEXT_DIFFERS"
                return Decision("HOLD", relation=relation, reason=reason)
        if old is None and isinstance(i.prior.version, str):
            prior_format = {"SOURCE_HOPPSCOTCH_ZERO_TAG": _HOPPSCOTCH_TAG,
                            "SOURCE_XMIND_BUILD_TIMESTAMP": _XMIND_CASK}.get(relation)
            if prior_format:
                # A strict advance in the release core is required across spellings.
                prior = prior_format.fullmatch(i.prior.version)
                if prior:
                    old = parse_detection(prior[1])
        if relation == "SOURCE_HYPHEN_BUILD" and old is None and type(i.prior.version) is str:
            # Compare only the release core, whose strict advance wins under
            # both prerelease and build interpretations of the old suffix.
            prior = re.fullmatch(r"(" + _BOUNDED_TRIPLET + r")-(?:0|[1-9][0-9]{0,17})",
                                 i.prior.version)
            if prior:
                old = tuple(int(part) for part in prior[1].split("."))
        if new is None or old is None:
            if relation not in {"EXACT", "BRANCH_EXACT"}:
                return Decision("HOLD", relation=relation, reason="PRIOR_ORDER_UNKNOWN")
            # Preserve today's exact-match lane for opaque legacy version formats.
        else:
            n = max(len(new), len(old))
            new, old = new + (0,) * (n - len(new)), old + (0,) * (n - len(old))
            if new == old and relation == "RENDER_CHANNEL":
                current_ordinal, prior_ordinal = _stable_ordinal(short), _stable_ordinal(i.prior.version)
                if current_ordinal and prior_ordinal and current_ordinal[0] == prior_ordinal[0]:
                    if current_ordinal[1] > prior_ordinal[1]:
                        return Decision("WRITE", short, digest, relation, "PROVEN_DETECTION_TEXT", True)
                    if current_ordinal[1] < prior_ordinal[1]:
                        return Decision("HOLD", relation=relation, reason="DETECTION_REGRESSION")
            if new <= old:
                reason = "DETECTION_REGRESSION" if new < old else "EQUAL_ORDER_TEXT_DIFFERS"
                return Decision("HOLD", relation=relation, reason=reason)
    return Decision("WRITE", short, digest, relation, "PROVEN_DETECTION_TEXT", True)
