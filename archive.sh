#!/bin/bash
#SBATCH --job-name=archive
#SBATCH --partition=smp
#SBATCH --account=clidyn.clidyn
#SBATCH --time=12:00:00
#SBATCH --qos=12h
#SBATCH --cpus-per-task=8
#SBATCH --mem=16G
#SBATCH --output=archive_%j.log

# =============================================================================
# Archive a directory from Albedo to the AWI tape archive (HSM, ScoutAM)
#
# Packs SOURCE into tar balls and uploads each tar ball to hsm.dmawi.de with
# rsync while the next one is being packed. The source is never modified. When
# every tar ball has passed all checks, a delete_source.sh is written to the
# state directory so the source can be removed by hand once the HSM has written
# the tar balls to tape.
#
# Modes:
#   generic  (default) ~90 GB tar balls in directory order, see plan_generic.py
#   awiesm3  AWI-ESM3 experiment folder: one output variable per tar ball (in
#            chunks of whole years), one tar ball per restart date, logs and
#            config together; see plan_awiesm3.py
#
# Usage:
#   1. ssh key login to hsm.dmawi.de must work without a password:
#        ssh -o BatchMode=yes hsm.dmawi.de hostname
#   2. Preview the plan:
#        ./archive.sh --dry-run SOURCE DEST
#   3. Submit:
#        sbatch archive.sh --md5 --compare --delete-scratch SOURCE DEST
#
# Example:
#   sbatch archive.sh --mode awiesm3 --md5 --compare --delete-scratch \
#       /albedo/work/projects/p_awiesm3_cmip7/$USER/runtime/my_experiment \
#       /hs/D-P/projects/p_cmip7_raw_out/my_experiment
#
# A job stops starting new tar balls when its time limit comes close, waits for
# the running uploads and submits itself again. Resubmitting the same command
# by hand also resumes: finished tar balls are skipped.
# =============================================================================

set -u
set -o pipefail

usage() {
    echo "Usage: sbatch archive.sh [OPTIONS] SOURCE DEST"
    echo ""
    echo "Pack SOURCE into tar balls and upload them to DEST (/hs/...) on hsm.dmawi.de with rsync."
    echo ""
    echo "Options:"
    echo "  --mode MODE       generic (default) or awiesm3 (per-variable tar balls of an AWI-ESM3 experiment)"
    echo "  --md5             Record the md5sum of each tar ball; delete_source.py compares it with the md5"
    echo "                    of every tape copy before it deletes anything"
    echo "  --compare         Compare each tar ball against the source files (tar --compare)"
    echo "  --delete-scratch  Remove each staged tar ball once all enabled checks passed (needs --md5)"
    echo "  --window N        Max tar balls on scratch, being packed or waiting for upload"
    echo "                    (default 3 with one packer, 2*packers+1 with more; with --delete-scratch)"
    echo "  --packers N       Pack N tar balls at the same time (default 2 in awiesm3, 1 in generic); helps when reading"
    echo "                    the source, not the upload, limits the speed"
    echo "  --target-gb N     generic: target tar ball size in GB before compression (default 90)"
    echo "  --max-gb N        Maximum tar ball size in GB (generic: before compression, default 100;"
    echo "                    awiesm3: on tape, default 100; at ~10 MB/s per stream a"
    echo "                    100 GB tar ball uploads in about 3 hours)"
    echo "  --min-gb N        awiesm3: smaller variables are bundled (default 10)"
    echo "  --restart-every N awiesm3: only archive restarts that end a multiple of N years, and the last one"
    echo "                    (default 10; 1 keeps all; 'last' only the last one, e.g. for a spinup)"
    echo "  --years Y0-Y1     awiesm3: only these model years, for a run that is still going on."
    echo "                    Files without a year are packed as a snapshot and never deleted"
    echo "  --zstd            generic: compress tar balls with zstd (.tar.zst), using all CPUs of the job."
    echo "                    awiesm3 decides per tar ball and always compresses where it pays off"
    echo "  --zstd-level N    zstd compression level (default 3, implies --zstd)"
    echo "  --cache-tb N      Upload only while less than N TB in DEST wait to be written to tape (default 6;"
    echo "                    the project's online cache is 10 TB). 0 turns the check off"
    echo "  --release-at P    Release what is already on tape from the project's online cache when it is"
    echo "                    P% full (default 80; as hsm-release.sh does at 90%). 0 turns it off"
    echo "  --staging DIR     Where tar balls are written (default /albedo/scratch/user/<user>/archive_staging/<name>)"
    echo "  --state DIR       Plan, logs and checksums (default /albedo/work/user/<user>/archive_state/<name>)"
    echo "  --margin-hours N  Start no new tar ball when less than N hours of the job are left (default 2)"
    echo "  --no-resubmit     Do not submit a follow-up job when the time limit stops this one"
    echo "  --update-tool     Replace the copy of the scripts in <state>/tool with this version"
    echo "  --moved-from OLD  Resume an archive whose source was moved (copied with cp -a) from OLD to SOURCE:"
    echo "                    reads from SOURCE, but the tar balls keep the paths below OLD, like the ones"
    echo "                    already archived, so INDEX.txt and retrieve.sh stay consistent"
    echo "  -n, --dry-run     Only create and show the packing plan"
    echo "  -h, --help        Show this help message and exit"
    echo ""
    echo "delete_source.sh is only written when --md5 and --compare were used and every check passed."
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
ORIG_ARGS=("$@")
MODE=generic
MD5=false
COMPARE=false
DELETE_SCRATCH=false
DRY_RUN=false
WINDOW=""
PACKERS=""
TARGET_GB=90
MAX_GB=""
MIN_GB=10
YEARS=""
RESTART_EVERY=10
STAGING=""
STATE=""
CACHE_TB=6
RELEASE_AT=80
ZSTD_LEVEL=""
MARGIN_HOURS=2
RESUBMIT=true
UPDATE_TOOL=false
MOVED_FROM=""
POSITIONAL=()
while [[ $# -gt 0 ]]; do
    case $1 in
        --mode) MODE=$2; shift ;;
        --md5) MD5=true ;;
        --compare) COMPARE=true ;;
        --delete-scratch) DELETE_SCRATCH=true ;;
        --window) WINDOW=$2; shift ;;
        --packers) PACKERS=$2; shift ;;
        --target-gb) TARGET_GB=$2; shift ;;
        --max-gb) MAX_GB=$2; shift ;;
        --min-gb) MIN_GB=$2; shift ;;
        --years) YEARS=$2; shift ;;
        --restart-every) RESTART_EVERY=$2; shift ;;
        --cache-tb) CACHE_TB=$2; shift ;;
        --release-at) RELEASE_AT=$2; shift ;;
        --zstd) ZSTD_LEVEL=${ZSTD_LEVEL:-3} ;;
        --zstd-level) ZSTD_LEVEL=$2; shift ;;
        --staging) STAGING=$2; shift ;;
        --state) STATE=$2; shift ;;
        --margin-hours) MARGIN_HOURS=$2; shift ;;
        --no-resubmit) RESUBMIT=false ;;
        --update-tool) UPDATE_TOOL=true ;;
        --moved-from) MOVED_FROM=${2%/}; shift ;;
        -n|--dry-run) DRY_RUN=true ;;
        -h|--help) usage 0 ;;
        -*) echo "Unknown option: $1"; usage 1 ;;
        *) POSITIONAL+=("$1") ;;
    esac
    shift
