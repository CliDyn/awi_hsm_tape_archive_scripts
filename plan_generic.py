#!/usr/bin/env python3
"""Plan tar balls for any directory (archive.sh --mode generic).

Replaces packems, which only exists at DKRZ. Files are taken in sorted path
order, so a folder usually stays together, and cut into tar balls of about
--target-gb (never more than --max-gb, both before compression). A file
larger than --target-gb gets a tar ball of its own. Empty folders are not
archived.

Writes <plan>/<name>_NNN.tar.lst (one absolute path per line) and
<plan>/tars.tsv (tar name, compression, files, bytes, estimated bytes on tape,
note, keep), in the same format as plan_awiesm3.py.
"""

import argparse
import os
import stat
import sys

ENC = dict(encoding='utf-8', errors='surrogateescape')
GB = 1e9
# The AWI HSM asks for files of at most 500 GB
HSM_MAX_GB = 500


def walk(top):
    """Yield (path, size) of every non-directory below top, in sorted order."""
    entries = sorted(os.scandir(top), key=lambda e: e.name)
    for e in entries:
        if e.is_dir(follow_symlinks=False):
            yield from walk(e.path)
        else:
            st = e.stat(follow_symlinks=False)
            yield e.path, st.st_size if stat.S_ISREG(st.st_mode) else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    parser.add_argument('source')
    parser.add_argument('plan')
    parser.add_argument('--name', required=True, help='prefix of the tar ball names')
    parser.add_argument('--target-gb', type=float, default=190)
    parser.add_argument('--max-gb', type=float, default=200)
    parser.add_argument('--compress', choices=['none', 'zstd'], default='none')
    args = parser.parse_args()
    if args.target_gb > args.max_gb:
        sys.exit('--target-gb must not be larger than --max-gb')

    tars, cur, cur_bytes = [], [], 0
    for path, size in walk(args.source):
        if size > HSM_MAX_GB * GB and args.compress == 'none':
            sys.exit('%s is %.0f GB, more than the %d GB the HSM allows per file; use --zstd or split it'
                     % (path, size / GB, HSM_MAX_GB))
        if cur and (cur_bytes + size > args.max_gb * GB or cur_bytes >= args.target_gb * GB):
            tars.append((cur, cur_bytes))
            cur, cur_bytes = [], 0
        cur.append(path)
        cur_bytes += size
    if cur:
        tars.append((cur, cur_bytes))
    if not tars:
        sys.exit('nothing to archive in ' + args.source)

    width = max(3, len(str(len(tars))))
    with open(os.path.join(args.plan, 'tars.tsv'), 'w', **ENC) as tsv:
        print('Source: %s' % args.source)
        print('Tar balls of about %.0f GB (max %.0f GB) before compression, compression: %s'
              % (args.target_gb, args.max_gb, args.compress))
        print('')
        for i, (paths, nbytes) in enumerate(tars, 1):
            name = '%s_%0*d.tar' % (args.name, width, i)
            with open(os.path.join(args.plan, name + '.lst'), 'w', **ENC) as lst:
                lst.write('\n'.join(paths) + '\n')
            tsv.write('%s\t%s\t%d\t%d\t%d\t\t\n' % (name, args.compress, len(paths), nbytes, nbytes))
            print('  %-50s %8.1f GB  %7d files' % (name, nbytes / GB, len(paths)))
        total = sum(b for _, b in tars)
        print('')
        print('%d tar balls, %d files, %.1f GB before compression'
              % (len(tars), sum(len(p) for p, _ in tars), total / GB))


if __name__ == '__main__':
    main()
