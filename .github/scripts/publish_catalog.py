"""Publish a consistent catalog after collection and packaging, without network I/O."""
import ast
import json
import os
import re
import subprocess
from datetime import datetime, timezone
from pathlib import Path
from urllib.parse import unquote, urlparse
from request_sources import excluded_app, is_excluded, source_token, fulfilled_recipe

REPACKAGED = {"app", "pkg_in_dmg", "pkg_in_pkg"}


def load(path, default):
    return json.loads(path.read_text()) if path.exists() else default


def original(path):
    result = subprocess.run(["git", "show", f"HEAD:{path.as_posix()}"], capture_output=True)
    return result.stdout if result.returncode == 0 else None


def restore(path):
    """Return False if the previous record is excluded from publication."""
    previous = original(path)
    if is_excluded(path.stem) or (previous and excluded_app(path.stem, json.loads(previous))):
        path.unlink(missing_ok=True)
        return False
    if previous is None:
        path.unlink(missing_ok=True)
    else:
        path.write_bytes(previous)
    return True


def valid_bundle_id(data):
    value = data.get("bundleId")
    return bool(data.get("deprecated") or isinstance(value, str) and value.strip())


def valid_package(data):
    if data.get("type") not in REPACKAGED or data.get("deprecated"):
        return True
    url = urlparse(data.get("url", ""))
    expected = data.get("fileName", "")
    return (url.scheme == "https" and url.hostname == "intunebrew.blob.core.windows.net"
            and url.path.startswith("/pkg/") and expected.endswith(".pkg")
            and unquote(url.path.rsplit("/", 1)[-1]) == expected
            and expected.endswith("_" + str(data.get("version", "")) + ".pkg")
            and bool(re.fullmatch(r"[a-fA-F0-9]{64}", data.get("sha", ""))))


def checksum_progress(previous, progress, direct_checksums, full):
    """Keep the sweep cursor and the last successful verification of current casks."""
    previous = previous if isinstance(previous, dict) else {}
    progress = progress if isinstance(progress, dict) else {}
    old_verified = previous.get("verified")
    verified = ({token: record for token, record in old_verified.items()
                 if isinstance(record, dict) and isinstance(record.get("sha"), str)
                 and direct_checksums.get(token) == record["sha"]}
                if isinstance(old_verified, dict) else {})
    for row in progress.get("results", []):
        token = row.get("token")
        sha = row.get("sha")
        if (row.get("result") == "VERIFIED" and isinstance(sha, str)
                and re.fullmatch(r"[a-f0-9]{64}", sha)
                and direct_checksums.get(token) == sha and isinstance(row.get("date"), str)):
            verified[token] = {"sha": sha, "date": row["date"]}

    record = {"verified": dict(sorted(verified.items()))}
    for source in (progress if full else {}, previous):
        cursor = source.get("lastSwept")
        if isinstance(cursor, str) and re.fullmatch(r"[a-z0-9][a-z0-9+_.@-]{0,199}", cursor):
            record["lastSwept"] = cursor
            break
    for key in ("verifiedCount", "deferredCount"):
        count = (progress if full else {}).get(key, previous.get(key))
        if type(count) is int and count >= 0:
            record[key] = count
    return record


def withdrawn_tokens():
    # Read only literal keys. Importing the collector initializes its HTTP session and timer.
    source = Path(__file__).with_name("collect_app_info.py")
    for node in ast.parse(source.read_text()).body:
        if (isinstance(node, ast.Assign) and isinstance(node.value, ast.Dict)
                and any(isinstance(t, ast.Name) and t.id == "WITHDRAWN_CASKS" for t in node.targets)):
            if all(isinstance(key, ast.Constant) and isinstance(key.value, str) for key in node.value.keys):
                return {key.value for key in node.value.keys}
    raise RuntimeError("Expected WITHDRAWN_CASKS to be a dictionary literal")


