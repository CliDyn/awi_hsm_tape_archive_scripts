#!/usr/bin/env python3
"""Write a Markdown report of project space and inodes on Albedo and the HSM.

    python3 project_usage.py                 # quotas, users, HSM, archive runs (seconds)
    python3 project_usage.py --runs          # plus size and inodes of every run (minutes)

Sources, from cheap to expensive:
- mmlsquota -g <project>: space and inodes of the project group on work and scratch
- /albedo/work/projects/<project>/.usage: per-user files and GB, updated nightly
- saminfo.sh -q on hsm.dmawi.de: quota of the HSM project
- <archive state>/*/: plan and done/ of every archive.sh run
- with --runs: a parallel walk of every <user>/runtime/<version>/<run> folder

The report replaces --out (default /albedo/work/user/<user>/archive_state/project_usage.md)
each time, so it can be regenerated whenever needed.
"""

import argparse
import datetime
import glob
import os
import stat
import subprocess
import sys
from concurrent.futures import FIRST_COMPLETED, ThreadPoolExecutor, wait

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import hsm  # noqa: E402

USER = os.environ.get('USER', '')
TB, GB = 1e12, 1e9
TIB = 1024 ** 4   # mmlsquota reports in TiB (300T = 300 TiB)


def pct(a, b):
    return '%.0f%%' % (100.0 * a / b) if b else '-'


def albedo_quota(project):
    """{fileset: (bytes, byte limit, files, file limit)} from mmlsquota -Y."""
    out = subprocess.run(['/usr/lpp/mmfs/bin/mmlsquota', '-g', project, '-Y'],
                         stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, universal_newlines=True).stdout
    header, result = None, {}
    for line in out.splitlines():
        cols = line.split(':')
        if len(cols) < 10:
            continue
        if cols[2] == 'HEADER':
            header = cols
            continue
        if header:
            r = dict(zip(header, cols))
            result[r['filesetname']] = (int(r['blockUsage']) * 1024, int(r['blockLimit']) * 1024,
                                        int(r['filesUsage']), int(r['filesLimit']))
    return result


def usage_file(project):
    """(date, [(user, files, GB)]) from the nightly .usage file."""
    path = '/albedo/work/projects/%s/.usage' % project
    try:
        date = datetime.datetime.fromtimestamp(os.path.getmtime(path))
        rows = []
        for line in open(path):
            c = line.split()
            if len(c) == 4 and c[0] not in ('Sum', 'root'):
                rows.append((c[0], int(c[1]), float(c[2])))
        return date, rows
    except OSError:
        return None, []


def hsm_quota(project):
    """(total bytes, limit, files, file limit, online bytes, online limit) of an HSM project."""
    units = {'K': 1e3, 'M': 1e6, 'G': 1e9, 'T': 1e12, 'P': 1e15}

    def size(s):
        if s == '-':
            return 0
        return float(s[:-1]) * units[s[-1]] if s[-1] in units else float(s)

    rc, out, err = hsm.run('saminfo.sh -q')
    # saminfo.sh writes part of its table to stderr
    for line in (out + '\n' + err).splitlines():
        c = line.split()
        if len(c) == 12 and c[3] == 'projects/' + project:
            return (size(c[10]), size(c[11]), int(c[8]), int(c[9]), size(c[6]), size(c[7]))
    return None


def archive_runs(state_root):
    """One row per archive.sh state directory."""
    rows = []
    for cfg in sorted(glob.glob(os.path.join(state_root, '*', 'config'))):
        state = os.path.dirname(cfg)
        conf = dict(l.rstrip('\n').split('\t', 1) for l in open(cfg) if '\t' in l)
        tsv = os.path.join(state, 'plan', 'tars.tsv')
        n = ndone = 0
        total = done = 0
        if os.path.exists(tsv):
            for line in open(tsv):
                c = line.rstrip('\n').split('\t')
                n += 1
                total += int(c[4])
                if os.path.exists(os.path.join(state, 'done', c[0])):
                    ndone += 1
                    done += int(c[4])
        if os.path.exists(os.path.join(state, 'ALL_OK')):
            status = 'complete, all checks passed'
        elif glob.glob(os.path.join(state, 'deleted_*.log')):
            status = 'source deleted'
        elif os.path.exists(os.path.join(state, 'FAILED')):
            status = 'FAILED, see FAILED'
        elif glob.glob(os.path.join(state, 'archive_*.log')):
            status = 'running or stopped'
        else:
            status = 'planned'
        rows.append((os.path.basename(state), conf.get('SOURCE', ''), conf.get('DEST', ''),
                     ndone, n, done, total, status))
    return rows


def walk_run(pool, top):
    """(files, bytes, inodes in run_*/work, inodes in .venv*) below top, walked in parallel."""
    def list_dir(path):
        files, size, dirs = 0, 0, []
        try:
            with os.scandir(path) as it:
                for e in it:
                    if e.is_dir(follow_symlinks=False):
                        dirs.append(e.path)
                    files += 1
                    try:
                        st = e.stat(follow_symlinks=False)
                        if stat.S_ISREG(st.st_mode):
                            size += st.st_size
                    except OSError:
                        pass
        except OSError:
            pass
        return path, files, size, dirs

    totals = {'files': 0, 'bytes': 0, 'work': 0, 'venv': 0}
    pending = {pool.submit(list_dir, top)}
    while pending:
        finished, pending = wait(pending, return_when=FIRST_COMPLETED)
        for fut in finished:
            path, files, size, dirs = fut.result()
            rel = os.path.relpath(path, top).split('/')
            totals['files'] += files
            totals['bytes'] += size
            if len(rel) >= 2 and rel[0].startswith('run_') and rel[1] == 'work':
                totals['work'] += files
            if rel[0].startswith('.venv'):
                totals['venv'] += files
            pending.update(pool.submit(list_dir, d) for d in dirs)
    return totals


