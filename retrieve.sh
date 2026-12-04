#!/bin/bash
#SBATCH --job-name=retrieve
#SBATCH --partition=smp
#SBATCH --account=clidyn.clidyn
#SBATCH --time=12:00:00
#SBATCH --qos=12h
#SBATCH --cpus-per-task=4
#SBATCH --mem=8G
#SBATCH --output=retrieve_%j.log

# =============================================================================
# Retrieve data from the AWI tape archive (HSM, ScoutAM on hsm.dmawi.de)
#
# Works on archive folders written by archive.sh (.tar or .tar.zst). Reads
# INDEX.txt to find which tar balls hold the requested files, stages them from
# tape (at most --stage-tb at a time), downloads them to scratch with rsync,
# checks their md5 against the tape copies and unpacks them. Existing files
# are never overwritten.
#
# Usage:
#   1. ssh key login to hsm.dmawi.de must work without a password:
#        ssh -o BatchMode=yes hsm.dmawi.de hostname
#   2. Preview what would be fetched:
#        ./retrieve.sh --dry-run [--match REGEX] ARCHIVE_DIR
#   3. Submit:
#        sbatch retrieve.sh [--match REGEX] [--to DIR | --restore] ARCHIVE_DIR
#
# Example (only the restart files, into a new folder):
#   sbatch retrieve.sh --match '/restart/' --to /albedo/work/user/$USER/restored \
#       /hs/D-P/projects/p_cmip7_raw_out/my_experiment
#
# Resubmitting the same command resumes: unpacked tar balls are skipped.
# =============================================================================

set -u
set -o pipefail

usage() {
    echo "Usage: sbatch retrieve.sh [OPTIONS] ARCHIVE_DIR"
    echo ""
    echo "Fetch and unpack files archived in ARCHIVE_DIR (/hs/...) on hsm.dmawi.de."
    echo ""
    echo "Options:"
    echo "  --match REGEX   Only files whose original path matches REGEX (Python syntax, repeatable;"
    echo "                  a file is taken if any REGEX matches). Only the tar balls holding them are fetched"
    echo "  --to DIR        Unpack below DIR (default /albedo/scratch/user/<user>/retrieve/<name>)"
    echo "  --restore       Unpack to the original paths instead of --to"
    echo "  --staging DIR   Where tar balls are downloaded (default /albedo/scratch/user/<user>/retrieve_staging/<name>)"
    echo "  --window N      Tar balls downloaded ahead of unpacking (default 2)"
    echo "  --stage-tb N    Stage at most N TB from tape ahead of unpacking (default 8; the project's"
    echo "                  online cache is 10 TB)"
    echo "  --keep-tars     Keep the downloaded tar balls"
    echo "  -n, --dry-run   Only show which files and tar balls would be fetched"
    echo "  -h, --help      Show this help message and exit"
    echo ""
    echo "Files are unpacked as <source folder name>/<path below it>, e.g. my_experiment/outdata/..."
    exit "${1:-0}"
}

log() {
    echo "[$(date '+%F %T')] $*"
}

die() {
    log "ERROR: $*"
    exit 1
}

# Parse command line arguments
MATCHES=()
TARGET=""
RESTORE=false
STAGING=""
WINDOW=2
STAGE_TB=8
KEEP_TARS=false
DRY_RUN=false
POSITIONAL=()
while [[ $# -gt 0 ]]; do
    case $1 in
        --match) MATCHES+=("$2"); shift ;;
        --to) TARGET=$2; shift ;;
        --restore) RESTORE=true ;;
        --staging) STAGING=$2; shift ;;
        --window) WINDOW=$2; shift ;;
        --stage-tb) STAGE_TB=$2; shift ;;
        --keep-tars) KEEP_TARS=true ;;
        -n|--dry-run) DRY_RUN=true ;;
        -h|--help) usage 0 ;;
        -*) echo "Unknown option: $1"; usage 1 ;;
        *) POSITIONAL+=("$1") ;;
    esac
    shift