def withdrawn_apps(candidates):
    seen = set()
    entries = []
    for app, name in sorted(candidates.items()):
        # Match the website's UTF-16 length and whitespace checks.
        if (not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_.+-]{0,127}", app) or app.lower() in seen
                or not isinstance(name, str) or name != name.strip().strip("\ufeff")
                or re.search(r"[\x00-\x1f\x7f-\x9f\ud800-\udfff]", name)
                or not 1 <= len(name.encode("utf-16-le")) // 2 <= 200):
            key = re.sub(r"[^a-zA-Z0-9_.+-]", "_", app)
            print(f"::warning::Skipping invalid or duplicate withdrawn app: {key}")
            continue
        seen.add(app.lower())
        entries.append({"app": app, "name": name})
    if len(entries) > 500:
        print("::warning::Publishing only the first 500 withdrawn apps")
        entries = entries[:500]
    return entries


def publish(scope="all"):
    report = load(Path("collection-report.json"), {"failures": [], "collisions": []})
    previous = load(Path("catalog-sync.json"), {})
    failures = {}
    failed_casks = {item["cask"] for item in report["failures"] if "cask" in item}
    for item in report["failures"]:
        if item.get("file"):
            failures[Path(item["file"]).name] = item["stage"]
    for item in report["collisions"]:
        failures[Path(item["file_path"]).name] = "identity collision"
        failed_casks.update([item["existing_cask"], item["incoming_cask"]])
    failed_casks = {token for token in failed_casks if not is_excluded(token)}
    removed = set()
    for path in Path("Apps").glob("*.json"):
        data = {} if is_excluded(path.stem) else load(path, {})
        if excluded_app(path.stem, data):
            path.unlink()
            removed.add(path.stem)
        elif source_token(data) in failed_casks:
            failures[path.name] = "collection"
    packaging = Path("packaging-failed-apps.txt")
    if packaging.exists():
        for name in packaging.read_text().splitlines():
            if name.strip():
                failures[Path(name).name + ".json"] = "packaging"
    for name in list(failures):
        path = Path("Apps") / name
        if path.stem in removed or not restore(path):
            removed.add(path.stem)
            del failures[name]

    try:
        tokens = withdrawn_tokens()
    except Exception:
        # The website hint must never block catalog updates.
        print("::warning::Could not read WITHDRAWN_CASKS, omitting withdrawnApps")
        tokens = None
    withdrawn = {}
    apps = {}
    direct_checksums = {}
    updates = []
    for path in sorted(Path("Apps").glob("*.json")):
        data = load(path, {})
        validation = ("bundle ID validation" if not valid_bundle_id(data) else
                      "package validation" if not valid_package(data) else None)
        if validation:
            failures[path.name] = validation
            if not restore(path):
                removed.add(path.stem)
                del failures[path.name]
                continue
            if not path.exists():
                continue
            data = load(path, {})
        if data.get("deprecated") or not valid_bundle_id(data) or not valid_package(data):
            token = data.get("homebrew_cask") or data.get("custom_source")
            if tokens and isinstance(token, str) and token in tokens:
                withdrawn[path.stem] = data.get("name")
            continue
        apps[path.stem] = f"https://raw.githubusercontent.com/ugurkocde/IntuneBrew/main/Apps/{path.name}"
        if data.get("homebrew_cask") and data.get("type") not in REPACKAGED:
            direct_checksums[data["homebrew_cask"]] = data.get("sha")
        if path.stem == 'azure_cli' and fulfilled_recipe(data) and data.get('packaging_recipe') == 'azure-cli-universal-v1':
            alias = Path('Formulas/azure-cli.json')
            alias.parent.mkdir(exist_ok=True)
            alias.write_text(json.dumps(data, indent=2) + '\n')
        old_bytes = original(path)
        old = json.loads(old_bytes) if old_bytes else {}
        if old.get("version") and data.get("version") != old["version"]:
            updates.append({"appName": path.stem.replace("_", " "), "previousVersion": old["version"],
                            "newVersion": data["version"], "changelog": data.get("changelog"),
                            "logoUrl": f"https://raw.githubusercontent.com/ugurkocde/IntuneBrew/main/Logos/{path.stem}.png"})
    if not apps:
        raise RuntimeError("Refusing to publish an empty catalog")
    # A failed request with no existing file must still appear in the report.
    for token in failed_casks:
        if not any(source_token(load(p, {})) == token for p in Path("Apps").glob("*.json")):
            failures[f"cask:{token}"] = "collection"
    if len(failures) >= len(apps):
        raise RuntimeError("Collection failed for most of the catalog; keeping the published snapshot")
    now = datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")
    failed = [{"app": name.removesuffix(".json"), "stage": stage} for name, stage in sorted(failures.items())]
    full = scope == "all"
    # A scoped app addition must not refresh the age or health of a full sync.
    if not full:
        failed_previous = [item for item in previous.get("failedApps", [])
                           if not is_excluded(item["app"].removeprefix("cask:")) and item["app"] not in removed]
    state = {
        "schemaVersion": 1,
        "lastPublishedAt": now,
        "lastFullSyncAt": now if full else previous.get("lastFullSyncAt"),
        "lastSuccessfulSyncAt": now if full and not failed else previous.get("lastSuccessfulSyncAt"),
        "status": ("degraded" if failed else "healthy") if full else previous.get("status", "unknown"),
        "failedApps": failed if full else failed_previous,
        "appCount": len(apps),
        "runUrl": f"https://github.com/ugurkocde/IntuneBrew/actions/runs/{os.environ['GITHUB_RUN_ID']}" if os.environ.get("GITHUB_RUN_ID") else None,
    }
    if tokens is not None:
        state["withdrawnApps"] = withdrawn_apps(withdrawn)
    # Carry only the bounded progress cursor, never treat it as identity proof.
    # Scoped runs do not move the cursor of the full-catalog backfill.
    progress = report.get("identityBackfill") if full else None
    cursor = progress.get("lastAttempted") if isinstance(progress, dict) else None
    if not isinstance(cursor, str) or not re.fullmatch(r"[a-z0-9][a-z0-9+_.@-]{0,199}", cursor):
        progress = previous.get("identityBackfill")
        cursor = progress.get("lastAttempted") if isinstance(progress, dict) else None
    if isinstance(cursor, str) and re.fullmatch(r"[a-z0-9][a-z0-9+_.@-]{0,199}", cursor):
        state["identityBackfill"] = {"lastAttempted": cursor}
    if "checksumVerification" in report or "checksumVerification" in previous:
        state["checksumVerification"] = checksum_progress(
            previous.get("checksumVerification"), report.get("checksumVerification"), direct_checksums, full)
    Path("supported_apps.json").write_text(json.dumps(apps, indent=4) + "\n")
    Path("catalog-sync.json").write_text(json.dumps(state, indent=2) + "\n")
    # Preserve the last change list on a quiet scan, but record a genuine check.
    old_feed = load(Path("latest-updates.json"), {"updates": []})

    def omitted(name):
        return is_excluded(name) or name.replace(" ", "_") in removed

    feed = {"lastChecked": state["lastFullSyncAt"], "updates": updates or [
        item for item in old_feed.get("updates", []) if not omitted(item["appName"])
    ]}
    Path("latest-updates.json").write_text(json.dumps(feed, indent=2) + "\n")
    readme = Path("README.md")
    if readme.exists():
        section = "## 🔄 Latest Updates\n\n*Last checked: " + str(feed["lastChecked"]) + "*\n\n"
        section += "| Application | Previous Version | New Version |\n|---|---|---|\n"
        for update in feed["updates"]:
            section += f"| {update['appName']} | {update['previousVersion']} | {update['newVersion']} |\n"
        if failed:
            section += f"\n{len(failed)} app updates could not be published. See [catalog sync status](catalog-sync.json).\n"
        readme_text = re.sub(r"Apps_Available-\d+-", f"Apps_Available-{len(apps)}-", readme.read_text())

        # A scoped build may retain the old supported applications table.
        def keep_row(line):
            if not line.startswith("|"):
                return True
            cell = line.split("|", 2)[1]
            return not omitted(re.sub(r"^\s*(?:<img [^>]+>|❌)\s*", "", cell).strip())

        readme_text = "".join(line for line in readme_text.splitlines(keepends=True) if keep_row(line))
        readme.write_text(re.sub(r"## 🔄 Latest Updates.*?(?=## ✨ Features)", section + "\n", readme_text, flags=re.S))
    summary = f"Catalog published: {len(apps)} apps, {len(updates)} new versions, {len(failed)} retained failures.\n"
    summary += "\n".join(f"- {item['app']}: {item['stage']} (previous entry retained or new entry omitted)" for item in failed)
    Path("catalog-sync-report.md").write_text(summary + "\n")
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as output:
            output.write(summary + "\n")
    return state, feed


if __name__ == "__main__":
    publish(os.environ.get("BUILD_SCOPE", "all"))
