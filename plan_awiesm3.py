#!/usr/bin/env python3
"""Plan tar balls for an AWI-ESM3 experiment folder (archive.sh --mode awiesm3).

Each output variable gets its own tar balls, so it can be retrieved without
the rest. A variable is split into chunks of whole years (1, 2, 5, 10, 20, 25,
50 or 100, aligned to the calendar) that stay below --max-gb; if the whole run
fits, it is one tar ball. Variables smaller than --min-gb are bundled per
component and output stream. Each restart date is one tar ball with all
components. log/, config/ and the rest of the folder go into logs_config.

Sizes are what lands on tape: compression is measured on a sample of each
variable, and a tar ball is compressed with zstd only if that pays off.

With --years Y0-Y1 only that part of a run is planned, so an experiment that
is still running can be archived in segments. Output, restarts and run_*
folders, logs, config and scripts with run dates in their names are filtered
by year. Files without a year (bin, src, .venv, the experiment log, restart
grids) go into tar balls marked 'keep': delete_source.py leaves them in place,
and archive.sh tolerates them changing while they are packed.

Writes <plan>/<tar>.lst (one absolute path per line) and <plan>/tars.tsv
(tar name, compression, files, bytes, estimated bytes on tape, note, keep).
"""

import argparse
import os
import re
import subprocess
import sys
from collections import defaultdict
from concurrent.futures import FIRST_COMPLETED, ThreadPoolExecutor, wait

ENC = dict(encoding='utf-8', errors='surrogateescape')
GB = 1e9
ROUND_YEARS = [1, 2, 5, 10, 20, 25, 50, 100]
SAMPLE = 32 << 20
ZSTD_WORTH = 1.2

# Not archived at all (paths relative to the experiment folder)
EXCLUDE = re.compile(r'^(input|outdata/fesom/regridded|outdata/fesom_damaged_links'
                     r'|run_[^/]+/(input|bin))$')
# Links to FESOM files that were found damaged and replaced by an intact copy
EXCLUDE_FILE = re.compile(r'^outdata/[^/]+/[^/]+\.damaged$')
# run_*/work holds copies of output, restarts and of the logs in log/. Only
# small logs that exist nowhere else are kept; the NODE, debug.root.01/02,
# ifs.stat and XIOS logs are not.
WORK_KEEP = re.compile(r'^(debug\.root\.0[3-9]|debug\.notroot\..*|.*\.log|.*\.clock|meminfo\.txt'
                       r'|LPJ-GUESS_.*\.txt|.*\.env|hostlist|hostfile_srun)$')
WORK_KEEP_MAX = 200e6

# Output file names; the year must be read from these, not guessed.
# FESOM also writes x.fesom_2137-2137.nc and x.fesom.reg_2137-2137.nc when the
# renaming step did not run; .reg is the same grid as .gr.
OIFS = re.compile(r'^(?P<var>.+)_(?P<y>\d{4,})-\d{4,}\.nc$')
FESOM = re.compile(r'^(?P<var>.+?)\.fesom(?P<gr>\.gr|\.reg)?[._](?P<y>\d{4,})(-\d{4,})?\.nc$')
# A year that was run again keeps each version with the run dates appended
# (x_2044-2044.nc_20420101-20431231); a link with the plain name points to the
# version in use. Versions no link points to are packed apart as superseded.
RERUN = re.compile(r'^(?P<base>.+\.nc)_\d{8}-\d{8}$')
# Run dates in the names of run folders, logs, configs and scripts. Logs named
# with a Slurm job id (compute_25233860.log) have no year.
DATED = re.compile(r'(?<!\d)(?P<y>\d{4})(0[1-9]|1[0-2])\d\d-\d{8}(?!\d)')
LPJG_PERIOD = re.compile(r'^(?P<y>\d{4,})\d{4}-\d{8,}$')
# Year of an output file with no known pattern (work files such as
# x_2002-2002.nc.cutz), so that --years filters it too
ANY_YEAR = re.compile(r'[._](?P<y>\d{4})(-\d{4})?\.nc(?!\w)')
OTHER_OUT = [OIFS, re.compile(r'^(?P<var>.+)[._](?P<y>\d{4,})\.nc$')]
# OpenIFS WAM wave output: swh.wam_3h.1850.nc, and wam_1d.1850.nc with all variables
WAM = re.compile(r'^((?P<name>.+)\.)?(?P<stream>wam_[^.]+)\.(?P<y>\d{4,})\.nc$')
# FESOM iceberg tracks, one file per run: buoys_track.nc_18500101-18541231
ICEBERG_OUT = re.compile(r'^(?P<var>buoys_track)\.nc_(?P<y>\d{4,})\d{4}-\d{8,}$')