done
[ ${#POSITIONAL[@]} -eq 1 ] || usage 1

ARCHIVE=${POSITIONAL[0]%/}
# Archive paths go through eval in the HSM's restricted shell, so plain characters only
[[ $ARCHIVE =~ ^/hs/[A-Za-z0-9._+/-]+$ && $ARCHIVE != *..* ]] \
    || die "ARCHIVE_DIR must be in the archive (/hs/...) and use only A-Z a-z 0-9 . _ + - /: $ARCHIVE"
NAME=$(basename "$ARCHIVE")
if $RESTORE && [ -n "$TARGET" ]; then
    die "Use either --to or --restore"
fi
STAGING=${STAGING:-/albedo/scratch/user/${USER}/retrieve_staging/${NAME}}
if ! $RESTORE && [ -z "$TARGET" ]; then
    TARGET="/albedo/scratch/user/${USER}/retrieve/${NAME}"
fi
[[ $WINDOW =~ ^[1-9][0-9]*$ ]] || die "--window needs a positive number: $WINDOW"
[[ $STAGE_TB =~ ^[0-9]+([.][0-9]+)?$ ]] || die "--stage-tb needs a number: $STAGE_TB"
STAGE_BYTES=$(awk -v t="$STAGE_TB" 'BEGIN {printf "%d", t * 1e12}')
ZSTD=$(command -v zstd 2>/dev/null || true)

if [ -n "${SLURM_JOB_ID:-}" ]; then
    SCRIPT_PATH=$(scontrol show job "$SLURM_JOB_ID" | sed -n 's/^ *Command=\([^ ]*\).*/\1/p')
else
    SCRIPT_PATH=$(realpath "${BASH_SOURCE[0]}")
fi
SCRIPT_DIR=$(dirname "$SCRIPT_PATH")
[ -f "$SCRIPT_DIR/hsm.py" ] || die "hsm.py not found next to $SCRIPT_PATH"
HSM=(/usr/bin/python3 -I "$SCRIPT_DIR/hsm.py")
HOST=${HSM_HOST:-hsm.dmawi.de}

echo "========================================"
echo "AWI HSM Retrieve Script"
echo "Date: $(date)"
echo "User: $USER"
if $DRY_RUN; then
    echo "MODE: DRY RUN (nothing is staged, downloaded or unpacked)"
fi
echo "========================================"
echo ""
echo "Configuration:"
echo "  Archive:  $ARCHIVE"
if $RESTORE; then
    echo "  Unpack:   original paths (--restore)"
else
    echo "  Unpack:   $TARGET"
fi
echo "  Staging:  $STAGING"
if [ ${#MATCHES[@]} -gt 0 ]; then
    printf '  Match:    %s\n' "${MATCHES[@]}"
else
    echo "  Match:    all files"
fi
echo ""

out=$("${HSM[@]}" run hostname 2>&1) \
    || die "No ssh key login to $HOST: $out (test with: ssh -o BatchMode=yes $HOST hostname)"

mkdir -p "$STAGING"/{plan,tars,done,logs} || die "Cannot create $STAGING"

# =============================================================================
# HSM helpers
# =============================================================================

# Download one archive file (path below $ARCHIVE, may include a folder) to the
# same path below $STAGING/tars/. Reading a file that is offline makes the HSM
# stage it first, so only start this for files that are online.
download() {
    local dir
    dir=$(dirname "$STAGING/tars/$1")
    mkdir -p "$dir"
    "${HSM[@]}" slot rsync -t --timeout=900 -e "ssh -o BatchMode=yes -o ServerAliveInterval=60" \
        "$HOST:$ARCHIVE/$1" "$dir/"
}

# Listing of the archive folder: path, size, archdone, online, copies, md5s.
# Read again at most every 2 minutes.
LISTING="$STAGING/plan/listing.tsv"
LISTED_AT=0
declare -A ONLINE=() SIZE=() MD5S=()
refresh_listing() {
    [ $((SECONDS - LISTED_AT)) -ge 120 ] || [ "$LISTED_AT" -eq 0 ] || return 0
    "${HSM[@]}" ls -r "$ARCHIVE" > "$LISTING.new" 2> "$STAGING/logs/listing.err" || return 1
    mv "$LISTING.new" "$LISTING"
    LISTED_AT=$SECONDS
    local p size arch online copies md5s
    while IFS=$'\t' read -r p size arch online copies md5s; do
        ONLINE[$p]=$online
        SIZE[$p]=$size
        MD5S[$p]=$md5s
    done < "$LISTING"
}

# Ask the HSM to stage one archive file (returns at once). HSM support asks
# for saminfo.sh -Cstage, not samcli file stage.
stage() {
    "${HSM[@]}" stage "$ARCHIVE/$1" > "$STAGING/logs/stage_$(logname "$1").log" 2>&1
}

# Wait until an archive file is online, at most 48 h
wait_online() {
    local t=$1 t0=$SECONDS
    while [ "${ONLINE[$t]:-0}" != 1 ]; do
        [ $((SECONDS - t0)) -lt 172800 ] || return 1
        sleep 60
        refresh_listing || log "Could not list $ARCHIVE, see $STAGING/logs/listing.err"
    done
}

# Log file name for a tar ball, without folders
logname() {
    echo "${1//\//_}"
}

# =============================================================================
# Plan: read INDEX.txt, pick files and the tar balls holding them
# =============================================================================

refresh_listing || die "Cannot list $ARCHIVE: $(cat "$STAGING/logs/listing.err")"
[ -n "${SIZE[INDEX.txt]:-}" ] || die "No INDEX.txt in $ARCHIVE"

if [ ! -f "$STAGING/plan/INDEX.txt" ]; then
    log "Fetching INDEX.txt ..."
    if [ "${ONLINE[INDEX.txt]}" != 1 ]; then
        stage INDEX.txt || die "Staging INDEX.txt failed, see $STAGING/logs/"
        wait_online INDEX.txt || die "INDEX.txt did not come online within 48 h"
    fi
    download INDEX.txt > "$STAGING/logs/copy_INDEX.txt.log" 2>&1 \
        || die "Download of INDEX.txt failed, see $STAGING/logs/copy_INDEX.txt.log"
    mv "$STAGING/tars/INDEX.txt" "$STAGING/plan/INDEX.txt"
fi

# A staging directory belongs to one selection and one target
SELECTION="$STAGING/plan/selection"
{
    echo "ARCHIVE $ARCHIVE"
    if $RESTORE; then echo "RESTORE"; else echo "TARGET $TARGET"; fi
    printf 'MATCH %s\n' "${MATCHES[@]+"${MATCHES[@]}"}"
} > "$SELECTION.new"
if [ -f "$SELECTION" ] && ! cmp -s "$SELECTION" "$SELECTION.new"; then
    rm -f "$SELECTION.new"
    die "$STAGING was used for a different selection, see $SELECTION (pass another --staging)"
fi
mv "$SELECTION.new" "$SELECTION"

/usr/bin/python3 -I - "$STAGING/plan" "$ARCHIVE" "$RESTORE" "${MATCHES[@]+"${MATCHES[@]}"}" <<'EOF' \
    || die "Could not read INDEX.txt"
import os, re, sys
plan, archive, restore, patterns = sys.argv[1], sys.argv[2], sys.argv[3] == 'true', sys.argv[4:]
regexes = [re.compile(p) for p in patterns]
ENC = dict(encoding='utf-8', errors='surrogateescape')

header, entries, in_body = [], [], False
with open(os.path.join(plan, 'INDEX.txt'), **ENC) as f:
    for line in f:
        line = line.rstrip('\n')
        if not in_body:
            if line == '---':
                in_body = True
            else:
                header.append(line)
            continue
        head, sep, tar = line.rpartition(' -> ')
        parts = head.split(None, 5)
        if not sep or len(parts) < 6:
            continue
        perm, size, path = parts[0], parts[2], parts[5]
        if perm.startswith('l'):
            path = path.split(' -> ', 1)[0]
        elif perm.startswith('h'):
            path = path.split(' link to ', 1)[0]
        entries.append((tar, path, int(size) if size.isdigit() else 0))

# archive.sh writes the source folder first; packems puts it last on its command line
source = ''
if len(header) > 1 and header[1].startswith('archived to:'):
    source = header[0]
else:
    for h in header:
        if h.startswith('command_line:') and h.split()[-1].startswith('/'):
            source = h.split()[-1]
if not source and entries:
    source = os.path.commonpath([p for _, p, _ in entries])
source = source.rstrip('/')
# Keep the source folder's own name: strip the components of its parent
strip = 0 if restore else len([c for c in os.path.dirname(source).split('/') if c])

members, nbytes = {}, 0
for tar, path, size in entries:
    if regexes and not any(r.search(path) for r in regexes):
        continue
    members.setdefault(tar, []).append(path.lstrip('/'))
    nbytes += size


# Tar balls may sit in folders (oifs/x.tar); listing.tsv has paths below the archive folder
online, sizes = {}, {}
with open(os.path.join(plan, 'listing.tsv'), **ENC) as f:
    for line in f:
        c = line.rstrip('\n').split('\t')
        sizes[c[0]] = int(c[1])
        online[c[0]] = c[3] == '1'

missing = [t for t in members if t not in sizes]
with open(os.path.join(plan, 'tars.txt'), 'w') as out:
    for tar in sorted(members):
        os.makedirs(os.path.dirname(os.path.join(plan, tar + '.members')), exist_ok=True)
        with open(os.path.join(plan, tar + '.members'), 'w', **ENC) as m:
            m.write('\n'.join(members[tar]) + '\n')
        out.write('%s\t%d\t%d\t%d\n' % (tar, len(members[tar]), sizes.get(tar, 0), online.get(tar, False)))
with open(os.path.join(plan, 'info'), 'w') as out:
    out.write('SOURCE\t%s\nSTRIP\t%d\n' % (source, strip))

print('Source folder: %s' % source)
print('Files:         %d of %d (%.1f GB unpacked)' % (sum(len(v) for v in members.values()), len(entries), nbytes / 1e9))
print('Tar balls:     %d, %.1f GB to download, %d already online'
      % (len(members), sum(sizes.get(t, 0) for t in members) / 1e9, sum(online.get(t, False) for t in members)))
if missing:
    print('ERROR: tar balls listed in INDEX.txt but not in the archive: ' + ' '.join(sorted(missing)))
    sys.exit(1)
EOF

SOURCE=$(awk -F '\t' '$1 == "SOURCE" {print $2}' "$STAGING/plan/info")
STRIP=$(awk -F '\t' '$1 == "STRIP" {print $2}' "$STAGING/plan/info")
mapfile -t TARS < <(cut -f1 "$STAGING/plan/tars.txt")
[ ${#TARS[@]} -gt 0 ] || die "No files match"
if $RESTORE; then
    log "Unpacking to the original paths below $SOURCE"
else
    log "Unpacking to $TARGET/$(basename "$SOURCE")/..."
fi

if $DRY_RUN; then
    echo ""
    echo "Tar balls (files selected, size in GB, online):"
    awk -F '\t' '{printf "  %s  %d files  %.1f GB  %s\n", $1, $2, $3 / 1e9, $4 ? "online" : "on tape"}' "$STAGING/plan/tars.txt"
    echo ""
    echo "Dry run complete - nothing was staged, downloaded or unpacked"
    exit 0
fi

if grep -q '\.zst$' "$STAGING/plan/tars.txt"; then
    [ -n "$ZSTD" ] || die "zstd not found in PATH, needed for .tar.zst"
fi

# =============================================================================
# Stage, download (WINDOW ahead), check md5, unpack
# =============================================================================

TODO=()
for t in "${TARS[@]}"; do
    [ -f "$STAGING/done/$t" ] || TODO+=("$t")
done
log "${#TODO[@]} of ${#TARS[@]} tar balls left to unpack"

if ! $RESTORE; then
    mkdir -p "$TARGET" || die "Cannot create $TARGET"
fi

# Ask the HSM to stage the tar balls from position $1 on, up to STAGE_BYTES
# (always at least one), so the project's online cache does not overflow
declare -A REQUESTED=()
stage_ahead() {
    local i=$1 sum=0 t
    for ((; i < ${#TODO[@]}; i++)); do
        t=${TODO[$i]}
        sum=$((sum + ${SIZE[$t]:-0}))
        [ $sum -gt "$STAGE_BYTES" ] && [ "$i" -gt "$1" ] && break
        [ -n "${REQUESTED[$t]:-}" ] && continue
        REQUESTED[$t]=1
        if [ "${ONLINE[$t]:-0}" != 1 ] && [ ! -f "$STAGING/tars/$t" ]; then
            stage "$t" || die "Staging $t failed, see $STAGING/logs/stage_$(logname "$t").log"
            log "$t: staging from tape requested"
        fi
    done
}

# Downloads run in the background, WINDOW ahead, and only for files that are
# online; a finished download is renamed into place by rsync, so a file in
# tars/ is complete
declare -A DL_PID=()
next=0
start_next() {
    local t
    while [ $next -lt ${#TODO[@]} ] && [ ${#DL_PID[@]} -lt "$WINDOW" ]; do
        t=${TODO[$next]}
        if [ -f "$STAGING/tars/$t" ]; then
            DL_PID[$t]=local
        else
            [ "${ONLINE[$t]:-0}" = 1 ] || break
            download "$t" > "$STAGING/logs/copy_$(logname "$t").log" 2>&1 &
            DL_PID[$t]=$!
        fi
        next=$((next + 1))
    done
}

START=$SECONDS
for ((i = 0; i < ${#TODO[@]}; i++)); do
    t=${TODO[$i]}
    tarfile="$STAGING/tars/$t"
    copylog="$STAGING/logs/copy_$(logname "$t").log"
    unpacklog="$STAGING/logs/unpack_$(logname "$t").err"
    stage_ahead "$i"
    start_next
    if [ -z "${DL_PID[$t]:-}" ]; then
        log "$t: waiting for the tape ..."
        wait_online "$t" || die "$t did not come online within 48 h"
        start_next
    fi
    if [ "${DL_PID[$t]}" != local ]; then
        wait "${DL_PID[$t]}" || die "Download of $t failed, see $copylog"
    fi
    unset "DL_PID[$t]"
    start_next

    # The HSM stores an md5 per tape copy; a file not yet on tape has none
    md5s=${MD5S[$t]:-}
    if [ -n "$md5s" ]; then
        l=$(md5sum "$tarfile" | cut -d' ' -f1)
        for r in ${md5s//,/ }; do
            [ "$l" = "$r" ] || die "$t: md5 mismatch, local $l, tape copies $md5s"
        done
        check="md5 matches $(wc -w <<<"${md5s//,/ }") tape copies"
    else
        check="not yet on tape, transfer checked by rsync"
    fi

    t0=$SECONDS
    # -C only applies to names after it on the command line, so it must precede -T
    if $RESTORE; then
        tarflags=(-b 2048 -x --skip-old-files -C /)
    else
        tarflags=(-b 2048 -x --skip-old-files -C "$TARGET" --strip-components="$STRIP")
    fi
    tarflags+=(--verbatim-files-from -T "$STAGING/plan/$t.members")
    if [[ $t == *.zst ]]; then
        "$ZSTD" -dcq "$tarfile" | tar "${tarflags[@]}" -f - 2> "$unpacklog"
        rcs=("${PIPESTATUS[@]}")
    else
        tar "${tarflags[@]}" -f "$tarfile" 2> "$unpacklog"
        rcs=($? 0)
    fi
    [ "${rcs[1]}" -eq 0 ] || die "$t: zstd exited with ${rcs[1]}, see $unpacklog"
    [ "${rcs[0]}" -eq 0 ] || die "$t: tar exited with ${rcs[0]}, see $unpacklog"

    mkdir -p "$(dirname "$STAGING/done/$t")"
    date '+%F %T' > "$STAGING/done/$t"
    $KEEP_TARS || rm -f "$tarfile"
    log "$t: $(awk -F '\t' -v t="$t" '$1 == t {print $2}' "$STAGING/plan/tars.txt") files unpacked in $((SECONDS - t0)) s ($check)"
done

for t in "${TARS[@]}"; do
    [ -f "$STAGING/done/$t" ] || die "$t was not unpacked; resubmit the same command to resume"
done

ELAPSED=$((SECONDS - START))
echo ""
echo "========================================"
log "Retrieve complete: ${#TARS[@]} tar balls, run time $((ELAPSED / 3600))h $((ELAPSED % 3600 / 60))m"
if $RESTORE; then
    echo "  Files restored to their original paths below $SOURCE"
else
    echo "  Files are in $TARGET/$(basename "$SOURCE")"
fi
echo "  Existing files were left untouched (tar --skip-old-files)"
$KEEP_TARS && echo "  Downloaded tar balls kept in $STAGING/tars"
echo "========================================"
