#!/bin/bash
#
# prune_local_rinex.sh
#
# Frees local disk by removing old compressed RINEX archives that
# are verified safely stored in S3 -- keeping a recent window on
# local disk.
#
# DRY RUN by default. Deletes nothing unless given --execute.
#
# HOW IT VERIFIES (this is the important part)
#
# Before deleting anything, each candidate archive is downloaded
# back out of S3 to a temporary file and compared byte-for-byte
# (md5) against the local copy. Only on an exact match is the local
# file removed.
#
# This is deliberately the slow, certain approach. The cheap
# alternative -- comparing S3's ETag against a local md5 -- does not
# work here: confirmed directly against this bucket, these uploads
# are multipart (ETag "70f9cfd805...-21"), and a multipart ETag is a
# composite hash, not the object's md5. Comparing sizes alone would
# also be too weak, given that a partially-completed upload over
# this connection is a real, already-observed failure mode.
#
# WHERE IT LOOKS IN S3
#
# The station's upload script (~/stationTools/s3SyncRinex.sh) puts
# each archive in a month folder named from the first 8-digit
# YYYYMMDD in its file name -- the day the data was recorded:
#
#   rinex/station_20261215.tar.gz -> $S3_BASE/rinex/december2026/station_20261215.tar.gz
#
# Older uploads sit flat, at $S3_BASE/rinex/station_20261215.tar.gz.
# So each archive is looked for in its month folder first and, only
# if it is not there at the local size, at the flat key. Whichever
# key holds it at the matching size is the one downloaded and
# compared, and that key is printed. (This script used to look only
# at the flat key, so once the uploads moved into month folders every
# old archive was reported "NOT found in S3" and nothing was ever
# pruned: CACO-05 kept every day since July, 14 GB.) month_folder_for
# below must stay the same rule as the upload script's.
#
# HOW MUCH IT DOWNLOADS PER RUN (--max-verify)
#
# Each archive is about 100 MB and the station is on a cellular link,
# so --execute download-checks at most --max-verify archives per run
# (default 5; 0 means no limit), oldest first. Once that many have
# been downloaded, the remaining candidates are not looked at at all
# this run -- no S3 call, no download -- and are reported as
# "[later]": deferred, not failed. With the nightly cron that is
# about 0.5 GB a night while a backlog clears, and then about one
# file a night, as one more day ages out of the window. Without the
# cap, the first run after the month-folder fix would have pulled
# about 11 GB in one night.
#
# A download counts toward the cap whether or not it then matches:
# the data is spent either way. Size mismatches and archives not in
# S3 cost only a small head-object request and do not count.
#
# ARCHIVES THAT KEEP FAILING
#
# An archive whose download check fails (the copy does not match, or
# the download breaks off) is kept, and it has still used a place
# under the cap. Taken strictly oldest first, it would be first in
# line again the next night, and five of them would use up the whole
# cap every night: nothing newer would ever be pruned, while 0.5 GB
# a night went on re-downloading the same five. A same-size S3 copy
# with different bytes does not fix itself, either: s3SyncRinex.sh
# compares sizes only, so it never re-sends one.
#
# So --execute remembers each archive whose download check failed,
# and how many times in a row, in logs/prune_verify_failed.txt, and
# later runs take those after all the others: fewest failures first,
# then oldest first. A one-off failure, such as a dropped connection,
# is retried as soon as the cap has room, and the ones that keep
# failing take turns with what is left of it. An archive whose check
# passes is pruned and drops off the list. Once an archive has failed
# 3 times in a row it is flagged "[!!]" in the output (and so in
# logs/archive_rinex.log) for a look by hand. Nothing on the list is
# ever deleted without passing the same md5 check.
#
# WHY S3 MUST NOT USE --delete
#
# Once a day is pruned locally, S3 holds the only copy. s3SyncRinex.sh
# therefore deliberately does NOT pass --delete: with it, the next
# sync would see the pruned day missing locally and erase it from S3
# too, destroying the archive one run at a time.
#
# Usage:
#   ./prune_local_rinex.sh                 (dry run, 30-day window)
#   ./prune_local_rinex.sh --keep-days 60  (dry run, 60-day window)
#   ./prune_local_rinex.sh --execute       (actually prune, at most 5 downloads)
#   ./prune_local_rinex.sh --execute --max-verify 20   (at most 20 downloads)
#   ./prune_local_rinex.sh --execute --max-verify 0    (no limit)
#
# A dry run downloads nothing: it reports what is in S3 at the
# matching size and how many an --execute run would check at most.
#
# The window is today's UTC day and the KEEP_DAYS UTC days before it,
# compared with the UTC date in each archive's name -- the same rule
# as compress_rinex.sh (review B22: both used to count local days
# against UTC-named files).