done
[ ${#POSITIONAL[@]} -eq 2 ] || usage 1

case $MODE in
    generic) MAX_GB=${MAX_GB:-100}; PACKERS=${PACKERS:-1} ;;
    # Two packers more than doubled the speed on /work (piControl, Dec 2026)
    # 100 GB: writing into /hs runs at ~10 MB/s per stream, so a tar ball uploads in
    # about 3 hours and one cut off by the job time limit costs little (Dec 2026)
    awiesm3) MAX_GB=${MAX_GB:-100}; ZSTD_LEVEL=${ZSTD_LEVEL:-3}; PACKERS=${PACKERS:-2} ;;
    *) die "Unknown mode: $MODE (generic or awiesm3)" ;;
esac
[[ $MARGIN_HOURS =~ ^[0-9]+$ ]] || die "--margin-hours needs a whole number: $MARGIN_HOURS"
[[ $RESTART_EVERY =~ ^([1-9][0-9]*|last)$ ]] || die "--restart-every needs a number of 1 or more, or last: $RESTART_EVERY"
[[ $CACHE_TB =~ ^[0-9]+([.][0-9]+)?$ ]] || die "--cache-tb needs a number: $CACHE_TB"
CACHE_BYTES=$(awk -v t="$CACHE_TB" 'BEGIN {printf "%d", t * 1e12}')
[[ $RELEASE_AT =~ ^[0-9]+$ ]] && [ "$RELEASE_AT" -le 100 ] || die "--release-at needs a percentage: $RELEASE_AT"
[[ $PACKERS =~ ^[1-9][0-9]*$ ]] || die "--packers needs a number of 1 or more: $PACKERS"
WINDOW=${WINDOW:-$((PACKERS == 1 ? 3 : 2 * PACKERS + 1))}
[[ $WINDOW =~ ^[0-9]+$ ]] && [ "$WINDOW" -gt "$PACKERS" ] \
    || die "--window needs a number larger than --packers ($PACKERS): $WINDOW"

SOURCE=$(realpath -e "${POSITIONAL[0]}") || die "Source does not exist: ${POSITIONAL[0]}"
[ -d "$SOURCE" ] || die "Source is not a directory: $SOURCE"
DEST=${POSITIONAL[1]%/}
# Archive paths go through eval in the HSM's restricted shell, so plain characters only
[[ $DEST =~ ^/hs/[A-Za-z0-9._+/-]+$ && $DEST != *..* ]] \
    || die "Destination must be in the archive (/hs/...) and use only A-Z a-z 0-9 . _ + - /: $DEST"
# The HSM project, whose online cache is released when it fills up
HSM_PROJECT=""
HSM_PROJECT_DIR=""
if [[ $DEST =~ ^(/hs/[^/]+/projects/([^/]+)) ]]; then
    HSM_PROJECT_DIR=${BASH_REMATCH[1]}
    HSM_PROJECT=${BASH_REMATCH[2]}
fi
NAME=$(basename "$SOURCE")
# A part of a run gets its own name, and with it its own state and staging folders
if [ -n "$YEARS" ]; then
    [ "$MODE" = awiesm3 ] || die "--years needs --mode awiesm3"
    [[ $YEARS =~ ^([0-9]{4,})-([0-9]{4,})$ ]] && [ "${BASH_REMATCH[1]}" -le "${BASH_REMATCH[2]}" ] \
        || die "--years needs FIRST-LAST, e.g. 1850-2049: $YEARS"
    NAME="${NAME}_${YEARS}"
fi

STAGING=${STAGING:-/albedo/scratch/user/${USER}/archive_staging/${NAME}}
STATE=${STATE:-/albedo/work/user/${USER}/archive_state/${NAME}}
case "$STATE/" in "$SOURCE"/*) die "State directory must not be inside the source: $STATE" ;; esac
case "$STAGING/" in "$SOURCE"/*) die "Staging directory must not be inside the source: $STAGING" ;; esac
if $DELETE_SCRATCH && ! $MD5; then
    die "--delete-scratch needs --md5"
fi

# generic compresses all tar balls or none; awiesm3 decides per tar ball.
ZSTD=""
COMPRESS=none
if [ -n "$ZSTD_LEVEL" ]; then
    [[ $ZSTD_LEVEL =~ ^[0-9]+$ ]] || die "--zstd-level needs a number: $ZSTD_LEVEL"
    ZSTD=$(command -v zstd) || die "zstd not found in PATH"
    THREADS=${SLURM_CPUS_PER_TASK:-4}
    # The packers share the CPUs
    THREADS=$(( THREADS / PACKERS > 0 ? THREADS / PACKERS : 1 ))
    COMPRESS=zstd
fi
[ "$MODE" = awiesm3 ] && COMPRESS=per-tar

# The batch script runs from a spool copy, so locate the repository through Slurm
if [ -n "${SLURM_JOB_ID:-}" ]; then
    JOB_INFO=$(scontrol show job "$SLURM_JOB_ID")
    SCRIPT_PATH=$(sed -n 's/^ *Command=\([^ ]*\).*/\1/p' <<<"$JOB_INFO")
else
    SCRIPT_PATH=$(realpath "${BASH_SOURCE[0]}")
