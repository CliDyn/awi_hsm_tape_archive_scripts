#!/usr/bin/env python3
"""Talk to the AWI HSM (Versity ScoutAM on hsm.dmawi.de) from Albedo.

The HSM gives a restricted shell (samsh.sh): commands run with only
/local/bin on the PATH, must not start with '/', should stay below 10 words,
and always exit 0. Every remote command is therefore sent as
'<command>; echo HSM_RC=$?' and the exit code is read from the output.

At most HSM_CONN (default 5, as HSM support allows) ssh or rsync connections
per user are used.
Every connection made by these scripts holds one of HSM_CONN lock files in
HSM_SLOT_DIR, which is shared by all jobs of the user, so parallel archive
and retrieve jobs together stay within the limit. Transfers (hsm.py slot) use
slots 1 to HSM_CONN-1, so slot 0 stays free for short commands (listings, quota,
size checks), which would otherwise wait hours behind running uploads. On Albedo's GPFS flock()
locks only hold within one node; fcntl locks (lockf) hold across nodes, so
only those are used.

Used as a module by delete_source.py, and from the shell scripts as

    hsm.py ls [-r] PATH     tab-separated: path below PATH, size, archdone,
                            online, number of tape copies, md5 of every tape copy
    hsm.py run COMMAND      run a short command, print its output, exit with its code
    hsm.py pending PATH     bytes below PATH that are not yet archived
    hsm.py quota PROJECT    online bytes, online limit, total bytes, total limit,
                            files, file limit of an HSM project (1024-based, as saminfo.sh)
    hsm.py release PATH     release everything below PATH that is on tape from the
                            online cache (saminfo.sh -Crelease, as hsm-release.sh does)
    hsm.py slot CMD ...     run CMD (e.g. rsync) while holding a connection slot
    hsm.py hold FILE PID [WAIT]
                            lock FILE (waiting up to WAIT seconds, default 120, if it
                            is locked; exit 1 after that), print 'locked' and keep
                            the lock until process PID ends
"""

import errno
import fcntl
import json
import os
import re
import subprocess
import sys
import time