# Restart folders, with the offset from the year in the name to the model
# year the restart ends (lpjg_state_1852 is written at the end of 1851)
RESTART = [
    (re.compile(r'^fesom/fesom\.(?P<y>\d{4,})\.(oce|ice|bio)\.restart/'), 0),
    # Newer FESOM names restarts by the date they start from: fesom.1851-01-01 ends 1850
    (re.compile(r'^fesom/fesom\.(?P<y>\d{4,})-01-01\.(oce|ice|bio)\.restart/'), -1),
    (re.compile(r'^fesom/iceberg\.restart(\.ISM)?_\d{8,}-(?P<y>\d{4,})1231$'), 0),
    (re.compile(r'^oifs/(?P<y>\d{4,})1231/'), 0),
    (re.compile(r'^lpj_guess/lpjg_state_(?P<y>\d{4,})/'), -1),
    (re.compile(r'^oasis3mct/[^/]+_\d{8,}-(?P<y>\d{4,})1231$'), 0),
]


class File:
    __slots__ = ('path', 'size', 'link', 'readable')

    def __init__(self, path, size, link):
        self.path, self.size, self.link, self.readable = path, size, link, True


def list_dir(path, work):
    """Files and subfolders of one folder, without sizes. In run_*/work only the
    kept logs are taken and subfolders are not entered."""
    files, dirs, skipped = [], [], 0
    try:
        it = os.scandir(path)
    except PermissionError:
        # Another user's folder with mode 700; reported, its content is not in the plan
        return files, dirs, skipped, path
    with it:
        for e in it:
            if e.is_dir(follow_symlinks=False):
                if work:
                    skipped += 1
                else:
                    dirs.append(e.path)
            elif work and not WORK_KEEP.match(e.name):
                skipped += 1
            else:
                files.append(File(e.path, 0, e.is_symlink()))
    return files, dirs, skipped, None


def set_size(f):
    """Size of a file; -1 if it went away since the listing (a running model)."""
    try:
        f.size = os.lstat(f.path).st_size
    except FileNotFoundError:
        f.size = -1
        return
    # tar cannot pack a file it cannot read (often another user's file with mode 600)
    f.readable = f.link or os.access(f.path, os.R_OK)


def scan(pool, top):
    """Return all files below top, the excluded folders, the number of run_*/work entries left out
    and the folders that could not be listed.

    A stat of a large file on Lustre asks the storage servers for its size and
    is slow, so sizes are taken in parallel after the listing.
    """
    files, excluded, work_skipped, denied = [], [], 0, []
    pending = {pool.submit(list_dir, top, False)}
    while pending:
        finished, pending = wait(pending, return_when=FIRST_COMPLETED)
        for fut in finished:
            found, dirs, skipped, no_access = fut.result()
            if no_access:
                denied.append(os.path.relpath(no_access, top) + '/')
            files.extend(found)
            work_skipped += skipped
            for d in dirs:
                rel = os.path.relpath(d, top)
                parts = rel.split('/')
                if EXCLUDE.match(rel):
                    excluded.append(rel)
                else:
                    work = len(parts) == 2 and parts[0].startswith('run_') and parts[1] == 'work'
                    pending.add(pool.submit(list_dir, d, work))
    list(pool.map(set_size, files, chunksize=64))
    kept = []
    for f in files:
        parts = os.path.relpath(f.path, top).split('/')
        if f.size < 0:
            continue
        if len(parts) == 3 and parts[0].startswith('run_') and parts[1] == 'work' and f.size > WORK_KEEP_MAX:
            work_skipped += 1
        else:
            kept.append(f)
    return kept, excluded, work_skipped, denied