fi
[ -n "${ARCHIVE_TOOL:-}" ] && SCRIPT_PATH="$ARCHIVE_TOOL/archive.sh"
SCRIPT_DIR=$(dirname "$SCRIPT_PATH")

# Each archive runs from its own copy of the scripts in <state>/tool, so later
# changes to the repository do not reach it or its follow-up jobs. Started from
# the repository again, it hands over to that copy (--update-tool replaces it).
TOOL="$STATE/tool"
if [ "$SCRIPT_DIR" != "$TOOL" ] && [ -f "$TOOL/archive.sh" ] && ! $UPDATE_TOOL; then
    log "Running the scripts copied to $TOOL ($(cut -c1-12 "$TOOL/VERSION" 2>/dev/null | head -1))"
    ARCHIVE_TOOL=$TOOL exec /bin/bash "$TOOL/archive.sh" "${ORIG_ARGS[@]}"
fi
for f in delete_source.py hsm.py plan_awiesm3.py plan_generic.py; do
    [ -f "$SCRIPT_DIR/$f" ] || die "$f not found next to $SCRIPT_PATH"
done
HSM=(/usr/bin/python3 -I "$SCRIPT_DIR/hsm.py")

# Stop starting new tar balls this long before the job's time limit
DEADLINE=""
if [ -n "${SLURM_JOB_ID:-}" ] && ! $DRY_RUN; then
    left=$(squeue -h -j "$SLURM_JOB_ID" -o %L 2>/dev/null)
    if [[ $left =~ ^(([0-9]+)-)?(([0-9]+):)?([0-9]+):([0-9]+)$ ]]; then
        secs=$(( ${BASH_REMATCH[2]:-0} * 86400 + 10#${BASH_REMATCH[4]:-0} * 3600 \
                 + 10#${BASH_REMATCH[5]} * 60 + 10#${BASH_REMATCH[6]} ))
        DEADLINE=$(( $(date +%s) + secs - MARGIN_HOURS * 3600 ))
    fi
fi

VERSION_INFO=$({ git -C "$SCRIPT_DIR" log -1 --format='%H %cd %s'; git -C "$SCRIPT_DIR" status --short; } 2>&1)

echo "========================================"
echo "AWI HSM Archive Script"
echo "Date: $(date)"
echo "User: $USER"
if $DRY_RUN; then
    echo "MODE: DRY RUN (only the packing plan is created)"
fi
echo "========================================"
echo ""
echo "Configuration:"
echo "  Mode:           $MODE"
echo "  Source:         $SOURCE"
echo "  Archive:        $DEST"
echo "  Staging:        $STAGING"
echo "  State:          $STATE"
echo "  HSM:            ${HSM_HOST:-hsm.dmawi.de}, at most ${HSM_CONN:-5} connections"
if [ "$CACHE_BYTES" -gt 0 ]; then
    echo "  Upload while:   less than ${CACHE_TB} TB in the archive folder wait for tape"
fi
if [ "$RELEASE_AT" -gt 0 ] && [ -n "$HSM_PROJECT" ]; then
    echo "  Release cache:  at ${RELEASE_AT}% of the online quota of HSM project $HSM_PROJECT"
fi
if [ "$MODE" = awiesm3 ]; then
    echo "  Years:          ${YEARS:-all}"
    echo "  Tar size:       ${MIN_GB}-${MAX_GB}GB on tape"
    echo "  Compression:    zstd level $ZSTD_LEVEL where it pays off, $THREADS threads per packer"
else
    echo "  Tar size:       ${TARGET_GB}GB (max ${MAX_GB}GB) before compression"
    if [ -n "$ZSTD" ]; then
        echo "  Compression:    zstd level $ZSTD_LEVEL, $THREADS threads"
    else
        echo "  Compression:    none"
    fi
fi
echo "  md5 check:      $MD5"
echo "  tar compare:    $COMPARE"
echo "  Packers:        $PACKERS"
echo "  Delete scratch: $DELETE_SCRATCH (window $WINDOW)"
if [ -n "$DEADLINE" ]; then
    echo "  New tar balls:  until $(date -d "@$DEADLINE" '+%F %T') (${MARGIN_HOURS}h before the time limit)"
fi
echo ""

if ! $DRY_RUN; then
    out=$("${HSM[@]}" run hostname 2>&1) \
        || die "No ssh key login to ${HSM_HOST:-hsm.dmawi.de}: $out (test with: ssh -o BatchMode=yes hsm.dmawi.de hostname)"
    log "HSM connection works ($out)"
fi

mkdir -p "$STATE"/{plan,idx,manifest,md5,compare,packed,done,logs} || die "Cannot create $STATE"
mkdir -p "$STAGING" || die "Cannot create $STAGING"

# Keep the Slurm log of this job with the rest of the state, as
# <state>/archive_<job>.log, copied when the script ends (also after an error)
JOB_LOG=$(sed -n 's/^ *StdOut=\(.*\)$/\1/p' <<<"${JOB_INFO:-}")
if ! $DRY_RUN && [ -n "${SLURM_JOB_ID:-}" ] && [ -f "$JOB_LOG" ]; then
    copy_job_log() {
        cp -p "$JOB_LOG" "$STATE/archive_${SLURM_JOB_ID}.log" 2>/dev/null || true
    }
    trap copy_job_log EXIT
    # Slurm stops a job with SIGTERM; exit through the EXIT trap
    trap 'exit 143' TERM
fi

# One job per state directory: a second one would pack and upload the same tar
# balls. flock only holds within one node on GPFS, so a helper holds an fcntl
# lock until this script ends (it waits for its uploads before it ends). It
# waits up to 2 minutes for the lock, which the job before a follow-up job
# can still hold for a few seconds after it ended.
"${HSM[@]}" hold "$STATE/lock" $$ 120 > "$STATE/lock.holder" 2>&1 &
holder=$!
disown "$holder"   # keeps 'wait' below from waiting for it
for _ in $(seq 150); do
    grep -q '^locked' "$STATE/lock.holder" 2>/dev/null && break
    kill -0 "$holder" 2>/dev/null || break
    sleep 1
done
grep -q '^locked' "$STATE/lock.holder" || die "Another archive.sh is already working on $STATE"

if ! $DRY_RUN && [ "$SCRIPT_DIR" != "$TOOL" ] && { $UPDATE_TOOL || [ ! -f "$TOOL/archive.sh" ]; }; then
    mkdir -p "$TOOL" && cp "$SCRIPT_DIR"/{archive.sh,plan_awiesm3.py,plan_generic.py,delete_source.py,hsm.py} "$TOOL/" \
        || die "Cannot copy the scripts to $TOOL"
    echo "$VERSION_INFO" > "$TOOL/VERSION"
    log "Copied the scripts to $TOOL, follow-up jobs run that copy"
fi

# A state directory belongs to one source, destination and mode
CONFIG="$STATE/config"

# The source was moved (cp -a keeps sizes and mtimes) after part of it was
# archived: point the plan and the manifests at the new place and remember the
# old one, under which the tar balls store their files (ARCHIVED_AS). Done once;
# later runs find SOURCE in the config already.
if [ -n "$MOVED_FROM" ] && [ -f "$CONFIG" ] && grep -qxF "SOURCE	$MOVED_FROM" "$CONFIG"; then
    $DRY_RUN && die "--moved-from rewrites the state; run it without --dry-run"
    [[ $MOVED_FROM == /* ]] || die "--moved-from needs an absolute path: $MOVED_FROM"
    log "Source moved from $MOVED_FROM: pointing the plan and manifests in $STATE at $SOURCE"
    /usr/bin/python3 -I - "$STATE" "$MOVED_FROM" "$SOURCE" <<'EOF' || die "Could not rewrite the state for the moved source"
import os, sys
state, old, new = sys.argv[1], sys.argv[2] + '/', sys.argv[3] + '/'
ENC = dict(encoding='utf-8', errors='surrogateescape')

def rewrite(path, col):
    with open(path, **ENC) as f:
        lines = f.read().split('\n')
    changed = missing = 0
    for i, line in enumerate(lines):
        c = line.split('\t')
        if len(c) > col and c[col].startswith(old):
            c[col] = new + c[col][len(old):]
            lines[i] = '\t'.join(c)
            changed += 1
            if not os.path.lexists(c[col]):
                missing += 1
    tmp = path + '.moved'
    with open(tmp, 'w', **ENC) as f:
        f.write('\n'.join(lines))
    os.replace(tmp, path)
    return changed, missing

n = {'plan': [0, 0], 'manifest': [0, 0]}
for sub, ext, col in (('plan', '.lst', 0), ('manifest', '.tsv', 3)):
    for root, _, files in os.walk(os.path.join(state, sub)):
        for name in files:
            if name.endswith(ext):
                c, m = rewrite(os.path.join(root, name), col)
                n[sub][0] += c
                n[sub][1] += m
print('rewrote %d paths in the plan and %d in the manifests' % (n['plan'][0], n['manifest'][0]))
missing = n['plan'][1] + n['manifest'][1]
if missing:
    print('ERROR: %d of these paths do not exist below %s' % (missing, new))
    sys.exit(1)
EOF
    awk -F '\t' -v s="$SOURCE" -v o="$MOVED_FROM" 'BEGIN {OFS = FS}
        $1 == "SOURCE" {$2 = s} $1 == "ARCHIVED_AS" {seen = 1} {print}
        END {if (!seen) print "ARCHIVED_AS", o}' "$CONFIG" > "$CONFIG.moved" && mv "$CONFIG.moved" "$CONFIG"
fi

if [ -f "$CONFIG" ]; then
    grep -qxF "SOURCE	$SOURCE" "$CONFIG" && grep -qxF "DEST	$DEST" "$CONFIG" \
        || die "$STATE was used for a different source or destination, see $CONFIG"
    old=$(awk -F '\t' '$1 == "MODE" {print $2}' "$CONFIG")
    [ "${old:-generic}" = "$MODE" ] || die "$STATE was used in mode '${old:-generic}', this run uses '$MODE'"
    old=$(awk -F '\t' '$1 == "COMPRESS" {print $2}' "$CONFIG")
    [ "${old:-none}" = "$COMPRESS" ] \
        || die "$STATE was used with compression '${old:-none}', this run uses '$COMPRESS'"
    old=$(awk -F '\t' '$1 == "YEARS" {print $2}' "$CONFIG")
    [ "${old:-all}" = "${YEARS:-all}" ] || die "$STATE was used for years '${old:-all}', this run uses '${YEARS:-all}'"
else
    printf 'SOURCE\t%s\nDEST\t%s\nNAME\t%s\nCOMPRESS\t%s\nMODE\t%s\nYEARS\t%s\n' \
        "$SOURCE" "$DEST" "$NAME" "$COMPRESS" "$MODE" "${YEARS:-all}" > "$CONFIG"
fi

# Files of a moved source are read from SOURCE but stored under the old path
ARCHIVED_AS=$(awk -F '\t' '$1 == "ARCHIVED_AS" {print $2}' "$CONFIG" 2>/dev/null)
PACK_NAMES=()
CMP_NAMES=()
if [ -n "$ARCHIVED_AS" ] && [ "$ARCHIVED_AS" != "$SOURCE" ]; then
    # Member names have no leading /; S: symlink targets stay as they are
    PACK_NAMES=(--transform "s|^${SOURCE#/}/|${ARCHIVED_AS#/}/|S")
    CMP_NAMES=(--transform "s|^${ARCHIVED_AS#/}/|${SOURCE#/}/|S")
    SOURCE_RE=$(printf '%s' "$SOURCE" | sed 's/[][\\.*^$|]/\\&/g')
    log "Tar balls store the files under $ARCHIVED_AS, where they were before they were moved"
fi

# A finished archive there would be overwritten
if ! $DRY_RUN && [ ! -f "$STATE/dest_checked" ]; then
    ! "${HSM[@]}" run ls -d "$DEST/INDEX.txt" > /dev/null 2>&1 \
        || die "$DEST already holds an archive (INDEX.txt); give each archive, and each --years part, its own folder"
    touch "$STATE/dest_checked"
fi
cp "$SCRIPT_DIR/delete_source.py" "$SCRIPT_DIR/hsm.py" "$STATE/"

# A previous failure is kept for reference; this run starts clean
if [ -f "$STATE/FAILED" ]; then
    mv "$STATE/FAILED" "$STATE/FAILED.$(date +%Y%m%d_%H%M%S)"
fi
rm -f "$STATE/ALL_OK" "$STATE/delete_source.sh"

# =============================================================================
# Plan: one file list (.lst) per tar ball, and plan/tars.tsv with the tar ball
# names (which may include a folder, e.g. oifs/tas_1850-1859.tar) and their
# compression
# =============================================================================

PLAN="$STATE/plan"
if [ ! -f "$STATE/plan.ok" ]; then
    rm -rf "${PLAN:?}"/*
    if [ "$MODE" = awiesm3 ]; then
        log "Planning tar balls with plan_awiesm3.py (scans the source and samples compression) ..."
        /usr/bin/python3 -I "$SCRIPT_DIR/plan_awiesm3.py" --min-gb "$MIN_GB" --max-gb "$MAX_GB" \
            ${YEARS:+--years "$YEARS"} --restart-every "$RESTART_EVERY" \
            --zstd "$ZSTD" "$SOURCE" "$PLAN" > "$STATE/plan.log" 2>&1
        rc=$?
        [ $rc -eq 0 ] || die "plan_awiesm3.py failed (exit $rc), see $STATE/plan.log"
    else
        log "Planning tar balls with plan_generic.py (scans the whole source) ..."
        /usr/bin/python3 -I "$SCRIPT_DIR/plan_generic.py" --target-gb "$TARGET_GB" --max-gb "$MAX_GB" \
            --compress "$COMPRESS" --name "$NAME" "$SOURCE" "$PLAN" > "$STATE/plan.log" 2>&1
        rc=$?
        [ $rc -eq 0 ] || die "plan_generic.py failed (exit $rc), see $STATE/plan.log"
    fi
    touch "$STATE/plan.ok"
fi

# Column 7 'keep': files without a year in a --years part. The running
# experiment may change them while they are packed, and they are never deleted.
TARS=()
declare -A EXT_OF=() KEEP_OF=()
while IFS='|' read -r n c k; do
    TARS+=("$n")
    if [ "$c" = zstd ]; then EXT_OF[$n]=.zst; else EXT_OF[$n]=""; fi
    if [ "$k" = keep ]; then KEEP_OF[$n]=true; else KEEP_OF[$n]=false; fi
done < <(awk -F '\t' '{print $1 "|" $2 "|" $7}' "$PLAN/tars.tsv")
TOTAL=${#TARS[@]}
[ "$TOTAL" -gt 0 ] || die "No tar balls planned, see $STATE/plan.log"
NFILES=$(for n in "${TARS[@]}"; do cat "$PLAN/$n.lst"; done | wc -l)
log "Plan: $TOTAL tar balls, $NFILES files, $(awk -F '\t' '{r += $4; t += $5} END {printf "%.0f GB, about %.0f GB on tape", r / 1e9, t / 1e9}' "$PLAN/tars.tsv")"

if $DRY_RUN; then
    echo ""
    cat "$STATE/plan.log"
    echo ""
    echo "Dry run complete - nothing was packed or uploaded"
    exit 0
fi

# Tar balls in subfolders need the same subfolders in the state and staging directories
for sub in $(printf '%s\n' "${TARS[@]}" | grep / | xargs -r -n1 dirname | sort -u); do
    for d in idx manifest md5 compare packed done logs; do
        mkdir -p "$STATE/$d/$sub"
    done
    mkdir -p "$STAGING/$sub"
done

# =============================================================================
# Per tar ball: upload, md5 and compare run in a background worker
# =============================================================================

fail() {
    echo "$*" >> "$STATE/FAILED"
    log "FAILED: $*"
}

# Create a folder in the archive (mkdir -p)
remote_dir() {
    "${HSM[@]}" run mkdir -p "$1" > /dev/null
}

# Size of an archive file as the HSM sees it, empty if it is missing
remote_size() {
    "${HSM[@]}" ls "$1" 2>/dev/null | cut -f2
}

# Wait until less than CACHE_BYTES (counting the next upload of $1 bytes) wait
# in DEST to be written to tape. The project's online cache holds 10 TB and the
# HSM only releases data that is on tape, so uploads must not run ahead of it.
wait_for_cache() {
    local need=$1 pending said=false
    [ "$CACHE_BYTES" -gt 0 ] || return 0
    while true; do
        release_if_full
        if pending=$("${HSM[@]}" pending "$DEST" 2>&1) && [[ $pending =~ ^[0-9]+$ ]]; then
            if [ $((pending + need)) -le "$CACHE_BYTES" ] || [ "$pending" -eq 0 ]; then
                $said && echo "$(date '+%F %T') $((pending / 1000000000)) GB wait for tape, uploading"
                return 0
            fi
            $said || echo "$(date '+%F %T') $((pending / 1000000000)) GB wait for tape (limit ${CACHE_TB} TB), waiting ..."
            said=true
        else
            echo "$(date '+%F %T') could not read the archive state: $pending"
        fi
        sleep 600
    done
}

# The project's online cache (10 TB) also holds files that are already on tape
# until they are released. Like hsm-release.sh, release them when the cache is
# RELEASE_AT % full; only data on tape is released, so this is safe. Checked at
# most every 10 minutes by all uploads of this job together.
release_if_full() {
    local stamp="$STATE/release_checked" q online limit
    [ "$RELEASE_AT" -gt 0 ] && [ -n "$HSM_PROJECT" ] || return 0
    if [ -f "$stamp" ] && [ $(( $(date +%s) - $(stat -c %Y "$stamp") )) -lt 600 ]; then
        return 0
    fi
    touch "$stamp"
    q=$("${HSM[@]}" quota "$HSM_PROJECT" 2>&1) || { echo "could not read the HSM quota: $q"; return 0; }
    read -r online limit _ <<<"$q"
    [[ $online =~ ^[0-9]+$ && $limit =~ ^[1-9][0-9]*$ ]] || return 0
    if [ $((online * 100)) -ge $((limit * RELEASE_AT)) ]; then
        echo "$(date '+%F %T') online cache $((online / 1000000000)) of $((limit / 1000000000)) GB, releasing what is on tape"
        "${HSM[@]}" release "$HSM_PROJECT_DIR" > /dev/null 2>&1 || echo "release failed"
    fi
}

# Copy one file into an archive folder. rsync checks every transfer with a
# whole-file checksum, and -t keeps the mtime, so a file that is already there
# is not sent (and written to tape) a second time.
upload_file() {
    local src=$1 dir=$2 tries rc size
    for tries in 1 2 3; do
        "${HSM[@]}" slot rsync -t --timeout=900 -e "ssh -o BatchMode=yes -o ServerAliveInterval=60" \
            "$src" "${HSM_HOST:-hsm.dmawi.de}:$dir/"
        rc=$?
        if [ $rc -eq 0 ]; then
            size=$(remote_size "$dir/$(basename "$src")")
            if [ "$size" = "$(stat -c %s "$src")" ]; then
                echo "uploaded $(basename "$src") ($size bytes)"
                return 0
            fi
            echo "size in the archive '$size' differs from $(stat -c %s "$src")"
        else
            echo "rsync exited with $rc (try $tries)"
        fi
        sleep 120
    done
    return 1
}

process_tar() {
    local n=$1 ext=$2 keep=$3
    local f="$n$ext"
    local tarfile="$STAGING/$f" pid_md5="" pid_cmp="" ok=true rc l r
    local t0=$SECONDS

    if $MD5; then
        md5sum "$tarfile" > "$STATE/md5/$n.local" &
        pid_md5=$!
    fi
    if $COMPARE; then
        if [ -n "$ext" ]; then
            { "$ZSTD" -dcq "$tarfile" | tar -b 2048 -C / "${CMP_NAMES[@]}" -df -; } > "$STATE/logs/$n.compare" 2>&1 &
        else
            tar -b 2048 -C / "${CMP_NAMES[@]}" -df "$tarfile" > "$STATE/logs/$n.compare" 2>&1 &
        fi
        pid_cmp=$!
    fi

    wait_for_cache "$(stat -c %s "$tarfile")"
    upload_file "$tarfile" "$(dirname "$DEST/$f")" || ok=false

    if [ -n "$pid_md5" ] && ! wait "$pid_md5"; then
        echo "md5sum of $tarfile failed"
        ok=false
    fi
    if [ -n "$pid_cmp" ]; then
        wait "$pid_cmp"
        rc=$?
        if [ $rc -eq 0 ]; then
            touch "$STATE/compare/$n.ok"
        elif [ $rc -eq 1 ] && $keep; then
            # These files stay in the source, so a change since packing does not matter
            echo "differences to the source tolerated, its files are not deleted" > "$STATE/compare/$n.ok"
            echo "tar --compare: files changed since packing (tolerated), see $STATE/logs/$n.compare"
        elif [ $rc -eq 1 ] && [ ${#CMP_NAMES[@]} -gt 0 ] && [ -s "$STATE/logs/$n.compare" ] \
            && ! grep -qvE ': (Uid|Gid) differs$' "$STATE/logs/$n.compare"; then
            # Tar balls packed before the source was moved: the copy belongs to
            # whoever made it; contents, sizes, modes and times all match
            echo "only owner and group differ from the moved source" > "$STATE/compare/$n.ok"
            echo "tar --compare: only owner and group differ from the moved source (accepted), see $STATE/logs/$n.compare"
        else
            echo "tar --compare found differences (exit $rc), see $STATE/logs/$n.compare"
            ok=false
        fi
    fi
    # The HSM computes its md5 when it writes a tape copy, which can take hours.
    # delete_source.py compares this md5 with every tape copy before deleting.
    if $MD5 && $ok; then
        l=$(cut -d' ' -f1 "$STATE/md5/$n.local")
        if [[ $l =~ ^[0-9a-f]{32}$ ]]; then
            echo "$l" > "$STATE/md5/$n.ok"
            echo "md5 recorded: $l (compared with the tape copies by delete_source.py)"
        else
            echo "no md5 for $tarfile"
            ok=false
        fi
    fi

    if ! $ok; then
        fail "$n: checks failed, tar ball kept in $STAGING, see $STATE/logs/$n.log"
        return 1
    fi
    # done before the scratch copy goes, so the main loop never sees neither
    date '+%F %T' > "$STATE/done/$n"
    if $DELETE_SCRATCH; then
        rm -f "$tarfile" && echo "removed $tarfile"
    fi
    log "$n: uploaded and verified in $((SECONDS - t0)) s"
}

# Record type, size and mtime of each packed file for delete_source.py
write_manifest() {
    /usr/bin/python3 -I - "$1" "$2" <<'EOF'
import os, stat, sys
with open(sys.argv[1], encoding='utf-8', errors='surrogateescape') as lst, \
     open(sys.argv[2] + '~', 'w', encoding='utf-8', errors='surrogateescape') as out:
    for line in lst:
        path = line.rstrip('\n')
        if not path:
            continue
        try:
            st = os.lstat(path)
        except FileNotFoundError:
            continue   # went away while packing, only tolerated for 'keep' tar balls
        kind = 'l' if stat.S_ISLNK(st.st_mode) else 'f' if stat.S_ISREG(st.st_mode) else 'o'
        out.write('%s\t%d\t%d\t%s\n' % (kind, st.st_size, st.st_mtime_ns, path))
os.rename(sys.argv[2] + '~', sys.argv[2])
EOF
}

# True if tar only complained about files that changed or went away while it ran
only_changed() {
    ! grep '^tar: ' "$1" | grep -qv -e 'file changed as we read it' -e 'File removed before we read it' \
        -e 'Cannot stat: No such file or directory' -e 'Exiting with failure status due to previous errors'
}

# Finished tar balls waiting for upload; one being written is still called .tar~
staged_count() {
    find "$STAGING" -type f \( -name '*.tar' -o -name '*.tar.zst' \) | wc -l
}

# Tar balls being packed: the main loop creates <staging>/<n>.packing, the packer removes it
packing_count() {
    find "$STAGING" -type f -name '*.packing' | wc -l
}

count_done() {
    local n c=0
    for n in "${TARS[@]}"; do
        [ -f "$STATE/done/$n" ] && c=$((c + 1))
    done
    echo $c
}

# Pack one tar ball into the staging folder and record its files
pack_tar() {
    local n=$1 ext=$2
    local f="$n$ext" lst="$PLAN/$1.lst" t0=$SECONDS rcs raw size dt
    log "$f: packing $(wc -l < "$lst") files ..."
    rm -f "$STAGING/$f" "$STAGING/$f~" "$STATE/packed/$n"
    if [ -n "$ext" ]; then
        tar -b 2048 "${PACK_NAMES[@]}" --index-file="$STATE/idx/$n.idx" -cvvf - -T "$lst" 2> "$STATE/logs/$n.tar.err" \
            | "$ZSTD" "-$ZSTD_LEVEL" -T"$THREADS" -q -o "$STAGING/$f~" 2> "$STATE/logs/$n.zstd.err"
        rcs=("${PIPESTATUS[@]}")
    else
        tar -b 2048 "${PACK_NAMES[@]}" --index-file="$STATE/idx/$n.idx" -cvvf "$STAGING/$f~" -T "$lst" \
            > /dev/null 2> "$STATE/logs/$n.tar.err"
        rcs=($? 0)
    fi
    # tar exit 1 means a file changed while it was read, 2 a file could not be read
    if [ "${rcs[0]}" -ne 0 ] && ${KEEP_OF[$n]} && only_changed "$STATE/logs/$n.tar.err"; then
        log "$f: files changed while packing (tolerated, they stay in the source), see $STATE/logs/$n.tar.err"
    elif [ "${rcs[0]}" -ne 0 ]; then
        fail "$f: tar exited with ${rcs[0]}, see $STATE/logs/$n.tar.err"
        return 1
    fi
    if [ "${rcs[1]}" -ne 0 ]; then
        fail "$f: zstd exited with ${rcs[1]}, see $STATE/logs/$n.zstd.err"
        return 1
    fi
    mv "$STAGING/$f~" "$STAGING/$f"
    # tar -v lists the names as read, not as stored: show the stored (old) path
    if [ ${#PACK_NAMES[@]} -gt 0 ]; then
        sed -i "s| $SOURCE_RE/| $ARCHIVED_AS/|g" "$STATE/idx/$n.idx"
    fi
    if ! write_manifest "$lst" "$STATE/manifest/$n.tsv" 2> "$STATE/logs/$n.manifest.err"; then
        fail "$f: could not record file sizes, see $STATE/logs/$n.manifest.err"
        return 1
    fi
    touch "$STATE/packed/$n"
    raw=$(awk -F '\t' '{s += $2} END {printf "%d", s}' "$STATE/manifest/$n.tsv")
    size=$(stat -c %s "$STAGING/$f")
    echo "$raw $size" > "$STATE/logs/$n.bytes"
    dt=$((SECONDS - t0))
    log "$f: packed $(awk -v r="$raw" -v s="$size" 'BEGIN {printf "%.1f GB into %.1f GB (%.1fx)", r / 1e9, s / 1e9, r / (s > 0 ? s : 1)}') in ${dt} s ($((raw / (dt > 0 ? dt : 1) / 1000000)) MB/s read)"
}

# A background packer: pack, free the packer slot, then upload and check
pack_and_upload() {
    local n=$1 ext=$2 rc
    pack_tar "$n" "$ext"
    rc=$?
    rm -f "$STAGING/$n.packing"
    [ $rc -eq 0 ] || return $rc
    process_tar "$n" "$ext" "${KEEP_OF[$n]}" > "$STATE/logs/$n.log" 2>&1
}

if ! $DELETE_SCRATCH; then
    log "WARNING: without --delete-scratch all tar balls stay on scratch (needs space for the whole source)"
fi

# Markers left by a job that was killed while packing
find "$STAGING" -type f -name '*.packing' -delete

# The archive folder (and the subfolder of tar ball $1) must exist before an upload
make_dest_dirs() {
    if [ ! -f "$STATE/dest_made" ]; then
        remote_dir "$DEST" || { fail "could not create $DEST in the archive"; return 1; }
        touch "$STATE/dest_made"
    fi
    if [[ $1 == */* ]] && ! remote_dir "$(dirname "$DEST/$1")"; then
        fail "$1: could not create $(dirname "$DEST/$1") in the archive"
        return 1
    fi
}

# A follow-up job that continues after this one (afterany), for the time limit
FOLLOWUP=""
submit_followup() {
    local account partition timelimit qos stdout
    account=$(sed -n 's/.* Account=\([^ ]*\).*/\1/p' <<<"$JOB_INFO")
    partition=$(sed -n 's/.* Partition=\([^ ]*\).*/\1/p' <<<"$JOB_INFO")
    timelimit=$(sed -n 's/.* TimeLimit=\([^ ]*\).*/\1/p' <<<"$JOB_INFO")
    qos=$(sed -n 's/.* QOS=\([^ ]*\).*/\1/p' <<<"$JOB_INFO")
    stdout=$(sed -n 's/^ *StdOut=\(.*\)$/\1/p' <<<"$JOB_INFO")
    FOLLOWUP=$(sbatch --parsable --dependency=afterany:"$SLURM_JOB_ID" \
            --account="$account" --partition="$partition" --qos="$qos" --time="$timelimit" \
            --output="$(dirname "$stdout")/archive_%j.log" \
            "$TOOL/archive.sh" "${ORIG_ARGS[@]}" 2>&1)
}
cancel_followup() {
    if [ -n "$FOLLOWUP" ]; then
        scancel "$FOLLOWUP" && log "Follow-up job $FOLLOWUP cancelled"
        FOLLOWUP=""
    fi
}

DONE_AT_START=$(count_done)
STOPPED_FOR_TIME=false
START=$SECONDS
PACKED_NOW=()

# Tar balls an earlier job packed but did not finish uploading go first. They
# fill the scratch window, so the loop below would wait for room forever if it
# only reached them after the window check.
for n in "${TARS[@]}"; do
    f="$n${EXT_OF[$n]}"
    [ -f "$STATE/done/$n" ] && continue
    [ -f "$STATE/packed/$n" ] && [ -f "$STAGING/$f" ] || continue
    make_dest_dirs "$n" || break
    log "$f: already packed, resuming upload"
    process_tar "$n" "${EXT_OF[$n]}" "${KEEP_OF[$n]}" > "$STATE/logs/$n.log" 2>&1 &
done

for n in "${TARS[@]}"; do
    ext=${EXT_OF[$n]}
    f="$n$ext"
    [ -f "$STATE/done/$n" ] && continue
    [ -f "$STATE/FAILED" ] && break
    # Uploading since the loop above
    [ -f "$STATE/packed/$n" ] && [ -f "$STAGING/$f" ] && continue

    # Wait for a free packer and for room on scratch. Stop waiting at the
    # deadline, so the check below submits the follow-up job even while the
    # uploads wait for tape and the scratch window stays full.
    while [ ! -f "$STATE/FAILED" ]; do
        [ -n "$DEADLINE" ] && [ "$(date +%s)" -ge "$DEADLINE" ] && break
        busy=$(packing_count)
        if [ "$busy" -lt "$PACKERS" ] && { ! $DELETE_SCRATCH || [ $(( $(staged_count) + busy )) -lt "$WINDOW" ]; }; then
            break
        fi
        sleep 10
    done
    [ -f "$STATE/FAILED" ] && break

    if [ -n "$DEADLINE" ] && [ "$(date +%s)" -ge "$DEADLINE" ]; then
        log "Less than ${MARGIN_HOURS}h left in this job, no new tar balls"
        STOPPED_FOR_TIME=true
        # Submit the follow-up job now: if slow uploads outlast the time limit,
        # Slurm stops this job before it gets to the end
        if $RESUBMIT && [ -n "${SLURM_JOB_ID:-}" ] && [ "$(count_done)" -gt "$DONE_AT_START" ]; then
            if submit_followup; then
                log "Follow-up job $FOLLOWUP submitted; it starts when this job ends"
            else
                log "Could not submit the follow-up job yet: $FOLLOWUP"
                FOLLOWUP=""
            fi
        fi
        break
    fi

    make_dest_dirs "$n" || break

    PACKED_NOW+=("$n")
    if [ "$PACKERS" -eq 1 ]; then
        pack_tar "$n" "$ext" || break
        process_tar "$n" "$ext" "${KEEP_OF[$n]}" > "$STATE/logs/$n.log" 2>&1 &
    else
        touch "$STAGING/$n.packing"
        pack_and_upload "$n" "$ext" &
    fi
done

log "Waiting for running packers and uploads to finish ..."
wait

NDONE=$(count_done)
ELAPSED=$((SECONDS - START))
RAW_BYTES=0
PACKED_BYTES=0
for n in "${PACKED_NOW[@]}"; do
    [ -f "$STATE/logs/$n.bytes" ] && read -r raw size < "$STATE/logs/$n.bytes" || continue
    RAW_BYTES=$((RAW_BYTES + raw))
    PACKED_BYTES=$((PACKED_BYTES + size))
done
echo ""
echo "========================================"
log "$NDONE of $TOTAL tar balls uploaded and verified, run time $((ELAPSED / 3600))h $((ELAPSED % 3600 / 60))m"
if [ $RAW_BYTES -gt 0 ] && [ $ELAPSED -gt 0 ]; then
    log "Packed $(awk -v r="$RAW_BYTES" -v s="$PACKED_BYTES" 'BEGIN {printf "%.1f GB into %.1f GB (%.1fx)", r / 1e9, s / 1e9, r / s}') in this run, $((RAW_BYTES / ELAPSED / 1000000)) MB/s end to end"
fi
if [ -f "$STATE/FAILED" ]; then
    cat "$STATE/FAILED"
    cancel_followup
    log "Archive INCOMPLETE. Fix the problem and resubmit the same command to resume."
    exit 1
fi
if [ "$NDONE" -ne "$TOTAL" ]; then
    if [ -n "$FOLLOWUP" ]; then
        log "$((TOTAL - NDONE)) tar balls left, continuing in job $FOLLOWUP"
        exit 0
    fi
    if $STOPPED_FOR_TIME && $RESUBMIT && [ "$NDONE" -gt "$DONE_AT_START" ]; then
        submit_followup || die "Could not resubmit: $FOLLOWUP. Resubmit the same command to resume."
        log "$((TOTAL - NDONE)) tar balls left, continuing in job $FOLLOWUP"
        exit 0
    fi
    log "Archive INCOMPLETE. Resubmit the same command to resume."
    exit 1
fi
# Everything got done after all: the follow-up job is not needed
cancel_followup

# =============================================================================
# Index and metadata: INDEX.txt maps every file to its tar ball
# =============================================================================

log "Writing INDEX.txt and ${NAME}_meta.tar ..."
{
    echo "${ARCHIVED_AS:-$SOURCE}"
    echo "archived to: $DEST"
    echo "date: $(date)"
    echo "---"
    for n in "${TARS[@]}"; do
        awk -v t="$n${EXT_OF[$n]}" '{print $0 " -> " t}' "$STATE/idx/$n.idx"
    done
} > "$STATE/INDEX.txt"
tar -C "$STATE" -cf "$STAGING/${NAME}_meta.tar" config plan.log plan idx manifest md5 compare logs INDEX.txt \
    || die "Could not create ${NAME}_meta.tar"

for f in "$STATE/INDEX.txt" "$STAGING/${NAME}_meta.tar"; do
    upload_file "$f" "$DEST" > "$STATE/logs/$(basename "$f").log" 2>&1 \
        || die "Upload of $f failed, see $STATE/logs/$(basename "$f").log"
    md5sum "$f" | cut -d' ' -f1 > "$STATE/md5/$(basename "$f").ok"
done
rm -f "$STAGING/${NAME}_meta.tar"

echo ""
echo "========================================"
log "Archive complete: $DEST"
echo "  INDEX.txt (which file is in which tar ball): $DEST/INDEX.txt"
echo "  Local copy of plan, logs and checksums:      $STATE"

if $MD5 && $COMPARE; then
    touch "$STATE/ALL_OK"
    cat > "$STATE/delete_source.sh" <<EOF
#!/bin/bash
# Delete the archived source files of $NAME.
# Dry run by default; add --yes to delete. Refuses until every tar ball is on tape
# and the md5 of every tape copy matches the one taken when it was packed.
exec /usr/bin/python3 -I "$STATE/delete_source.py" "$STATE" "\$@"
EOF
    chmod +x "$STATE/delete_source.sh"
    echo ""
    echo "All tar balls passed packing, md5 and compare checks."
    echo "To remove the source once the HSM has written the tar balls to tape:"
    echo "  $STATE/delete_source.sh          # dry run"
    echo "  $STATE/delete_source.sh --yes    # delete"
else
    echo ""
    echo "delete_source.sh was not written: it needs a run with --md5 and --compare."
fi
echo "========================================"