set -uo pipefail

# ---------------------------------------------------------------
# Deployment settings. See archive.conf.template.
#
# Kept out of this script (and out of git) so the bucket name,
# paths, and station code are per-deployment rather than baked into
# shared code.
# ---------------------------------------------------------------
CONF_FILE="${ARCHIVE_CONF:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/archive.conf}"
if [ ! -f "$CONF_FILE" ]; then
    echo "Configuration not found: $CONF_FILE"
    echo ""
    echo "Create it from the template:"
    echo "    cp archive.conf.template archive.conf"
    echo "    nano archive.conf"
    exit 1
fi
# shellcheck disable=SC1090
. "$CONF_FILE"

for _required in S3_BASE STATION_CODE; do
    if [ -z "${!_required:-}" ]; then
        echo "$_required is not set in $CONF_FILE"
        exit 1
    fi
done
AWS_CLI="${AWS_CLI:-/usr/local/bin/aws}"

# This script now lives in maintenance/, so the project root is
# one level up from the script itself.
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RINEX_DIR="$PROJECT_DIR/rinex"
S3_PREFIX="$S3_BASE/rinex"

# Archives whose download check failed, and how many times in a row
# (see ARCHIVES THAT KEEP FAILING above), next to archive_rinex.sh's
# own log; and how many failures in a row get an archive flagged.
FAILED_LIST="$PROJECT_DIR/logs/prune_verify_failed.txt"
REPEAT_WARN=3
AWS="$AWS_CLI"

# Bucket and key prefix for s3api calls:
#   s3://your-bucket/path/to/station/GPS/rinex
#     -> your-bucket, path/to/station/GPS/rinex
S3_BUCKET_NAME="${S3_PREFIX#s3://}"
S3_BUCKET_NAME="${S3_BUCKET_NAME%%/*}"
S3_KEY_PREFIX="${S3_PREFIX#s3://*/}"

KEEP_DAYS=30
EXECUTE=false
MAX_VERIFY=5

while [ $# -gt 0 ]; do
    case "$1" in
        --execute)    EXECUTE=true; shift ;;
        --keep-days)  KEEP_DAYS="${2:-30}"; shift 2 ;;
        --max-verify)
            if [ $# -lt 2 ]; then
                echo "--max-verify needs a number (0 means no limit)"
                exit 1
            fi
            MAX_VERIFY="$2"; shift 2 ;;
        *) echo "Unknown option: $1"; exit 1 ;;
    esac
done

case "$MAX_VERIFY" in
    ''|*[!0-9]*)
        echo "--max-verify must be a whole number (0 means no limit), not '$MAX_VERIFY'"
        exit 1 ;;
esac
MAX_VERIFY=$((10#$MAX_VERIFY))

# The S3 month folder for a YYYYMMDD date, e.g. 20261215 ->
# december2026; fails for a month outside 01-12 (the upload script
# then puts the file at the top level). This is the same rule as
# month_folder_for in ~/stationTools/s3SyncRinex.sh, which decides
# where each archive was uploaded: keep the two the same.
month_folder_for() {
    local datestr="$1"
    local year="${datestr:0:4}"
    local month="${datestr:4:2}"
    local name
    case "$month" in
        01) name="january" ;;   02) name="february" ;;
        03) name="march" ;;     04) name="april" ;;
        05) name="may" ;;       06) name="june" ;;
        07) name="july" ;;      08) name="august" ;;
        09) name="september" ;; 10) name="october" ;;
        11) name="november" ;;  12) name="december" ;;
        *) return 1 ;;
    esac
    echo "${name}${year}"
}

# Size in bytes of s3://$S3_BUCKET_NAME/<key>; prints nothing when
# the object is not there or S3 could not be asked (either way the
# archive is kept).
s3_size() {
    local size
    size=$("$AWS" s3api head-object --bucket "$S3_BUCKET_NAME" --key "$1" \
        --query 'ContentLength' --output text 2>/dev/null)
    case "$size" in
        ''|None|*[!0-9]*) ;;
        *) echo "$size" ;;
    esac
}

_BAR="================================================================"
pruned=0
kept=0
failed=0
not_in_s3=0
deferred=0
verify_count=0
repeat_failed=0
freed_bytes=0

