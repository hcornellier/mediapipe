#!/usr/bin/env python3
"""A/B runner for Flutter MediaPipe Dart test suites (baseline vs patched).

Points a flutter-mediapipe checkout at locally downloaded MediaPipe Tasks C
libraries (via family_runtimes.dart + hooks.user_defines.mediapipe_core.asset_source),
runs the vision, text, and audio Dart test suites against baseline and patched
libraries in turn, verifies the bundled native asset SHAs, and compares every
test outcome between baseline and patched.
"""
import argparse
import hashlib
import json
import os
import platform
import re
import shutil
import subprocess
import sys
from pathlib import Path

FAMILIES_ALL = ['vision', 'text', 'audio', 'decision', 'retrieval']
FAMILIES_TEST = ['vision', 'text', 'audio']


def host_spec():
    system = platform.system()
    machine = platform.machine().lower()
    if system == 'Linux' and machine in ('x86_64', 'amd64'):
        return ('linux_x86_64', 'libmediapipe_tasks_{f}.so', '.so')
    if system == 'Windows' and machine in ('x86_64', 'amd64'):
        return ('windows_x86_64', 'mediapipe_tasks_{f}.dll', '.dll')
    if system == 'Darwin' and machine in ('arm64', 'aarch64'):
        return ('darwin_arm64', 'libmediapipe_tasks_{f}.dylib', '.dylib')
    raise SystemExit(f'Unsupported host for Flutter SDK pins: {system}/{machine}')


def find_variant_lib(libs_root: Path, variant: str, family: str, ext: str):
    candidates = []
    for p in libs_root.rglob(f'*mediapipe_tasks_{family}{ext}'):
        if variant in p.parts:
            candidates.append(p)
    if not candidates:
        return None
    candidates.sort(key=lambda p: len(p.parts))
    return candidates[0]


def set_libs(fm: Path, libs_root: Path, assets_root: Path, variant: str):
    plat_dir, filename_tmpl, ext = host_spec()
    runtimes = fm / 'packages/mediapipe-core/lib/src/native_assets/family_runtimes.dart'
    pubspecs = [fm / f'packages/mediapipe-task-{f}/pubspec.yaml' for f in FAMILIES_ALL]
    subprocess.run(
        ['git', '-C', str(fm), 'checkout', '--', str(runtimes)] + [str(p) for p in pubspecs if p.exists()],
        check=True,
    )
    assets = assets_root / variant
    assets.mkdir(parents=True, exist_ok=True)
    text = runtimes.read_text(encoding='utf-8')
    shas = {}
    for family in FAMILIES_ALL:
        lib = find_variant_lib(libs_root, variant, family, ext)
        if lib is None:
            print(f'[{variant}] warning: missing {family} library, keeping pinned entry', flush=True)
            continue
        data = lib.read_bytes()
        sha = hashlib.sha256(data).hexdigest()
        shutil.copyfile(lib, assets / sha)
        fname = filename_tmpl.format(f=family)
        pattern = re.compile(
            r"('" + re.escape(f'{family}/{plat_dir}/{fname}') + r"',\s*)'[0-9a-f]{64}',(\s*)\d+,"
        )
        text, count = pattern.subn(
            lambda m: f"{m.group(1)}'{sha}',{m.group(2)}{len(data)},", text
        )
        if count != 1:
            raise SystemExit(f'Expected 1 pin for {family}/{plat_dir}/{fname}, found {count}')
        shas[family] = sha
        print(f'[{variant}] {family}: {sha} ({len(data)} bytes) <- {lib}', flush=True)
    runtimes.write_text(text, encoding='utf-8')

    source_posix = assets.resolve().as_posix()
    block = f'    mediapipe_core:\n      asset_source: {source_posix}\n'
    for pubspec in pubspecs:
        if not pubspec.exists():
            continue
        content = pubspec.read_text(encoding='utf-8')
        if '  user_defines:\n' in content:
            content = content.replace('  user_defines:\n', '  user_defines:\n' + block, 1)
        else:
            content = content.rstrip('\n') + '\n\nhooks:\n  user_defines:\n' + block
        pubspec.write_text(content, encoding='utf-8')
    return shas


def verify_bundled_sha(pkg_dir: Path, expected_sha: str):
    lib_dir = pkg_dir / '.dart_tool/lib'
    if not lib_dir.exists():
        return 'no .dart_tool/lib'
    matches = []
    for f in lib_dir.rglob('*'):
        if f.is_file() and f.suffix in ('.so', '.dylib', '.dll'):
            sha = hashlib.sha256(f.read_bytes()).hexdigest()
            matches.append((f.name, sha))
    if any(s == expected_sha for _, s in matches):
        return f'verified ({expected_sha[:12]}...)'
    return f'MISMATCH expected={expected_sha[:12]} got={matches}'


def run_cmd(cmd, cwd: Path, log_path: Path):
    with log_path.open('wb') as log:
        proc = subprocess.run(cmd, cwd=str(cwd), stdout=log, stderr=subprocess.STDOUT)
    return proc.returncode