HOST = os.environ.get('HSM_HOST', 'hsm.dmawi.de')
CONN = int(os.environ.get('HSM_CONN', '5'))
SLOT_DIR = os.environ.get('HSM_SLOT_DIR', os.path.join('/albedo/work/user', os.environ.get('USER', ''), '.hsm_slots'))
SSH = ['ssh', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=30', '-o', 'ServerAliveInterval=60']
SAFE = re.compile(r'^/hs/[A-Za-z0-9._+/-]+$')
RC = re.compile(r'^HSM_RC=(\d+)$')


class HSMError(Exception):
    pass


def check_path(path):
    """Archive paths are passed through eval on the HSM, so only plain characters."""
    if not SAFE.match(path) or '..' in path.split('/'):
        raise HSMError('unsafe archive path (only /hs/ and A-Z a-z 0-9 . _ + - /): %r' % path)
    return path


def try_lock(path):
    """fcntl lock on path; returns the open file, or None if another process holds it."""
    f = open(path, 'a')
    try:
        fcntl.lockf(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return f
    except OSError as e:
        f.close()
        if e.errno not in (errno.EAGAIN, errno.EACCES):
            raise
        return None


def slot(first=0):
    """Take one of the connection slots first to CONN-1; returns the open lock file.
    Long transfers pass first=1, so slot 0 is always free soon for short commands."""
    os.makedirs(SLOT_DIR, exist_ok=True)
    first = min(first, CONN - 1)
    while True:
        for i in range(first, CONN):
            f = try_lock(os.path.join(SLOT_DIR, 'slot.%d' % i))
            if f:
                return f
        time.sleep(5)


def run(command, retries=5):
    """Run a short command on the HSM; return (exit code, output)."""
    if command.startswith('/'):
        raise HSMError('the HSM refuses commands starting with /: %s' % command)
    if len(command.split()) > 9:
        raise HSMError('the HSM allows at most 10 words per command: %s' % command)
    for attempt in range(retries):
        lock = slot()
        try:
            p = subprocess.run(SSH + [HOST, command + '; echo HSM_RC=$?'],
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                               universal_newlines=True)
        finally:
            lock.close()
        lines = p.stdout.rstrip('\n').split('\n')
        m = RC.match(lines[-1]) if lines else None
        if p.returncode == 0 and m:
            return int(m.group(1)), '\n'.join(lines[:-1]) + ('\n' if len(lines) > 1 else ''), p.stderr
        # ssh failed (exit 255) or the connection broke before the end
        time.sleep(30 * (attempt + 1))
    raise HSMError('ssh %s %r failed after %d tries: %s' % (HOST, command, retries, p.stderr.strip()))


def ls(path, recursive=False):
    """samcli file ls -j: list of entries (dicts). Missing path -> HSMError."""
    check_path(path)
    rc, out, err = run('samcli file ls %s-j %s' % ('-r ' if recursive else '', path))
    if rc != 0 or 'no such file' in err:
        raise HSMError('samcli file ls %s: %s' % (path, err.strip() or 'exit %d' % rc))
    try:
        return json.loads(out)
    except ValueError:
        raise HSMError('samcli file ls %s returned no JSON: %s %s' % (path, out[:200], err[:200]))


def quota(project):
    """Quota of an HSM project from saminfo.sh -p<project>, sizes in bytes (T = TiB)."""
    if not re.match(r'^[A-Za-z0-9._-]+$', project):
        raise HSMError('unsafe project name: %r' % project)
    units = {'K': 2 ** 10, 'M': 2 ** 20, 'G': 2 ** 30, 'T': 2 ** 40, 'P': 2 ** 50}

    def size(v):
        if v == '-':
            return 0
        return int(float(v[:-1]) * units[v[-1]]) if v[-1] in units else int(float(v))

    rc, out, err = run('saminfo.sh -p%s' % project)
    # saminfo.sh writes part of its table to stderr
    for line in (out + '\n' + err).splitlines():
        c = line.split()
        if len(c) == 12 and c[3] == 'projects/' + project:
            return {'online': size(c[6]), 'online_limit': size(c[7]), 'total': size(c[10]),
                    'total_limit': size(c[11]), 'files': int(c[8]),
                    'file_limit': int(c[9]) if c[9] != '-' else 0}
    raise HSMError('no quota line for project %s in saminfo.sh output' % project)


def release(path):
    """Release everything below path that is archived from the online cache."""
    check_path(path)
    rc, out, err = run('saminfo.sh -v0 -Crelease -f%s/' % path)
    if rc != 0:
        raise HSMError('saminfo.sh -Crelease %s: %s' % (path, (err or out).strip()[:300]))
    return out


def stage(path):
    """Ask the HSM to stage a file or folder from tape (returns at once)."""
    check_path(path)
    rc, out, err = run('saminfo.sh -Cstage -f%s' % path)
    if rc != 0:
        raise HSMError('saminfo.sh -Cstage %s: %s' % (path, (err or out).strip()[:300]))
    return out


def status(entry):
    """Archive state of one samcli entry.

    Only tape copies count: ScoutAM may also keep a disk copy (media type
    POSIX, archive set projects.Ext) in 50 GiB sections with an md5 per
    section, which is not the md5 of the file. A copy counts as tape when all
    its sections are on LTO media; any other media type is not counted, so the
    checks refuse rather than trust an unknown kind of copy.
    """
    flags = entry.get('status_flags') or []
    md5s, disk = [], 0
    for c in entry.get('copies') or []:
        sections = c.get('sections') or []
        if not sections or not all(str(x.get('media_type', '')).startswith('LTO') for x in sections):
            disk += 1
            continue
        sums = set(x.get('checksum') for x in sections if x.get('checksum_type') == 'md5')
        # A copy spread over several tapes has one section per tape; all must carry the same md5
        md5s.append(sums.pop() if len(sums) == 1 else '?')
    return {
        'name': entry['name'],
        'size': entry.get('size', 0),
        'archdone': 'archdone' in flags,
        'online': 'offline' not in flags,
        'copies': len(md5s),
        'other_copies': disk,
        'md5s': md5s,
    }


def files(path, recursive=True):
    """{path below PATH: status} for every file below PATH (or PATH itself)."""
    result = {}
    for e in ls(path, recursive):
        if e.get('type') != 'file':
            continue
        s = status(e)
        rel = os.path.relpath(s['name'], path) if s['name'] != path else os.path.basename(path)
        result[rel] = s
    return result


def main():
    args = sys.argv[1:]
    if not args:
        print(__doc__)
        return 2
    cmd = args.pop(0)
    try:
        if cmd == 'ls':
            recursive = bool(args) and args[0] == '-r'
            path = args[-1]
            for rel, s in sorted(files(path, recursive).items()):
                print('%s\t%d\t%d\t%d\t%d\t%s' % (rel, s['size'], s['archdone'], s['online'],
                                                  s['copies'], ','.join(s['md5s'])))
        elif cmd == 'run':
            rc, out, err = run(' '.join(args))
            sys.stdout.write(out)
            sys.stderr.write(err)
            return rc
        elif cmd == 'pending':
            print(sum(s['size'] for s in files(args[0]).values() if not s['archdone']))
        elif cmd == 'quota':
            q = quota(args[0])
            print('\t'.join(str(q[k]) for k in ('online', 'online_limit', 'total', 'total_limit',
                                                 'files', 'file_limit')))
        elif cmd == 'release':
            sys.stdout.write(release(args[0]))
        elif cmd == 'stage':
            sys.stdout.write(stage(args[0]))
        elif cmd == 'slot':
            lock = slot(first=1)
            try:
                return subprocess.call(args)
            finally:
                lock.close()
        elif cmd == 'hold':
            path, pid = args[0], int(args[1])
            # The job before a follow-up job may still hold the lock for a few
            # seconds after it ended (Slurm cleanup, GPFS releasing the lock)
            deadline = time.time() + (int(args[2]) if len(args) > 2 else 120)
            lock = try_lock(path)
            while not lock and time.time() < deadline:
                time.sleep(5)
                lock = try_lock(path)
            if not lock:
                return 1
            print('locked', flush=True)
            while True:
                try:
                    os.kill(pid, 0)
                except ProcessLookupError:
                    return 0
                time.sleep(10)
        else:
            print(__doc__)
            return 2
    except HSMError as e:
        print('ERROR: %s' % e, file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
