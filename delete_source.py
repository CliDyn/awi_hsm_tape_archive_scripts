#!/usr/bin/env python3
"""Delete source files that archive.sh has packed, uploaded and verified.

Called through the delete_source.sh that archive.sh writes to its state
directory once every tar ball passed the packing, md5 and compare checks.

Dry run by default; pass --yes to delete. Nothing is deleted until the HSM
reports every tar ball (and INDEX.txt and the _meta.tar) as archived
('archdone') with at least --min-copies tape copies, and the md5 the HSM took
of every copy matches the md5 taken on Albedo when the tar ball was packed.
A file is only removed if its type, size and mtime still match what was
packed. Directories left empty afterwards are removed too. Files that were
never packed are listed and kept.

Metadata calls on a parallel file system are slow one at a time, so stat,
directory listing and unlink run in parallel threads (--jobs).
"""

import argparse
import os
import stat
import sys
import time
from concurrent.futures import FIRST_COMPLETED, ThreadPoolExecutor, wait

# hsm.py is copied next to this script; -I keeps the script folder off sys.path
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import hsm  # noqa: E402

ENC = dict(encoding='utf-8', errors='surrogateescape')


def die(msg):
    print('ERROR: ' + msg)
    sys.exit(1)


def read_config(state):
    cfg = {}
    with open(os.path.join(state, 'config'), **ENC) as f:
        for line in f:
            key, _, value = line.rstrip('\n').partition('\t')
            cfg[key] = value
    return cfg


def tape_problems(dest, names, md5_dir, min_copies):
    """Return {file: problem} for archive files that are not safely on tape.

    names: (file name below dest, name of its md5/<name>.ok). One recursive
    listing of dest covers all files (one ssh connection).
    """
    try:
        listing = hsm.files(dest)
    except hsm.HSMError as e:
        die(str(e))
    problems = {}
    for n, key in names:
        s = listing.get(n)
        try:
            with open(os.path.join(md5_dir, key + '.ok')) as f:
                local = f.read().split()[0]
        except (OSError, IndexError):
            local = ''
        if s is None:
            problems[n] = 'missing in the archive'
        elif not s['archdone']:
            problems[n] = 'not yet written to tape'
        elif s['copies'] < min_copies:
            problems[n] = '%d tape copies, %d required' % (s['copies'], min_copies)
        elif not local:
            problems[n] = 'no md5 recorded when it was packed'
        elif any(m != local for m in s['md5s']):
            problems[n] = 'md5 of the tape copies %s differ from %s' % (','.join(s['md5s']), local)
    return problems


def planned_tars(state, name, cfg):
    """Return (tar name, file name in the archive, keep) for every planned tar ball.

    keep is set for the tar balls of files without a year in an archive of
    part of a run (archive.sh --years): the experiment still uses them.
    """
    plan = os.path.join(state, 'plan')
    tsv = os.path.join(plan, 'tars.tsv')
    if os.path.exists(tsv):
        result = []
        with open(tsv, **ENC) as f:
            for line in f:
                cols = line.rstrip('\n').split('\t')
                t, compress = cols[:2]
                keep = len(cols) > 6 and cols[6] == 'keep'
                result.append((t, t + ('.zst' if compress == 'zstd' else ''), keep))
        return result
    # State directories written before plan/tars.tsv existed
    ext = '.zst' if cfg.get('COMPRESS') == 'zstd' else ''
    return [(t, t + ext, False) for t in sorted(f[:-len('.lst')] for f in os.listdir(plan)
                                                if f.startswith(name + '_') and f.endswith('.tar.lst'))]


def show(title, paths, limit=20):
    print('%s: %d' % (title, len(paths)))
    for p in paths[:limit]:
        print('    ' + p)
    if len(paths) > limit:
        print('    ... (%d more)' % (len(paths) - limit))


def check_entry(entry):
    """Classify one manifest entry as 'delete', 'changed' or 'gone'."""
    kind, size, mtime, path = entry
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        return 'gone', path, 0
    now_kind = 'l' if stat.S_ISLNK(st.st_mode) else 'f' if stat.S_ISREG(st.st_mode) else 'o'
    if (now_kind, st.st_size, st.st_mtime_ns) == (kind, int(size), int(mtime)):
        return 'delete', path, st.st_size
    return 'changed', path, 0


def list_dir(path):
    """Return the non-directory entries and subdirectories of one directory."""
    files, dirs = [], []
    with os.scandir(path) as it:
        for e in it:
            if e.is_dir(follow_symlinks=False):
                dirs.append(e.path)
            else:
                files.append(e.path)
    return files, dirs


def walk_parallel(pool, top):
    """Return all non-directory paths and all directories below top."""
    files, dirs = [], []
    pending = {pool.submit(list_dir, top)}
    while pending:
        finished, pending = wait(pending, return_when=FIRST_COMPLETED)
        for fut in finished:
            f, d = fut.result()
            files.extend(f)
            dirs.extend(d)
            pending.update(pool.submit(list_dir, p) for p in d)
    return files, dirs


def unlink(path):
    try:
        os.unlink(path)
        return None
    except OSError as e:
        return '%s: %s' % (path, e)