echo "$_BAR"
echo "  Prune local RINEX archives already stored in S3"
echo "$_BAR"
echo ""
echo "  Local:  $RINEX_DIR"
echo "  Remote: $S3_PREFIX/<month><year>/ (older uploads: $S3_PREFIX/)"
echo "  Keeping the most recent $KEEP_DAYS day(s) on local disk."
if [ "$MAX_VERIFY" -gt 0 ]; then
    echo "  Download-checking at most $MAX_VERIFY archive(s) per --execute run (--max-verify)."
else
    echo "  No limit on download checks per --execute run (--max-verify 0)."
fi
if ! $EXECUTE; then
    echo ""
    echo "  DRY RUN -- nothing will be deleted."
fi
echo ""

if [ ! -d "$RINEX_DIR" ]; then
    echo "  No rinex/ directory -- nothing to do."
    exit 0
fi

# YYYYMMDD of the oldest UTC day kept: today (UTC) minus KEEP_DAYS.
cutoff_day=$(date -u -d "$KEEP_DAYS days ago" +%Y%m%d)

# ----------------------------------------------------------------
# SAFETY GUARD -- do not remove.
#
# Pruning locally is only safe while the sync script leaves S3
# alone. If s3SyncRinex.sh is ever given --delete, the next sync
# sees each pruned day missing locally and erases it from S3 too --
# destroying the only remaining copy, quietly, one run at a time.
#
# This is a real risk rather than a theoretical one: --delete is a
# reasonable-looking thing for someone to add to a sync script, and
# under cron nobody is watching when it happens. So this is enforced
# here in code rather than left to a comment.
#
# The check deliberately ignores comments -- s3SyncRinex.sh
# discusses --delete at length in its own header explaining why it
# must not be used, and that must not trip the guard.
# ----------------------------------------------------------------
SYNC_SCRIPT="${SYNC_SCRIPT:-$HOME/stationTools/s3SyncRinex.sh}"

if [ -f "$SYNC_SCRIPT" ]; then
    if grep -v '^[[:space:]]*#' "$SYNC_SCRIPT" 2>/dev/null \
        | grep -E 'aws[[:space:]]+s3[[:space:]]+sync' \
        | grep -q -- '--delete'; then
        echo "  REFUSING TO RUN."
        echo ""
        echo "  $SYNC_SCRIPT passes --delete to 'aws s3 sync'."
        echo ""
        echo "  That combination destroys data: this script removes old"
        echo "  archives from local disk once they are safely in S3, and"
        echo "  --delete then removes anything from S3 that is no longer"
        echo "  present locally. Together they erase the archive one sync"
        echo "  at a time, with no copy left anywhere."
        echo ""
        echo "  Remove --delete from the sync command, then re-run this."
        exit 1
    fi
else
    echo "  [!!] Sync script not found at $SYNC_SCRIPT"
    echo "       Cannot confirm it is safe to prune (this script needs to"
    echo "       verify the sync does not use --delete). Set SYNC_SCRIPT"
    echo "       to the correct path, e.g.:"
    echo "         SYNC_SCRIPT=/path/to/s3SyncRinex.sh $0 $*"
    exit 1
fi

TMPDIR_VERIFY=$(mktemp -d)
# Run by the EXIT trap (newer shellcheck misses that once the script
# ends with an explicit exit).
# shellcheck disable=SC2329
cleanup() { rm -rf "$TMPDIR_VERIFY"; }
trap cleanup EXIT

