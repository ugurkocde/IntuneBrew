#!/usr/bin/env python3
"""Publish generated catalog changes without rebasing whole JSON documents."""
import ast
import json
import pathlib
import subprocess
import tempfile
import time
import sys
from urllib.parse import quote

MISSING = object()
PATHS = ['Apps/*.json', 'Formulas/azure-cli.json', 'supported_apps.json', 'README.md', 'catalog-sync.json', 'latest-updates.json']


def git(*args, cwd=None, check=True):
    return subprocess.run(['git', *args], cwd=cwd, check=check, capture_output=True)


def merge_json(base, generated, current, path=''):
    if generated == base:
        return current
    if current == base or generated == current:
        return generated
    if all(isinstance(value, dict) for value in (base, generated, current)):
        result = {}
        for key in sorted(base.keys() | generated.keys() | current.keys()):
            value = merge_json(base.get(key, MISSING), generated.get(key, MISSING), current.get(key, MISSING), f'{path}/{key}')
            if value is not MISSING:
                result[key] = value
        return result
    raise ValueError(f'Concurrent changes to the same catalog field: {path}. Run a fresh build.')


def content_at(ref, path):
    result = git('show', f'{ref}:{path}', check=False)
    return result.stdout if result.returncode == 0 else None


def exclusions_at(ref):
    """Read the literal policy without executing code from another revision."""
    path = '.github/scripts/request_sources.py'
    source = content_at(ref, path)
    if source is None:
        # Distinguish a revision predating the module from a failed blob read.
        if not git('ls-tree', ref, '--', path).stdout:
            return {}
        raise ValueError(f'Cannot read EXCLUDED_CASKS at {ref}')
    try:
        tree = ast.parse(source)
        targets = [node for node in ast.walk(tree) if isinstance(node, ast.Name)
                   and node.id == 'EXCLUDED_CASKS' and isinstance(node.ctx, ast.Store)]
        if not targets:
            return {}
        for node in tree.body:
            if isinstance(node, ast.Assign) and len(targets) == 1 and node.targets == targets:
                policy = ast.literal_eval(node.value)
                if isinstance(policy, dict) and all(isinstance(k, str) and isinstance(v, str)
                                                    for k, v in policy.items()):
                    return policy
    except (SyntaxError, ValueError, TypeError) as error:
        raise ValueError(f'Cannot read EXCLUDED_CASKS at {ref}') from error
    raise ValueError(f'Cannot read EXCLUDED_CASKS at {ref}')


def merge_content(path, base, generated, current):
    if path.startswith('Apps/') and generated is not None:
        from request_sources import excluded_app
        if excluded_app(pathlib.Path(path).stem, json.loads(generated)):
            raise ValueError('Excluded from catalog at owner request.')
    if generated == base:
        return current
    if current == base or generated == current:
        return generated
    if path == '.github/pending-requests.json':
        def requests_by_issue(value):
            return {str(entry['issue']): entry for entry in json.loads(value or b'[]')}
        result = merge_json(requests_by_issue(base), requests_by_issue(generated), requests_by_issue(current), path)
        return (json.dumps(list(result.values()), indent=2) + '\n').encode()
    if path.endswith('.json'):
        decode = lambda value: json.loads(value) if value is not None else MISSING
        result = merge_json(decode(base), decode(generated), decode(current), path)
        if isinstance(result, dict):
            package_root = 'https://intunebrew.blob.core.windows.net/pkg/packages/'
            url = result.get('url', '')
            if isinstance(url, str) and url.startswith(package_root):
                suffix = quote(f"{str(result.get('sha', '')).lower()}/{result.get('fileName', '')}")
                if url != package_root + suffix:
                    raise ValueError(f'Concurrent changes to package URL or checksum in {path}. Run a fresh build.')
        if path.startswith('Apps/') and isinstance(result, dict):
            built = decode(generated)
            proof = result.get('bundleIdEvidence')
            if isinstance(proof, dict) and proof.get('inspector') == 'pkgutil-v1' and (
                    proof.get('bundleId') != result.get('bundleId')
                    or ('appVersion' in proof and proof['appVersion'] != result.get('version'))
                    or ('packageIdentifier' in proof and (
                        ('packageIdentifier' in result and proof['packageIdentifier'] != result['packageIdentifier'])
                        or not proof.get('packageVersion') or proof['packageVersion'] != result.get('version')))
                    or proof.get('artifactSha256') != result.get('sha')
                    or proof.get('url') != result.get('url')):
                raise ValueError(f'Concurrent package identity change in {path}. Rebuild the package.')
            if isinstance(built, dict) and built.get('packageIdentifier') and result.get('bundleId') != built['packageIdentifier']:
                raise ValueError(f'Concurrent CLI package identifier change in {path}. Rebuild the package.')
        return None if result is MISSING else (json.dumps(result, indent=2, ensure_ascii=False) + '\n').encode()
    if None in (base, generated, current):
        raise ValueError(f'Concurrent addition/removal of {path}. Run a fresh build.')
    with tempfile.TemporaryDirectory() as directory:
        files = [pathlib.Path(directory) / name for name in ('generated', 'base', 'current')]
        for file, content in zip(files, (generated, base, current)):
            file.write_bytes(content)
        result = git('merge-file', '-p', *map(str, files), check=False)
        if result.returncode:
            raise ValueError(f'Concurrent changes to {path}. Run a fresh build.')
        return result.stdout