def load_json_outcomes(path: Path):
    suites, tests, outcomes = {}, {}, {}
    if not path.exists():
        return outcomes
    for line in path.read_text(encoding='utf-8', errors='replace').splitlines():
        try:
            event = json.loads(line)
        except ValueError:
            continue
        kind = event.get('type')
        if kind == 'suite':
            suites[event['suite']['id']] = event['suite'].get('path') or ''
        elif kind == 'testStart':
            t = event['test']
            tests[t['id']] = (suites.get(t.get('suiteID'), ''), t['name'])
        elif kind == 'testDone' and not event.get('hidden'):
            key = ' :: '.join(tests[event['testID']])
            outcomes[key] = 'skipped' if event.get('skipped') else event['result']
    return outcomes


def summarize_counts(outcomes: dict):
    counts = {}
    for v in outcomes.values():
        counts[v] = counts.get(v, 0) + 1
    return ', '.join(f'{k}={v}' for k, v in sorted(counts.items()))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--fm', required=True, type=Path)
    ap.add_argument('--libs', required=True, type=Path)
    ap.add_argument('--out', required=True, type=Path)
    ap.add_argument('--label', required=True)
    args = ap.parse_args()

    fm = args.fm.resolve()
    libs_root = args.libs.resolve()
    out = args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    assets_root = out / 'assets'

    dart_bin = shutil.which('dart') or 'dart'
    print(f'Using dart: {dart_bin}', flush=True)

    # Download models once before A/B runs.
    for family in FAMILIES_TEST:
        pkg = fm / f'packages/mediapipe-task-{family}'
        rc = run_cmd([dart_bin, 'pub', 'get'], pkg, out / f'init-{family}-pubget.log')
        if rc != 0:
            print((out / f'init-{family}-pubget.log').read_text(errors='replace')[-2000:])
            raise SystemExit(f'initial dart pub get failed for {family}')
        dl_cmd = [dart_bin, 'tool/download_models.dart']
        if family == 'audio':
            dl_cmd.append('yamnet')
        rc = run_cmd(dl_cmd, pkg, out / f'init-{family}-models.log')
        if rc != 0:
            print((out / f'init-{family}-models.log').read_text(errors='replace')[-2000:])
            raise SystemExit(f'model download failed for {family}')
        print(f'Models ready for {family}', flush=True)

    variants = ['baseline', 'patched']
    bundled_checks = {}
    for variant in variants:
        shas = set_libs(fm, libs_root, assets_root, variant)
        for family in FAMILIES_TEST:
            pkg = fm / f'packages/mediapipe-task-{family}'
            rc = run_cmd([dart_bin, 'pub', 'get'], pkg, out / f'{variant}-{family}-pubget.log')
            if rc != 0:
                print((out / f'{variant}-{family}-pubget.log').read_text(errors='replace')[-2000:])
                raise SystemExit(f'dart pub get failed for {variant}/{family}')
            extra = []
            if family == 'vision':
                extra = ['--exclude-tags', 'isolated']
            elif family == 'text':
                extra = ['--exclude-tags', 'modern-text']
            json_out = out / f'{variant}-{family}.json'
            log_out = out / f'{variant}-{family}.log'
            rc = run_cmd(
                [dart_bin, 'test', '--timeout', '180s', '--reporter', 'expanded',
                 *extra, '--file-reporter', f'json:{json_out}'],
                pkg,
                log_out,
            )
            check = verify_bundled_sha(pkg, shas.get(family, ''))
            bundled_checks[(variant, family)] = check
            outcomes = load_json_outcomes(json_out)
            print(f'[{variant}] {family}: exit={rc}, {len(outcomes)} tests ({summarize_counts(outcomes)}), asset={check}', flush=True)

    lines = [
        f'### Flutter SDK A/B comparison — {args.label}',
        '',
        '| Family | Total tests | Baseline | Patched | Outcome diffs | Patched asset check |',
        '|---|---|---|---|---|---|',
    ]
    total_diffs = 0
    diff_details = []
    for family in FAMILIES_TEST:
        base = load_json_outcomes(out / f'baseline-{family}.json')
        pat = load_json_outcomes(out / f'patched-{family}.json')
        keys = sorted(set(base) | set(pat))
        diffs = [k for k in keys if base.get(k) != pat.get(k)]
        total_diffs += len(diffs)
        lines.append(
            f'| `{family}` | {len(keys)} | {summarize_counts(base)} | {summarize_counts(pat)} | '
            f'**{len(diffs)}** | {bundled_checks.get(("patched", family), "")} |'
        )
        for k in diffs[:30]:
            diff_details.append(f'- `{family}`: `{base.get(k, "absent")}` -> `{pat.get(k, "absent")}` — {k}')
        if len(diffs) > 30:
            diff_details.append(f'- `{family}`: ... and {len(diffs) - 30} more')

    if diff_details:
        lines += ['', '#### Differing test outcomes', *diff_details]
    else:
        lines += ['', 'All test outcomes matched between `baseline` and `patched`.']

    summary = '\n'.join(lines) + '\n'
    (out / 'summary.md').write_text(summary, encoding='utf-8')
    print('\n' + summary, flush=True)
    gh_summary = os.environ.get('GITHUB_STEP_SUMMARY')
    if gh_summary:
        with open(gh_summary, 'a', encoding='utf-8') as f:
            f.write(summary)

    # Fail if any suite produced zero tests or any outcome differed.
    for family in FAMILIES_TEST:
        if not load_json_outcomes(out / f'patched-{family}.json'):
            raise SystemExit(f'No tests recorded for patched/{family}')
    if total_diffs > 0:
        raise SystemExit(f'{total_diffs} test outcomes differed between baseline and patched')


if __name__ == '__main__':
    main()