# The failure list from earlier runs, one "<failures in a row> <name>"
# per line. A missing or unreadable list just means no archive is
# held back; it never lets anything be deleted unchecked.
declare -A failures=()
if [ -f "$FAILED_LIST" ]; then
    while read -r _runs _name; do
        case "$_runs" in ''|*[!0-9]*) continue ;; esac
        [ -n "$_name" ] && failures[$_name]=$((10#$_runs))
    done < "$FAILED_LIST"
fi

# Called when an archive's download check fails: one more failure in
# a row for it, flagged for a look by hand once it reaches REPEAT_WARN.
note_failure() {
    local runs=$(( ${failures[$1]:-0} + 1 ))
    failures[$1]=$runs
    if [ "$runs" -ge "$REPEAT_WARN" ]; then
        echo "  [!!] $1 has now failed its download check $runs times in a row"
        echo "       (one check per run). It stays on local disk; check it by hand."
        echo "       s3SyncRinex.sh compares sizes only, so it never re-sends an"
        echo "       S3 copy of the right size with different bytes."
        repeat_failed=$((repeat_failed + 1))
    fi
}

# First pass: sort the archives into those kept by the window rules
# and the candidates old enough to prune.
candidates=()
shopt -s nullglob
for archive in "$RINEX_DIR"/*.tar.gz; do
    base=$(basename "$archive")

    # Only consider files old enough to fall outside the retention
    # window. Files with no parseable date (one-off recordings) are
    # deliberately never pruned automatically.
    datestr=$(echo "$base" | grep -oE '[0-9]{8}' | head -1)
    if [ -z "$datestr" ]; then
        echo "  [keep] $base -- no date in filename, not pruned automatically"
        kept=$((kept + 1))
        continue
    fi

    if [ "$((10#$datestr))" -ge "$((10#$cutoff_day))" ]; then
        echo "  [keep] $base -- within the most recent $KEEP_DAYS day(s)"
        kept=$((kept + 1))
        continue
    fi

    # Sort rank: its download-check failures in a row (0 for most).
    printf -v rank '%05d' "${failures[$base]:-0}"
    candidates+=("$rank $datestr $base")
done
shopt -u nullglob

# Oldest first, by the date in the name, so that with the
# --max-verify cap the backlog clears from its oldest end and the
# deferred archives are always the newest of the candidates --
# except that archives whose download check failed on earlier runs
# go after all the others, fewest failures first, so that they
# cannot hold the cap night after night (ARCHIVES THAT KEEP FAILING).
if [ "${#candidates[@]}" -gt 0 ]; then
    mapfile -t candidates < <(printf '%s\n' "${candidates[@]}" | LC_ALL=C sort)
fi

# Second pass: check each candidate against S3 and (with --execute)
# verify and prune it.
for entry in "${candidates[@]}"; do
    entry="${entry#* }"            # drop the sort rank
    datestr="${entry%% *}"
    base="${entry#* }"
    archive="$RINEX_DIR/$base"

    case "${failures[$base]:-0}" in
        0) note="" ;;
        1) note=" (its last download check failed)" ;;
        *) note=" (its last ${failures[$base]} download checks failed)" ;;
    esac

    # The download cap. Once MAX_VERIFY archives have been downloaded
    # this run, the rest are left alone entirely -- no head-object,
    # no download -- for the next run. Deferred is not a failure.
    if $EXECUTE && [ "$MAX_VERIFY" -gt 0 ] && [ "$verify_count" -ge "$MAX_VERIFY" ]; then
        echo "  [later] $base -- verification cap reached ($MAX_VERIFY this run); a later run checks it$note"
        deferred=$((deferred + 1))
        continue
    fi

    local_size=$(stat -c%s "$archive" 2>/dev/null || echo 0)

    # Where the upload put it: the month folder first, then the old
    # flat key (uploads from before the month folders).
    keys=()
    if folder=$(month_folder_for "$datestr"); then
        keys+=("$S3_KEY_PREFIX/$folder/$base")
    fi
    keys+=("$S3_KEY_PREFIX/$base")

    # Cheap pre-check: is it in S3 at all, at the right size? Skips
    # a pointless multi-hundred-MB download when it obviously isn't.
    s3_key=""
    looked=""
    mismatches=""
    for key in "${keys[@]}"; do
        looked="${looked:+$looked or }${key#"$S3_KEY_PREFIX/"}"
        remote_size=$(s3_size "$key")
        [ -n "$remote_size" ] || continue
        if [ "$remote_size" = "$local_size" ]; then
            s3_key="$key"
            break
        fi
        mismatches="${mismatches:+$mismatches, }S3 $remote_size at ${key#"$S3_KEY_PREFIX/"}"
    done

    if [ -z "$s3_key" ] && [ -z "$mismatches" ]; then
        echo "  [KEEP] $base -- NOT found in S3 (looked for $looked). Not pruned."
        not_in_s3=$((not_in_s3 + 1))
        continue
    fi

    if [ -z "$s3_key" ]; then
        echo "  [KEEP] $base -- size mismatch (local $local_size, $mismatches). Not pruned."
        failed=$((failed + 1))
        continue
    fi

    s3_uri="s3://$S3_BUCKET_NAME/$s3_key"

    if ! $EXECUTE; then
        echo "  [would prune] $base ($(numfmt --to=iec-i --suffix=B "$local_size" 2>/dev/null || echo "$local_size")) -- present in S3 at matching size ($s3_uri); would be checksum-verified before deletion$note"
        freed_bytes=$((freed_bytes + local_size))
        pruned=$((pruned + 1))
        continue
    fi

    # Full verification: pull it back and compare byte-for-byte.
    # Counted against the cap before the download starts: a failed
    # or mismatched download has used the data just the same.
    printf "  [verifying] %s against %s ... " "$base" "$s3_uri"
    verify_count=$((verify_count + 1))
    verify_path="$TMPDIR_VERIFY/$base"

    if ! "$AWS" s3 cp "$s3_uri" "$verify_path" --quiet 2>/dev/null; then
        echo "FAILED to download from S3 -- not pruned"
        rm -f "$verify_path"
        failed=$((failed + 1))
        note_failure "$base"
        continue
    fi

    local_md5=$(md5sum "$archive" | awk '{print $1}')
    remote_md5=$(md5sum "$verify_path" | awk '{print $1}')
    rm -f "$verify_path"

    if [ "$local_md5" != "$remote_md5" ]; then
        echo "CHECKSUM MISMATCH -- not pruned"
        echo "        local:  $local_md5"
        echo "        S3:     $remote_md5"
        failed=$((failed + 1))
        note_failure "$base"
        continue
    fi

    rm -f "$archive"
    failures[$base]=0
    freed_bytes=$((freed_bytes + local_size))
    pruned=$((pruned + 1))
    echo "verified ($local_md5) -- pruned locally"
done

# Save the failure list for the next run: the archives still here
# whose last download check failed. Pruned ones drop off it.
if $EXECUTE; then
    if mkdir -p "$(dirname "$FAILED_LIST")" 2>/dev/null && {
            for entry in "${candidates[@]}"; do
                base="${entry#* }"; base="${base#* }"    # drop the rank and the date
                if [ "${failures[$base]:-0}" -gt 0 ] && [ -e "$RINEX_DIR/$base" ]; then
                    echo "${failures[$base]} $base"
                fi
            done
        } 2>/dev/null > "$FAILED_LIST.tmp" && mv -f "$FAILED_LIST.tmp" "$FAILED_LIST"; then
        :
    else
        echo ""
        echo "  [!!] Could not save $FAILED_LIST: archives whose check failed"
        echo "       this run will not be moved behind the others next run."
    fi
fi

echo ""
echo "$_BAR"
echo "  Summary"
echo "$_BAR"

human_freed=$(numfmt --to=iec-i --suffix=B "$freed_bytes" 2>/dev/null || echo "$freed_bytes bytes")

if $EXECUTE; then
    echo "  Pruned locally: $pruned"
    echo "  Kept:           $kept"
    if [ "$not_in_s3" -gt 0 ]; then
        echo "  NOT pruned (not found in S3): $not_in_s3"
    fi
    if [ "$failed" -gt 0 ]; then
        echo "  NOT pruned (verification failed): $failed"
    fi
    if [ "$deferred" -gt 0 ]; then
        echo "  Deferred to a later run (cap of $MAX_VERIFY downloads reached): $deferred"
    fi
    if [ "$repeat_failed" -gt 0 ]; then
        echo "  Failed their download check $REPEAT_WARN or more times in a row: $repeat_failed"
        echo "    (see the [!!] lines above: these need a look by hand)"
    fi
    echo "  Local space freed: $human_freed"
else
    echo "  Would prune: $pruned"
    echo "  Would keep:  $kept"
    if [ "$not_in_s3" -gt 0 ]; then
        echo "  Would NOT prune (not found in S3): $not_in_s3"
    fi
    if [ "$failed" -gt 0 ]; then
        echo "  Would NOT prune (not safely in S3): $failed"
    fi
    echo "  Local space that would be freed: $human_freed"
    echo ""
    echo "  Note: --execute additionally downloads each file back from"
    echo "  S3 and compares checksums before deleting it. That is slow"
    echo "  over this connection -- expect several minutes per file."
    if [ "$MAX_VERIFY" -gt 0 ] && [ "$pruned" -gt "$MAX_VERIFY" ]; then
        would_check=$MAX_VERIFY
    else
        would_check=$pruned
    fi
    if [ "$MAX_VERIFY" -gt 0 ]; then
        cap_note="--max-verify $MAX_VERIFY"
    else
        cap_note="--max-verify 0: no limit"
    fi
    echo "  An --execute run would download-check at most $would_check of"
    echo "  these ($cap_note), oldest first, any whose check failed on"
    echo "  an earlier run last."
    if [ "$would_check" -lt "$pruned" ]; then
        echo "  The other $((pruned - would_check)) would wait for later runs."
    fi
    echo ""
    echo "  To actually prune:  ./prune_local_rinex.sh --execute"
fi

# Always 0: archives that could not be verified are kept and reported
# above, and deferred ones wait for a later run -- neither is an error
# for the caller.
exit 0