def main(pending=False, approval=False):
    selected_paths = (['.github/scripts/collect_app_info.py', '.github/pending-requests.json'] if approval
                      else ['.github/pending-requests.json'] if pending else PATHS)
    base_ref = git('rev-parse', 'HEAD').stdout.decode().strip()
    changed = git('diff', '--name-only', '-z', 'HEAD', '--', *selected_paths).stdout
    untracked = git('ls-files', '--others', '--exclude-standard', '-z', '--', *selected_paths).stdout
    paths = sorted(set(p.decode() for p in (changed + untracked).split(b'\0') if p))
    if not paths:
        print('No catalog changes to publish.')
        return
    snapshot = {path: (content_at(base_ref, path), pathlib.Path(path).read_bytes() if pathlib.Path(path).exists() else None) for path in paths}
    for attempt in range(5):
        git('fetch', 'origin', 'main')
        target = git('rev-parse', 'FETCH_HEAD').stdout.decode().strip()
        if not pending and exclusions_at(base_ref) != exclusions_at(target):
            raise ValueError('Catalog exclusions changed. Run a fresh build.')
        with tempfile.TemporaryDirectory(prefix='catalog-publish-') as directory:
            worktree = pathlib.Path(directory) / 'checkout'
            git('worktree', 'add', '--detach', str(worktree), target)
            try:
                for path, (base, generated) in snapshot.items():
                    merged = merge_content(path, base, generated, content_at(target, path))
                    destination = worktree / path
                    if merged is None:
                        destination.unlink(missing_ok=True)
                    else:
                        destination.parent.mkdir(parents=True, exist_ok=True)
                        destination.write_bytes(merged)
                git('add', '--', *paths, cwd=worktree)
                if git('diff', '--staged', '--quiet', cwd=worktree, check=False).returncode == 0:
                    print('Catalog changes are already published.')
                    return
                message = ('Record approved app request' if approval else
                           'Acknowledge app request notifications [skip ci]' if pending else
                           'Update app information and supported apps list')
                git('commit', '-m', message, cwd=worktree)
                result = git('push', 'origin', 'HEAD:refs/heads/main', cwd=worktree, check=False)
                if result.returncode == 0:
                    print('Catalog snapshot published with concurrent metadata preserved.')
                    return
                # Do not print authenticated remote URLs from Git error output.
                print(f'Publication attempt {attempt + 1} failed; refreshing main before retry.')
            finally:
                git('worktree', 'remove', '--force', str(worktree))
        if attempt < 4:
            time.sleep(2 ** attempt)
    raise RuntimeError('Catalog publication failed after five attempts. Check repository write access and concurrent updates.')


if __name__ == '__main__':
    main(pending='--pending' in sys.argv, approval='--approval' in sys.argv)