def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    parser.add_argument('state', help='state directory written by archive.sh')
    parser.add_argument('--yes', action='store_true', help='actually delete')
    parser.add_argument('--no-tape-check', action='store_true',
                        help='do not require the tar balls to be written to tape')
    parser.add_argument('--min-copies', type=int, default=2,
                        help='tape copies every tar ball must have (default 2)')
    parser.add_argument('--jobs', type=int, default=32,
                        help='parallel metadata operations (default 32)')
    args = parser.parse_args()

    state = os.path.abspath(args.state)
    cfg = read_config(state)
    source, dest, name = cfg['SOURCE'], cfg['DEST'], cfg['NAME']
    print('Source:  ' + source)
    print('Archive: ' + dest)

    if not os.path.exists(os.path.join(state, 'ALL_OK')):
        die('archive.sh did not finish with all checks passed (no ALL_OK in %s)' % state)

    planned = planned_tars(state, name, cfg)
    tars = [t for t, _, _ in planned]
    if cfg.get('YEARS', 'all') != 'all':
        print('Years:   ' + cfg['YEARS'])
    if not tars:
        die('no tar balls in the plan')
    unchecked = [t for t in tars if not (
        os.path.exists(os.path.join(state, 'done', t))
        and os.path.exists(os.path.join(state, 'md5', t + '.ok'))
        and os.path.exists(os.path.join(state, 'compare', t + '.ok')))]
    if unchecked:
        show('Tar balls without passed checks', unchecked)
        die('refusing to delete')
    print('Checks passed for all %d tar balls (packed, md5, compare)' % len(tars))

    pool = ThreadPoolExecutor(max_workers=args.jobs)

    if args.no_tape_check:
        print('Skipping the tape check (--no-tape-check)')
    else:
        print('Checking that every tar ball is on tape with matching md5 ...')
        # md5/<tar>.ok is named after the tar ball without .zst
        files = [(f, t) for t, f, _ in planned] + [('INDEX.txt', 'INDEX.txt'),
                                                   (name + '_meta.tar', name + '_meta.tar')]
        problems = tape_problems(dest, files, os.path.join(state, 'md5'), args.min_copies)
        if problems:
            show('Not safely on tape', ['%s: %s' % (f, p) for f, p in sorted(problems.items())])
            if all(p == 'not yet written to tape' for p in problems.values()):
                die('try again later, the HSM writes to tape in the background')
            die('refusing to delete')
        print('All %d tar balls are on tape, md5 of every copy matches' % len(tars))

    # Compare each packed file with what it looked like when it was packed
    t0 = time.time()
    entries, in_use = [], []
    for t, _, keep in planned:
        with open(os.path.join(state, 'manifest', t + '.tsv'), **ENC) as f:
            for line in f:
                entry = tuple(line.rstrip('\n').split('\t', 3))
                (in_use if keep else entries).append(entry)
    packed = set(e[3] for e in entries + in_use)
    delete, changed, gone = [], [], 0
    nbytes = 0
    for result, path, size in pool.map(check_entry, entries, chunksize=256):
        if result == 'delete':
            delete.append(path)
            nbytes += size
        elif result == 'changed':
            changed.append(path)
        else:
            gone += 1
    print('Checked %d packed files in %.0f s' % (len(entries), time.time() - t0))

    # Anything under the source that is not in a tar ball stays
    t0 = time.time()
    present, dirs = walk_parallel(pool, source)
    leftovers = sorted(p for p in present if p not in packed)
    print('Listed %d files in %d directories in %.0f s' % (len(present), len(dirs), time.time() - t0))

    print('')
    print('Files to delete: %d (%.1f GB)' % (len(delete), nbytes / 1e9))
    print('Already gone:    %d' % gone)
    if in_use:
        print('Packed without a year, kept for the running experiment: %d' % len(in_use))
    show('Changed since packing, kept', changed)
    show('Never packed, kept', leftovers)

    if not args.yes:
        print('')
        print('Dry run, nothing deleted. Re-run with --yes to delete %d files.' % len(delete))
        return

    t0 = time.time()
    errors = []
    logpath = os.path.join(state, 'deleted_%s.log' % time.strftime('%Y%m%d_%H%M%S'))
    with open(logpath, 'w', **ENC) as log:
        for path, err in zip(delete, pool.map(unlink, delete, chunksize=256)):
            if err:
                errors.append(err)
            else:
                log.write(path + '\n')
    for err in errors[:20]:
        print('could not delete ' + err)

    # Deepest directories first, so parents are empty by the time they come up,
    # and the source itself last
    removed_dirs = 0
    for d in sorted(dirs, key=lambda p: p.count('/'), reverse=True) + [source]:
        try:
            os.rmdir(d)
            removed_dirs += 1
        except OSError:
            pass

    print('')
    print('Deleted %d files and %d empty directories in %.0f s, %d errors'
          % (len(delete) - len(errors), removed_dirs, time.time() - t0, len(errors)))
    print('List of deleted files: ' + logpath)
    if changed or leftovers or errors:
        print('Kept files remain in ' + source)


if __name__ == '__main__':
    main()