def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    parser.add_argument('--project', default='p_awiesm3_cmip7', help='Albedo project (group)')
    parser.add_argument('--hsm-project', default='p_cmip7_raw_out', help='HSM project')
    parser.add_argument('--state-root', default='/albedo/work/user/%s/archive_state' % USER,
                        help='folder with the archive.sh state directories')
    parser.add_argument('--out', default=None, help='Markdown file (default <state-root>/project_usage.md)')
    parser.add_argument('--runs', action='store_true', help='also walk every run folder (slow)')
    parser.add_argument('--jobs', type=int, default=32)
    args = parser.parse_args()
    out_path = args.out or os.path.join(args.state_root, 'project_usage.md')

    now = datetime.datetime.now()
    md = ['# Project space and inodes: %s' % args.project, '',
          'Generated %s by `%s`.' % (now.strftime('%Y-%m-%d %H:%M'),
                                     ' '.join(['python3', os.path.abspath(__file__)] + sys.argv[1:])),
          'Run it again to update this file.', '']

    md += ['## Albedo quota of group %s' % args.project, '',
           'In TiB, as `mmlsquota -g %s` shows them.' % args.project, '',
           '| Fileset | Used | Limit | Used % | Inodes | Inode limit | Inodes % |',
           '|---|---|---|---|---|---|---|']
    for fs, (used, limit, files, flimit) in sorted(albedo_quota(args.project).items()):
        if limit or flimit:
            md.append('| %s | %.1f TiB | %.0f TiB | %s | %s | %s | %s |'
                      % (fs, used / TIB, limit / TIB, pct(used, limit), format(files, ','),
                         format(flimit, ','), pct(files, flimit)))
    md.append('')

    date, users = usage_file(args.project)
    if users:
        tot_files = sum(f for _, f, _ in users)
        md += ['## Usage per user in /albedo/work/projects/%s' % args.project, '',
               'From the nightly `.usage` file of %s.' % date.strftime('%Y-%m-%d %H:%M'), '',
               '| User | Space | Inodes | Share of inodes |', '|---|---|---|---|']
        for user, files, gb in sorted(users, key=lambda r: -r[1]):
            md.append('| %s | %.1f TB | %s | %s |' % (user, gb / 1000, format(files, ','), pct(files, tot_files)))
        md.append('')

    try:
        q = hsm_quota(args.hsm_project)
    except hsm.HSMError as e:
        q = None
        md += ['## HSM project %s' % args.hsm_project, '', 'Could not read the quota: %s' % e, '']
    if q is None and not md[-1].startswith('Could not'):
        md += ['## HSM project %s' % args.hsm_project, '', 'Not found in `saminfo.sh -q`.', '']
    if q:
        used, limit, files, flimit, online, olimit = q
        md += ['## HSM project %s' % args.hsm_project, '',
               '| | Used | Limit | Used % |', '|---|---|---|---|',
               '| Space on tape | %.2f TB | %.0f TB | %s |' % (used / TB, limit / TB, pct(used, limit)),
               '| Files | %s | %s | %s |' % (format(files, ','), format(flimit, ','), pct(files, flimit)),
               '| Online cache | %.2f TB | %.0f TB | %s |' % (online / TB, olimit / TB, pct(online, olimit)),
               '']

    runs = archive_runs(args.state_root)
    if runs:
        md += ['## Archive runs in %s' % args.state_root, '',
               '| Name | Tar balls done | TB done | Status | Source | Archive |', '|---|---|---|---|---|---|']
        for name, src, dest, nd, n, done, total, status in runs:
            md.append('| %s | %d of %d | %.2f of %.2f | %s | `%s` | `%s` |'
                      % (name, nd, n, done / TB, total / TB, status, src, dest))
        md.append('')

    if args.runs:
        pool = ThreadPoolExecutor(max_workers=args.jobs)
        md += ['## Run folders', '',
               'Walked on %s. `run_*/work` and `.venv*` are counted separately because they hold many small files.'
               % now.strftime('%Y-%m-%d'), '',
               '| Run | Owner | Space | Inodes | in run_*/work | in .venv* |', '|---|---|---|---|---|---|']
        rows = []
        for run in sorted(glob.glob('/albedo/work/projects/%s/*/runtime/*/*' % args.project)):
            if not os.path.isdir(run) or not os.path.isdir(os.path.join(run, 'outdata')):
                continue
            t = walk_run(pool, run)
            owner = run.split('/')[5]
            rows.append((t['files'], run, owner, t))
            print('%s: %d inodes, %.1f GB' % (run, t['files'], t['bytes'] / GB), file=sys.stderr)
        for files, run, owner, t in sorted(rows, reverse=True):
            name = '/'.join(run.split('/')[-2:])
            md.append('| %s | %s | %.2f TB | %s | %s | %s |'
                      % (name, owner, t['bytes'] / TB, format(files, ','), format(t['work'], ','),
                         format(t['venv'], ',')))
        md.append('')

    os.makedirs(os.path.dirname(out_path), exist_ok=True)
    with open(out_path + '~', 'w') as f:
        f.write('\n'.join(md))
    os.rename(out_path + '~', out_path)
    print(out_path)


if __name__ == '__main__':
    main()