def zstd_sample(zstd, f):
    """Bytes read and bytes after zstd -3 for a sample from the middle of a file."""
    n = min(SAMPLE, f.size)
    try:
        with open(f.path, 'rb') as fh:
            fh.seek((f.size - n) // 2)
            data = fh.read(n)
    except OSError:
        return 0, 0   # went away or became unreadable since the scan
    out = subprocess.run([zstd, '-3', '-q', '-c'], input=data, stdout=subprocess.PIPE, check=True).stdout
    return len(data), len(out)


def measure(pool, zstd, groups, per_group=1):
    """Compression ratio per group, sampled from its largest regular files."""
    jobs = []
    for key, files in groups.items():
        regular = sorted((f for f in files if not f.link and f.readable and f.size >= 4096),
                         key=lambda f: -f.size)
        jobs.extend((key, f) for f in regular[:per_group])
    sums = defaultdict(lambda: [0, 0])
    for (key, _), (raw, packed) in zip(jobs, pool.map(lambda j: zstd_sample(zstd, j[1]), jobs)):
        sums[key][0] += raw
        sums[key][1] += packed
    return {k: sums[k][0] / sums[k][1] if k in sums and sums[k][1] else 1.0 for k in groups}


class Tar:
    def __init__(self, name, files, ratio, note='', keep=False):
        self.name, self.files, self.note, self.keep = name, files, note, keep
        self.raw = sum(f.size for f in files)
        self.compress = 'zstd' if ratio >= ZSTD_WORTH else 'none'
        self.tape = self.raw / ratio if self.compress == 'zstd' else self.raw


def split_years(per_year, lo, hi):
    """Chunks of whole years (lists of years) for one variable."""
    years = sorted(per_year)
    if sum(per_year.values()) <= hi:
        return [years]
    for k in reversed(ROUND_YEARS):
        chunks = defaultdict(list)
        for y in years:
            chunks[y // k].append(y)
        chunks = [chunks[c] for c in sorted(chunks)]
        if k == 1 or all(sum(per_year[y] for y in c) <= hi for c in chunks):
            break
    # A run that starts or ends inside a calendar block leaves a short first or
    # last chunk. It joins its neighbour if that stays below the maximum, else
    # takes years from it while the neighbour stays at the minimum or above.
    size = lambda c: sum(per_year[y] for y in c)
    if len(chunks) > 1 and size(chunks[0]) < lo:
        if size(chunks[0]) + size(chunks[1]) <= hi:
            chunks[0:2] = [chunks[0] + chunks[1]]
        else:
            nxt = chunks[1]
            while size(chunks[0]) < lo and len(nxt) > 1 and size(nxt) - per_year[nxt[0]] >= lo:
                chunks[0].append(nxt.pop(0))
    if len(chunks) > 1 and size(chunks[-1]) < lo:
        if size(chunks[-1]) + size(chunks[-2]) <= hi:
            # pop first: 'chunks[-2] += chunks.pop()' assigns to the index
            # taken before the pop, overwriting the chunk before
            tail = chunks.pop()
            chunks[-1] = chunks[-1] + tail
        else:
            prev = chunks[-2]
            while size(chunks[-1]) < lo and len(prev) > 1 and size(prev) - per_year[prev[-1]] >= lo:
                chunks[-1].insert(0, prev.pop())
    return chunks


def balance_last(bundles, lo):
    """If the last bundle is below lo and could not join the one before (that
    would pass hi), move items from the end of the one before into it until
    the last one reaches lo, as long as the one before stays at lo or above."""
    if len(bundles) < 2:
        return bundles
    prev, last = bundles[-2], bundles[-1]
    size = lambda b: sum(s for s, _ in b)
    while size(last) < lo and len(prev) > 1 and size(prev) - prev[-1][0] >= lo:
        last.insert(0, prev.pop())
    return bundles


def fill(items, lo, hi):
    """Greedy bundles of (size, payload) items up to hi; a short last one joins
    the previous or takes items from it."""
    bundles, cur, size = [], [], 0.0
    for s, item in items:
        if cur and size + s > hi:
            bundles.append(cur)
            cur, size = [], 0.0
        cur.append((s, item))
        size += s
    if cur:
        if bundles and size < lo and sum(s for s, _ in bundles[-1]) + size <= hi:
            bundles[-1] = bundles[-1] + cur
        else:
            bundles.append(cur)
    return [[item for _, item in b] for b in balance_last(bundles, lo)]


def fill_min(items, lo, hi):
    """Bundles of (size, payload) items that are closed as soon as they reach lo
    (or the next item would pass hi); a short last one joins the previous or
    takes items from it."""
    bundles, cur, size = [], [], 0.0
    for s, item in items:
        if cur and (size >= lo or size + s > hi):
            bundles.append(cur)
            cur, size = [], 0.0
        cur.append((s, item))
        size += s
    if cur:
        if bundles and size < lo and sum(s for s, _ in bundles[-1]) + size <= hi:
            bundles[-1] = bundles[-1] + cur
        else:
            bundles.append(cur)
    return [[item for _, item in b] for b in balance_last(bundles, lo)]


def numbered(name, i, n):
    return name if n == 1 else '%s_%d' % (name, i + 1)


def link_target(f):
    """Absolute path a link points to, or None."""
    try:
        return os.path.normpath(os.path.join(os.path.dirname(f.path), os.readlink(f.path)))
    except OSError:
        return None


def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    parser.add_argument('source')
    parser.add_argument('plan')
    parser.add_argument('--min-gb', type=float, default=10)
    parser.add_argument('--max-gb', type=float, default=100)
    parser.add_argument('--years', help='only plan these model years, e.g. 1850-2049')
    parser.add_argument('--zstd', default='zstd')
    parser.add_argument('--restart-every', default='10',
                        help='only archive restarts that end a multiple of N years (e.g. 3199 for 50), '
                             'plus the last one; "last" keeps only the last one, 1 keeps all. '
                             'The others stay in the source (default 10)')
    parser.add_argument('--jobs', type=int, default=32)
    args = parser.parse_args()
    lo, hi = args.min_gb * GB, args.max_gb * GB
    if args.restart_every != 'last' and not re.match(r'^[1-9][0-9]*$', args.restart_every):
        sys.exit('ERROR: --restart-every needs a number of 1 or more, or "last"')
    top = os.path.abspath(args.source)
    y0 = y1 = None
    if args.years:
        m = re.match(r'^(\d{4,})-(\d{4,})$', args.years)
        if not m or int(m.group(1)) > int(m.group(2)):
            sys.exit('ERROR: --years needs FIRST-LAST, e.g. 1850-2049')
        y0, y1 = int(m.group(1)), int(m.group(2))
    segment = y0 is not None

    pool = ThreadPoolExecutor(args.jobs)
    files, excluded, work_skipped, denied = scan(pool, top)
    damaged = [f for f in files if EXCLUDE_FILE.match(os.path.relpath(f.path, top))]
    files = [f for f in files if not EXCLUDE_FILE.match(os.path.relpath(f.path, top))]
    link_targets = set(pool.map(link_target, [f for f in files
                                              if f.link and f.path.startswith(top + '/outdata/')]))

    # Classify every file
    output = defaultdict(list)       # (component, variable) -> files
    superseded = defaultdict(list)   # component -> earlier versions of rerun years
    year_of = {}                     # path -> model year
    restarts = defaultdict(list)     # (year, component) -> files
    restart_common = []
    logs = []                        # logs, config and scripts with run dates in the path
    logs_undated = []                # the same without; they may still change in a running experiment
    unmatched = defaultdict(list)    # folder -> files
    for f in files:
        rel = os.path.relpath(f.path, top)
        parts = rel.split('/')
        if parts[0] == 'outdata' and len(parts) >= 3:
            comp, name = parts[1], parts[-1]
            ice = ICEBERG_OUT.match(name) if comp == 'fesom' and len(parts) == 3 else None
            rerun = RERUN.match(name) if len(parts) == 3 and not ice else None
            if rerun:
                name = rerun.group('base')
            m = None
            if ice:
                m = ice
                var = ice.group('var')
            elif comp == 'oifs' and len(parts) == 3:
                m = OIFS.match(name)
                var = m and m.group('var')
                if not m:
                    # named <stream>_<variable> like the other OpenIFS output, so it bundles by stream
                    m = WAM.match(name)
                    var = m and m.group('stream') + ('_' + m.group('name') if m.group('name') else '')
            elif comp == 'fesom' and len(parts) == 3:
                m = FESOM.match(name)
                var = m and m.group('var') + ('_gr' if m.group('gr') else '')
            elif comp == 'lpj_guess' and len(parts) >= 4:
                m = LPJG_PERIOD.match(parts[2])
                sub = parts[3:]
                if sub[0] == 'run1':
                    sub = sub[1:]
                var = m and re.sub(r'\.out$', '', '_'.join(sub))
            elif len(parts) == 3:
                m = next((p.match(name) for p in OTHER_OUT if p.match(name)), None)
                var = m and m.group('var')
            if m:
                year_of[f.path] = int(m.group('y'))
                if rerun and f.path not in link_targets:
                    superseded[comp].append(f)
                else:
                    output[(comp, var)].append(f)
            else:
                y = ANY_YEAR.search(parts[-1])
                if y:
                    year_of[f.path] = int(y.group('y'))
                unmatched['/'.join(parts[:2])].append(f)
        elif parts[0] == 'restart' and len(parts) >= 3:
            sub = '/'.join(parts[1:])
            for pattern, offset in RESTART:
                m = pattern.match(sub)
                if m:
                    restarts[(int(m.group('y')) + offset, parts[1])].append(f)
                    break
            else:
                restart_common.append(f)
        else:
            m = DATED.search(rel)
            if m:
                year_of[f.path] = int(m.group('y'))
                logs.append(f)
            else:
                logs_undated.append(f)

    # Only the years asked for. Restarts from before the first output year are
    # the initial state and go with the segment that holds that year.
    later = []
    if segment:
        def in_years(y):
            return y0 <= y <= y1
        first = min((year_of[f.path] for fs in output.values() for f in fs), default=y0)

        def split(fs):
            later.extend(f for f in fs if not in_years(year_of[f.path]))
            return [f for f in fs if in_years(year_of[f.path])]
        for group in (output, superseded):
            for key in list(group):
                group[key] = split(group[key])
                if not group[key]:
                    del group[key]
        logs = split(logs)
        for folder in list(unmatched):
            fs = unmatched[folder]
            unmatched[folder] = [f for f in fs if f.path not in year_of or in_years(year_of[f.path])]
            later.extend(f for f in fs if f.path in year_of and not in_years(year_of[f.path]))
            if not unmatched[folder]:
                del unmatched[folder]
        for year, comp in list(restarts):
            if not (in_years(year) or (year < first and in_years(first))):
                later.extend(restarts.pop((year, comp)))
    else:
        logs, logs_undated = logs + logs_undated, []

    # Restarts left out with --restart-every stay in the source: they are in no
    # tar ball, so delete_source.py lists them as never packed and keeps them
    skipped_restarts = defaultdict(list)
    if args.restart_every != '1' and restarts:
        years = sorted(set(y for y, _ in restarts))
        keep_years = {years[-1]}
        if args.restart_every != 'last':
            keep_years |= set(y for y in years if (y + 1) % int(args.restart_every) == 0)
        for year, comp in list(restarts):
            if year not in keep_years:
                skipped_restarts[year].extend(restarts.pop((year, comp)))

    tars = []

    # Output: one variable per tar ball, whole years, or bundled if small
    ratio = measure(pool, args.zstd, output)
    small = defaultdict(list)
    for (comp, var), fs in sorted(output.items()):
        r = ratio[(comp, var)]
        tape = sum(f.size for f in fs) / (r if r >= ZSTD_WORTH else 1.0)
        if tape < lo:
            stream = '_'.join(var.split('_')[:2]) if comp == 'oifs' else 'small'
            small[(comp, stream)].append((tape, (var, fs, r)))
            continue
        per_year = defaultdict(float)
        by_year = defaultdict(list)
        for f in fs:
            y = year_of[f.path]
            per_year[y] += f.size / (r if r >= ZSTD_WORTH else 1.0)
            by_year[y].append(f)
        for chunk in split_years(per_year, lo, hi):
            members = [f for y in chunk for f in by_year[y]]
            tars.append(Tar('%s/%s_%d-%d.tar' % (comp, var, chunk[0], chunk[-1]), members, r))
    # Streams whose small variables add up to less than --min-gb are bundled
    # together per component instead
    mixed = defaultdict(list)
    for (comp, stream), items in list(small.items()):
        if sum(t for t, _ in items) < lo:
            mixed[(comp, 'mixed')].extend(items)
            del small[(comp, stream)]
    for (comp, _), items in mixed.items():
        others = [k for k in small if k[0] == comp]
        if sum(t for t, _ in items) < lo and others:
            # Still below --min-gb: join the smallest bundle of the same component
            small[min(others, key=lambda k: sum(t for t, _ in small[k]))].extend(items)
        else:
            small[(comp, 'mixed')] = items
    for (comp, stream), items in sorted(small.items()):
        bundles = fill(sorted(items, key=lambda x: x[1][0]), lo, hi)
        for i, bundle in enumerate(bundles):
            members = [f for _, fs, _ in bundle for f in fs]
            raw = sum(f.size for f in members)
            tape = sum(sum(f.size for f in fs) / (r if r >= ZSTD_WORTH else 1.0) for _, fs, r in bundle)
            years = [year_of[f.path] for f in members]
            name = '%s/%s_bundle_%d-%d.tar' % (comp, numbered(stream, i, len(bundles)), min(years), max(years))
            tars.append(Tar(name, members, raw / tape if tape else 1.0,
                            '%d variables: %s' % (len(bundle), ' '.join(v for v, _, _ in bundle))))

    # Earlier versions of years that were run again, by year
    for comp, fs in sorted(superseded.items()):
        r = measure(pool, args.zstd, {'s': fs}, 5)['s']
        items = [(f.size / (r if r >= ZSTD_WORTH else 1.0), f)
                 for f in sorted(fs, key=lambda f: (year_of[f.path], f.path))]
        bundles = fill(items, lo, hi)
        for i, b in enumerate(bundles):
            years = [year_of[f.path] for f in b]
            tars.append(Tar('%s/%s_%d-%d.tar' % (comp, numbered('superseded', i, len(bundles)),
                                                min(years), max(years)), b, r,
                            'versions of rerun years that no link points to'))

    # Restarts: one tar ball per date with every component; consecutive dates
    # share a tar ball until it reaches --min-gb
    comp_files = defaultdict(list)
    for (year, comp), fs in restarts.items():
        comp_files[comp].extend(fs)
    comp_ratio = measure(pool, args.zstd, comp_files)
    dates, restart_tars = [], []
    for year in sorted(set(y for y, _ in restarts)):
        fs = [f for comp in sorted(comp_files) for f in restarts.get((year, comp), [])]
        tape = sum(f.size / comp_ratio[comp] for comp in comp_files for f in restarts.get((year, comp), []))
        dates.append((tape, (year, fs)))
    for group in fill_min(dates, lo, hi):
        members = [f for _, fs in group for f in fs]
        raw = sum(f.size for f in members)
        tape = sum(t for t, (y, _) in dates if y in set(y for y, _ in group))
        first, last = group[0][0], group[-1][0]
        name = 'restart_%d1231' % first if first == last else 'restart_%d1231-%d1231' % (first, last)
        comps = sorted(set(c for (y, c) in restarts if first <= y <= last))
        restart_tars.append(Tar('restart/%s.tar' % name, members, raw / tape if tape else 1.0,
                                '%d dates: %s' % (len(group), ' '.join(comps))))
    # Restarts below --min-gb altogether (e.g. --restart-every last) go into the
    # logs and config tar ball, which is small as well
    restart_to_logs = []
    if len(restart_tars) == 1 and restart_tars[0].tape < lo and logs and not segment:
        restart_to_logs = restart_tars.pop()
    tars.extend(restart_tars)
    if restart_common:
        r = measure(pool, args.zstd, {'c': restart_common}, 5)['c']
        if sum(f.size for f in restart_common) / r < lo:
            # Grids, weights and links are small; they go with the logs and config
            (logs_undated if segment else logs).extend(restart_common)
        else:
            tars.append(Tar('restart/restart_common.tar', restart_common, r,
                            'restart files without a date (grids, weights, links)', keep=segment))

    # Logs, config and everything else that is not output or restart
    for folder, fs in sorted(unmatched.items()):
        r = measure(pool, args.zstd, {'u': fs}, 5)['u']
        bundles = fill([(f.size / r, f) for f in sorted(fs, key=lambda f: f.path)], lo, hi)
        for i, b in enumerate(bundles):
            tars.append(Tar('other/%s.tar' % numbered(folder.replace('/', '_'), i, len(bundles)), b, r,
                            'no known name pattern in ' + folder, keep=segment))
    for name, fs, keep in (('logs_config', logs, False), ('logs_config_undated', logs_undated, True)):
        if not fs:
            continue
        r = measure(pool, args.zstd, {'l': fs}, 10)['l']
        bundles = fill([(f.size / r, f) for f in sorted(fs, key=lambda f: f.path)], lo, hi)
        for i, b in enumerate(bundles):
            t = Tar(numbered(name, i, len(bundles)) + '.tar', b, r,
                    'files without a year, snapshot of the running experiment' if keep else '', keep=keep)
            if restart_to_logs and not keep and i == len(bundles) - 1:
                rt = restart_to_logs
                tape = t.tape + rt.tape
                t = Tar('%s_logs_config.tar' % rt.name[:-4], b + rt.files,
                        (t.raw + rt.raw) / tape, 'with ' + rt.note)
            tars.append(t)

    names = [t.name for t in tars]
    if len(set(names)) != len(names):
        dup = sorted(set(n for n in names if names.count(n) > 1))
        sys.exit('ERROR: duplicate tar ball names: ' + ' '.join(dup[:10]))
    # The AWI HSM asks for files of at most 500 GB; the estimate on tape can be
    # off for tar balls whose compression was only sampled
    too_big = [t for t in tars if t.tape > 450 * GB]
    if too_big:
        for t in too_big:
            print('ERROR: %s would be about %.0f GB on tape, the HSM allows 500 GB per file'
                  % (t.name, t.tape / GB))
        sys.exit(1)

    # Write the plan
    for t in tars:
        lst = os.path.join(args.plan, t.name + '.lst')
        os.makedirs(os.path.dirname(lst), exist_ok=True)
        with open(lst, 'w', **ENC) as out:
            for f in sorted(t.files, key=lambda f: f.path):
                out.write(f.path + '\n')
    with open(os.path.join(args.plan, 'tars.tsv'), 'w', **ENC) as out:
        for t in tars:
            out.write('%s\t%s\t%d\t%d\t%d\t%s\t%s\n' % (t.name, t.compress, len(t.files), t.raw, t.tape,
                                                     t.note, 'keep' if t.keep else ''))

    # Report
    def kind(t):
        return t.name.split('/')[0] if '/' in t.name else t.name.split('_')[0]
    print('Source: %s' % top)
    if segment:
        print('Years:  %d-%d' % (y0, y1))
    print('Tar balls %d-%d GB on tape (estimate), compressed with zstd where it shrinks them %.1fx or more'
          % (args.min_gb, args.max_gb, ZSTD_WORTH))
    print('')
    print('%-14s %6s %9s %9s %8s %8s %6s' % ('', 'tars', 'raw GB', 'tape GB', 'min GB', 'max GB', 'zstd'))
    stats = defaultdict(list)
    for t in tars:
        stats[kind(t)].append(t)
    for k, ts in sorted(stats.items()):
        print('%-14s %6d %9.0f %9.0f %8.1f %8.1f %6d' % (
            k, len(ts), sum(t.raw for t in ts) / GB, sum(t.tape for t in ts) / GB,
            min(t.tape for t in ts) / GB, max(t.tape for t in ts) / GB,
            sum(t.compress == 'zstd' for t in ts)))
    print('%-14s %6d %9.0f %9.0f' % ('total', len(tars), sum(t.raw for t in tars) / GB,
                                     sum(t.tape for t in tars) / GB))
    print('')
    print('Not archived:')
    folders = defaultdict(int)
    for d in excluded:
        folders[re.sub(r'^run_[^/]+/', 'run_*/', d)] += 1
    for d, n in sorted(folders.items()):
        print('  %s/%s' % (d, ' (%d folders)' % n if n > 1 else ''))
    print('  run_*/work: %d files and folders - copies of output, restarts and of the logs in log/'
          % work_skipped)
    if damaged:
        print('  %d links to damaged files (*.damaged) in outdata, e.g. %s'
              % (len(damaged), os.path.relpath(damaged[0].path, top)))
    if later:
        print('  %d files outside %d-%d (%.0f GB), for a later archive'
              % (len(later), y0, y1, sum(f.size for f in later) / GB))
    if skipped_restarts:
        print('  restarts of %d dates (%.0f GB), left out by --restart-every %s'
              % (len(skipped_restarts), sum(f.size for fs in skipped_restarts.values() for f in fs) / GB,
                 args.restart_every))
    kept = [t for t in tars if t.keep]
    if kept:
        print('')
        print('Packed, but delete_source leaves them in place (no year, the experiment may still use them):')
        for t in kept:
            print('  %s: %d files, %.1f GB' % (t.name, len(t.files), t.raw / GB))
    if unmatched:
        print('')
        print('No known name pattern, packed by folder into other/:')
        for folder, fs in sorted(unmatched.items()):
            print('  %s: %d files, %.1f GB, e.g. %s' % (folder, len(fs), sum(f.size for f in fs) / GB,
                                                     os.path.basename(fs[0].path)))
    unreadable = sorted(denied + [os.path.relpath(f.path, top) for t in tars for f in t.files if not f.readable])
    if unreadable:
        print('')
        print('NOT READABLE for you, packing would fail (a folder ending in / could not even be listed, '
              'so its content is missing from the plan); the owner must make them readable '
              '(chmod -R g+rX) or remove them:')
        for p in unreadable[:30]:
            print('  ' + p)
        if len(unreadable) > 30:
            print('  ... (%d more)' % (len(unreadable) - 30))
    big = [t for t in tars if t.tape > hi]
    if big:
        print('')
        print('Above %d GB (a single year or file is larger):' % args.max_gb)
        for t in big:
            print('  %s %.0f GB' % (t.name, t.tape / GB))
    print('')
    print('Tar balls (estimated GB on tape, files, compression):')
    for t in tars:
        print('  %-60s %7.1f %7d  %s%s' % (t.name, t.tape / GB, len(t.files), t.compress,
                                          '  ' + t.note[:80] if t.note else ''))


if __name__ == '__main__':
    main()
