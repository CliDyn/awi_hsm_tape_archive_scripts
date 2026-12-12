# AWI HSM Tape Archive Scripts

Scripts to archive data from Albedo to the AWI tape archive (HSM, Versity ScoutAM on `hsm.dmawi.de`) and get it back. Ported from [dkrz_levante_tape_archive_scripts](https://github.com/CliDyn/dkrz_levante_tape_archive_scripts); the packing, planning and checks are the same, the transfer goes through rsync over ssh instead of `atlas`.

## Before the first run

The HSM only accepts ssh key logins for remote commands, and its login shell (`samsh.sh`) does not run `ssh-copy-id`. Put your Albedo key there once with sftp, which asks for your AWI password:

```bash
sftp hsm.dmawi.de
sftp> mkdir .ssh
sftp> chmod 700 .ssh
sftp> put /albedo/home/<user>/.ssh/id_ed25519.pub .ssh/authorized_keys
sftp> chmod 600 .ssh/authorized_keys
```

If `.ssh/authorized_keys` already exists there, `get` it, append your key and `put` it back instead. Then this must print a host name without asking for a password:

```bash
ssh -o BatchMode=yes hsm.dmawi.de hostname
```

You also need an HSM project (apply in eResources). Check its quota with `ssh hsm.dmawi.de saminfo.sh -q`.

## Scripts

### `archive.sh`
Archives one directory:
- Plans the tar balls: ~90 GB tar balls in directory order (`plan_generic.py`), or per variable for AWI-ESM3 experiments (`--mode awiesm3`, see below)
- Packs tar balls on scratch and checks the `tar` exit code
- Optionally compresses each tar ball with zstd (`--zstd`, writes `.tar.zst`); `--mode awiesm3` decides per tar ball
- Uploads each tar ball with `rsync -t` while the next one is packed. rsync checks every transfer with a whole-file checksum, and the size in the archive is compared afterwards
- Only uploads while less than `--cache-tb` (default 6 TB) in the archive folder are still waiting to be written to tape, because the project's online cache is 10 TB and the HSM only frees space that is on tape
- Releases what is already on tape from the project's online cache when it is `--release-at` (default 80%) full, as `hsm-release.sh` does at 90%, so no separate `hsm-release.sh` session is needed
- Optionally records the `md5sum` of each tar ball (`--md5`); `delete_source.py` compares it with the md5 of every tape copy
- Optionally compares each tar ball against the source files with `tar --compare` (`--compare`)
- Optionally removes each tar ball from scratch once its checks passed (`--delete-scratch`), so scratch only holds a few tar balls at a time
- Uploads `INDEX.txt` (which file is in which tar ball) and `<name>_meta.tar` (plan, logs, checksums)
- Never modifies the source

New files and folders in the archive take the group of the project folder, which has the setgid bit, so no `chgrp` is needed.

The first real run copies the scripts to `<state>/tool/` (with the git commit in `tool/VERSION`). Follow-up jobs run that copy, and starting the same command from the repository again hands over to it, so changes to the repository never reach an archive in progress; `--update-tool` replaces the copy. Each job copies its Slurm log to `<state>/archive_<job>.log` when it ends. A job runs for at most 12 hours. When fewer than `--margin-hours` (default 2) are left, it starts no new tar ball, submits a follow-up job that starts when this one ends, and waits for the running uploads; the follow-up is cancelled again if the job finishes everything or fails. Resubmitting the same command by hand also resumes after a failure; finished tar balls are skipped, and a tar ball that is already in the archive is not sent again. When the run used `--md5` and `--compare` and every tar ball passed all checks, it writes `delete_source.sh` to the state directory. Deleting the source is left to you.

### `--mode awiesm3` (`plan_awiesm3.py`)
For an AWI-ESM3 experiment folder, so that single variables can be retrieved, e.g. to cmorize them again, without the whole experiment:
- **Output** (`outdata/oifs`, `outdata/fesom`, `outdata/lpj_guess`): one variable per tar ball. If all years of a variable fit below `--max-gb` (default 100 GB on tape), they go into one tar ball; otherwise the years are split into chunks of 1, 2, 5, 10, 20, 25, 50 or 100 years, aligned to the calendar. Variables smaller than `--min-gb` (default 10 GB) are bundled per component and output stream (e.g. `oifs/atmos_mon_bundle_1850-1999.tar`); streams that add up to less than `--min-gb` are bundled together per component (`oifs/mixed_bundle_...`). OpenIFS WAM output (`swh.wam_3h.1850.nc`) is treated like the other OpenIFS streams (`oifs/wam_3h_swh_...`), FESOM iceberg tracks (`buoys_track.nc_<dates>`) as one variable.
- **Restarts**: one tar ball per restart date with all components (`restart/restart_18511231.tar.zst`). Dates whose restarts are smaller than `--min-gb` share a tar ball (`restart/restart_31591231-31641231.tar.zst`). By default only the restarts that end a multiple of 10 years (e.g. 3199) and the last one are archived; `--restart-every N` changes the 10, `--restart-every 1` keeps all and `--restart-every last` only the last one (enough for a spinup). The others stay in the source. If the archived restarts are smaller than `--min-gb` altogether, they go into the logs tar ball (`restart/restart_22291231_logs_config.tar.zst`). A component's small variables that stay below `--min-gb` even when bundled join another bundle of the same component. Both FESOM restart names are recognised (`fesom.1850.oce.restart` and `fesom.1851-01-01.oce.restart`), and iceberg restarts go with their date. Restart files without a date go into `restart/restart_common.tar`, or into `logs_config` if they are small.
- **Logs and config**: `log/`, `config/`, `scripts/`, `bin/`, `.venv*` and the rest of the folder go into `logs_config.tar.zst`. From `run_*/work` only small logs that exist nowhere else are taken (`debug.root.03`+, `*.log`, `*.clock`, ...); the rest of `work/` holds copies of output, restarts and of the logs in `log/`.
- **Not archived**: `input/`, `run_*/input`, `run_*/bin`, `outdata/fesom/regridded`, `outdata/fesom_damaged_links`, links named `outdata/*/*.damaged`.
- **Rerun years**: a year that was run again keeps each version with the run dates appended (`x_2044-2044.nc_20420101-20431231`), and a link with the plain name points to the version in use. That version goes with its variable; versions no link points to go into `<component>/superseded_<years>.tar`.
- Files whose names match none of the known patterns are packed by folder into `other/` and listed in the dry run.
- Compression is measured on a sample of each variable; a tar ball is compressed only if zstd shrinks it by 1.2x or more. Model output in netCDF without internal compression usually does not compress, LPJ-GUESS text output and restarts do.
- The planner stops if a tar ball would be larger than 450 GB on tape; the HSM asks for files of at most 500 GB.

The years are read from the file names (`<stream>_<var>_YYYY-YYYY.nc`, `<var>.fesom[.gr].YYYY.nc`, `lpj_guess/YYYYMMDD-YYYYMMDD/`), so any start year and run length works. Run `--dry-run` first: it lists every tar ball with its estimated size on tape, what is left out, files that matched no pattern, and files you cannot read (packing would fail on those; their owner has to make them readable).

#### Part of a run that is still going (`--years Y0-Y1`)
Only output, restarts, run folders and the logs, configs and scripts with run dates in their names (`..._18500101-18511231...`) of those years are packed. Restarts from before the first output year (e.g. `lpjg_state_1850`) count as the initial state and go with the part that holds that year. Files without a year (`bin/`, `src/`, `.venv*`, the experiment log, job logs named by Slurm id, restart grids) go into `logs_config_undated.tar`, `restart/restart_common.tar` and `other/` as a snapshot. These tar balls are marked `keep` in `plan/tars.tsv`. The running model may change their files while they are packed, which is tolerated, and `delete_source.sh` never deletes them.

Each part gets its own name (`<experiment>_1850-2049`), and so its own state and staging folders. Give it its own archive folder too, e.g. `/hs/D-P/projects/<project>/<experiment>/1850-2049`: `archive.sh` refuses a folder that already holds an `INDEX.txt`.

### `delete_source.py`
Called through the `delete_source.sh` that `archive.sh` writes. Dry run by default. It refuses to delete until the HSM reports every tar ball, `INDEX.txt` and the `_meta.tar` as archived (`archdone`) with at least `--min-copies` (default 2) tape copies, and the md5 the HSM took of every copy matches the md5 taken on Albedo. Writing to tape can take hours after the upload. It only removes files whose type, size and mtime still match what was packed. Files that were never packed are listed and kept, and so are the files of `keep` tar balls from a `--years` archive and restarts left out with `--restart-every`. Afterwards it removes every folder under the source that is empty, including folders that were empty from the start (those are not in the archive), and then the source folder itself if nothing is left in it. Deleted files are listed in `deleted_<date>.log` in the state directory. File checks and deletions run in parallel (`--jobs N`, default 32).

### `retrieve.sh`
Gets files back from an archive folder written by `archive.sh`:
- Reads `INDEX.txt` and selects files (`--match REGEX` on the original path, default all)
- Asks the HSM to stage only the tar balls that hold them (`saminfo.sh -Cstage`), at most `--stage-tb` (default 8 TB) ahead, and downloads each one with rsync once it is online
- Checks the md5 against every tape copy
- Unpacks below `--to DIR` as `<source folder name>/...`, or to the original paths with `--restore`
- Never overwrites existing files, and removes each downloaded tar ball once unpacked

Resubmitting the same command resumes; unpacked tar balls are skipped.

### `hsm.py`
The connection to the HSM, used by the other scripts. It lists archive folders (`samcli file ls -r -j`), runs short remote commands and reads their exit code, and limits the connections (see Notes). Useful on its own:

```bash
python3 hsm.py ls -r /hs/D-P/projects/<project>/<experiment>   # size, archdone, online, copies, md5 per file
python3 hsm.py pending /hs/D-P/projects/<project>/<experiment>  # bytes not yet on tape
```

## Quick Start

```bash
# 1. ssh key login must work (see above)
ssh -o BatchMode=yes hsm.dmawi.de hostname

# 2. Preview the plan
./archive.sh --mode awiesm3 --dry-run /albedo/work/projects/<project>/<user>/runtime/<version>/<experiment> \
    /hs/D-P/projects/<hsm project>/<experiment>

# 3. Archive (the state directory must exist for the Slurm log)
ST=/albedo/work/user/$USER/archive_state/<experiment>
mkdir -p $ST
sbatch -o $ST/archive_%j.log archive.sh --mode awiesm3 --md5 --compare --delete-scratch \
    /albedo/work/projects/<project>/<user>/runtime/<version>/<experiment> \
    /hs/D-P/projects/<hsm project>/<experiment>

# 4. Later, once the HSM has written the tar balls to tape
$ST/delete_source.sh        # dry run
$ST/delete_source.sh --yes  # delete

# 5. Get files back
./retrieve.sh --dry-run --match '/restart/' /hs/D-P/projects/<hsm project>/<experiment>
sbatch retrieve.sh --match '/restart/' --to /albedo/work/user/$USER/restored \
    /hs/D-P/projects/<hsm project>/<experiment>

# With --mode awiesm3, one variable for some years only stages the tar balls holding it
./retrieve.sh --dry-run --match 'outdata/oifs/atmos_day_ml_pfull_31[0-4]' /hs/D-P/projects/<hsm project>/<experiment>
```

Change `#SBATCH --account` in both scripts to the account that should be charged. The default QOS on Albedo allows 30 minutes, so the scripts ask for `--qos=12h`. Without `-o`, the Slurm log is written to the directory you submit from.

## Options

### `archive.sh`

| Option | Description |
|--------|-------------|
| `--mode MODE` | `generic` (default) or `awiesm3` (per-variable tar balls) |
| `--md5` | Record the md5 of each tar ball; `delete_source.py` compares it with every tape copy |
| `--compare` | Compare each tar ball against the source files (`tar --compare`) |
| `--delete-scratch` | Remove each tar ball from scratch once all enabled checks passed (needs `--md5`) |
| `--zstd` | generic: compress tar balls with zstd, using all CPUs of the job (awiesm3 decides per tar ball) |
| `--zstd-level N` | zstd level, default 3 (implies `--zstd`) |
| `--window N` | Max tar balls on scratch, being packed or waiting for upload; default 3 with one packer, 2×packers+1 with more |
| `--packers N` | Pack N tar balls at the same time; default 2 in awiesm3, 1 in generic. zstd threads are split between the packers |
| `--target-gb N` / `--max-gb N` | generic: tar ball size before compression, default 90 / 100 GB |
| `--min-gb N` / `--max-gb N` | awiesm3: tar ball size on tape, default 10 / 100 GB. 100 GB because writing into `/hs` runs at about 10 MB/s per stream, so one tar ball uploads in about 3 hours and an upload cut off by the 12 h job limit costs little |
| `--years Y0-Y1` | awiesm3: only these model years, for a run that is still going (see above) |
| `--restart-every N` | awiesm3: only archive restarts that end a multiple of N years, and the last one (default 10; `1` all, `last` only the last one) |
| `--cache-tb N` | Upload only while less than N TB in the archive folder wait for tape, default 6; 0 turns the check off |
| `--release-at P` | Release what is on tape from the project's online cache at P% of its quota, default 80; 0 turns it off |
| `--staging DIR` | Tar balls, default `/albedo/scratch/user/<user>/archive_staging/<name>` |
| `--state DIR` | Plan, logs, checksums, `delete_source.sh`, default `/albedo/work/user/<user>/archive_state/<name>` |
| `--margin-hours N` | Start no new tar ball when fewer than N hours of the job are left, default 2 |
| `--no-resubmit` | Do not submit a follow-up job when the time limit stops this one |
| `--update-tool` | Replace the copy of the scripts in `<state>/tool` with the version you start |
| `--moved-from OLD` | Resume an archive whose source was copied (`cp -a`) from OLD to SOURCE and deleted there. The plan and manifests are pointed at SOURCE once, the tar balls keep storing the files under OLD like the ones already archived (INDEX.txt and `retrieve.sh` stay consistent), and the compare accepts tar balls packed before the move whose files differ only in owner and group |
| `-n, --dry-run` | Only create and show the packing plan |

### `retrieve.sh`

| Option | Description |
|--------|-------------|
| `--match REGEX` | Only files whose original path matches (Python regex, repeatable) |
| `--to DIR` | Unpack below DIR, default `/albedo/scratch/user/<user>/retrieve/<name>` |
| `--restore` | Unpack to the original paths instead |
| `--staging DIR` | Downloaded tar balls, default `/albedo/scratch/user/<user>/retrieve_staging/<name>` |
| `--window N` | Tar balls downloaded ahead of unpacking, default 2 |
| `--stage-tb N` | Stage at most N TB from tape ahead of unpacking, default 8 |
| `--keep-tars` | Keep the downloaded tar balls |
| `-n, --dry-run` | Only show which files and tar balls would be fetched |

## Notes

- **Connections**: the HSM documentation says 2 connections per user; HSM support (December 2026) is not sure this still holds for ScoutAM and allows up to 5 as long as it runs stably, so the default is 5. Writing into `/hs` ran at about 10 MB/s per stream, and the total grew with the number of streams (1: 6 MB/s, 2: 16, 3: 34, 5: 41 MB/s). Every ssh and rsync connection of these scripts holds one of five lock files in `~/.hsm_slots` below `/albedo/work/user/<user>` (`HSM_SLOT_DIR`), shared by all your jobs, so several archive and retrieve jobs together stay within the limit. The locks are fcntl locks, because `flock` locks on Albedo's GPFS only hold within one node. `HSM_CONN` changes the number.
- **Restricted shell**: remote commands run in `samsh.sh` with only `/local/bin` on the path (`samcli`, `rsync`, `ls`, `mkdir`, `rm`, ...), must not start with `/` and should stay below 10 words. The shell always exits 0, so `hsm.py` appends `echo HSM_RC=$?` and reads the exit code from the output. Archive paths go through `eval` there, so they may only contain `A-Z a-z 0-9 . _ + - /`.
- **Files and quota**: the HSM asks for files of at most 500 GB (10-300 GB tar balls are fine) and counts files against the project's file quota, which is why small files are packed. The space quota counts each file once, not once per tape copy. Overwriting a file in the archive writes new tape copies, which is why rsync runs with `-t` and never with `-c`.
- **Tape state**: `ssh hsm.dmawi.de samcli file ls -l <path>` shows a five-character status (`a` archived, `o` online, `s` staging, ...), `samcli file ls -E <path>` the tape copies with their md5. Besides the LTO tape copies, ScoutAM may keep a disk copy (media type `POSIX`, archive set `projects.Ext`) stored in 50 GiB sections with an md5 per section; the scripts only count and check the LTO copies.
- **Staging**: reading a file that is offline stages it automatically but holds the connection until the tape is read; `retrieve.sh` therefore asks for staging first and only downloads files that are online. HSM support asks to stage with `saminfo.sh -Cstage -f<path>`, not `samcli file stage`; `saminfo.sh -Cc -f<dir>` counts online, offline and staging files. The HSM documentation asks to stage no more than about 10 TB at a time.
- Documentation: https://spaces.awi.de/x/aAx1HQ (HSM: File Access), https://spaces.awi.de/spaces/HELP/pages/501064177/HSM+User+interface (all `saminfo.sh` options: `ssh hsm.dmawi.de saminfo.sh -h`), support hsm-support@awi.de

## License

GPL-3.0
