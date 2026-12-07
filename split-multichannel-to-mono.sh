#!/usr/bin/env bash
# split-multichannel-to-mono.sh
#
# Fixes Pyramix multi-mono media where some "_##NNN##_.wav" tracks are really
# stereo (or wider) files — typical after a Pro Tools -> Pyramix conversion
# that kept stereo tracks as interleaved files. Every multichannel track is
# split into mono files and the whole take is renumbered so it runs
# ##001## .. ##M## with every file mono. Mono tracks are only renamed, never
# re-encoded.
#
# The channel count of each track is detected per file with ffprobe, so any
# mix works. Example for a take with tracks 1 = stereo, 2 = mono, 3 = stereo:
#   ##001## (2ch) -> ##001## (L) + ##002## (R)
#   ##002## (1ch) -> ##003##               (renamed only)
#   ##003## (2ch) -> ##004## (L) + ##005## (R)
# Wider files split the same way, one mono file per channel, in channel order.
# (The older split-stereo-to-dualmono.sh is the all-stereo, 4-track special
# case of this.)
#
# Usage:
#   ./split-multichannel-to-mono.sh DIR                       # dry run (default)
#   ./split-multichannel-to-mono.sh DIR --doit                # convert, keep originals
#   ./split-multichannel-to-mono.sh DIR --doit --delete-originals
#
# Safety:
# - Each take is staged in a hidden directory inside DIR (same filesystem, so
#   the final moves are renames, not copies): all splits are written there
#   first, and only when every ffmpeg run for the take has succeeded are the
#   take's files swapped in. A failed split leaves the take untouched.
# - The multichannel originals are moved to DIR/_multichannel_originals/
#   (a rename — no extra space) unless --delete-originals is given, in which
#   case each take's originals are deleted once its new files are verified.
#   Keeping them needs free space roughly equal to the total size of the
#   multichannel files; deleting them needs only the largest single take's
#   worth. The script checks before starting.
# - Takes whose tracks are all mono already are skipped, so re-running after
#   a partial run just picks up where it stopped.
#
# Sample format and rate are preserved exactly (the output codec is the
# source's own pcm_* codec). The BWF bext chunk (incl. TimeReference) is
# carried over to the split files via ffmpeg's -write_bext; other chunks
# (iXML, markers) are not. Renamed mono files are byte-for-byte unchanged.
#
# Requires: bash 3.2+, ffmpeg, ffprobe. Works on macOS and Linux.

set -euo pipefail

usage() {
  echo "usage: $0 DIR [--doit] [--delete-originals]" >&2
  exit 1
}

DIR="${1:-}"
[[ -n "$DIR" && -d "$DIR" ]] || usage
shift
DOIT=0
DELETE_ORIG=0
for arg in "$@"; do
  case "$arg" in
    --doit) DOIT=1 ;;
    --delete-originals) DELETE_ORIG=1 ;;
    *) usage ;;
  esac
done

for tool in ffmpeg ffprobe; do
  command -v "$tool" >/dev/null || { echo "$tool not found in PATH" >&2; exit 1; }
done

DIR="${DIR%/}"
BACKUP="$DIR/_multichannel_originals"

probe() {  # probe FILE FIELD -> value of the first audio stream's FIELD
  ffprobe -v error -select_streams a:0 -show_entries "stream=$2" -of csv=p=0 "$1" 2>/dev/null || true
}

file_size() {  # bytes; GNU stat, then BSD stat
  stat -c %s "$1" 2>/dev/null || stat -f %z "$1"
}

trackname() {  # trackname BASE N -> BASE_##00N##_.wav
  printf "%s_##%03d##_.wav" "$1" "$2"
}

shopt -s nullglob

# Every take has a ##001## track; its base name identifies the take.
bases=()
for f in "$DIR"/*_##001##_.wav; do
  bases+=("${f%_##001##_.wav}")
done
if [[ ${#bases[@]} -eq 0 ]]; then
  echo "no *_##001##_.wav files found in $DIR" >&2
  exit 1
fi

echo "found ${#bases[@]} take(s) in: $DIR"
[[ $DOIT -eq 0 ]] && echo "(dry run — pass --doit to actually convert)"
echo

# ---- Pass 1: probe every take, print the plan, total up the space needed.
# Per take we keep a space-separated list of channel counts (track 1 first);
# an empty entry means "skip this take".
plans=()
any_fail=0
need_total=0   # bytes of multichannel sources across all takes
need_max=0     # largest single take's multichannel bytes
work=0

for base in "${bases[@]}"; do
  name="$(basename "$base")"
  echo "== $name =="

  # Tracks must run contiguously from ##001##; a gap means something we don't
  # understand, so leave the take alone.
  n=0
  while [[ -f "$(trackname "$base" $((n + 1)))" ]]; do n=$((n + 1)); done
  stray=("$base"_##*##_.wav)
  if [[ ${#stray[@]} -ne $n ]]; then
    echo "  ! track numbers are not contiguous from ##001## (${#stray[@]} files, ##001##..##$(printf %03d $n)## present) — skipping"
    plans+=(""); any_fail=1; echo; continue
  fi

  counts=""
  multi=0
  take_bytes=0
  bad=0
  for ((t = 1; t <= n; t++)); do
    src="$(trackname "$base" $t)"
    ch="$(probe "$src" channels)"
    codec="$(probe "$src" codec_name)"
    if ! [[ "$ch" =~ ^[0-9]+$ ]] || [[ "$ch" -lt 1 ]]; then
      echo "  ! $(basename "$src"): can't read channel count — skipping this take"
      # Show what ffprobe actually said, so the cause isn't a guess.
      echo "    ffprobe returned: '$ch'"
      ffprobe -v error -select_streams a:0 -show_entries stream=channels -of csv=p=0 "$src" 2>&1 >/dev/null \
        | sed 's/^/    ffprobe: /' || true
      bad=1; break
    fi
    if [[ "$ch" -gt 1 && "$codec" != pcm_* ]]; then
      echo "  ! $(basename "$src"): codec '$codec' is not PCM — skipping this take"
      bad=1; break
    fi
    counts="$counts $ch"
    if [[ "$ch" -gt 1 ]]; then
      multi=$((multi + 1))
      take_bytes=$((take_bytes + $(file_size "$src")))
    fi
  done
  if [[ $bad -eq 1 ]]; then plans+=(""); any_fail=1; echo; continue; fi

  if [[ $multi -eq 0 ]]; then
    echo "  all $n tracks already mono — nothing to do"
    plans+=(""); echo; continue
  fi

  # Print the mapping.
  new=1
  t=1
  for ch in $counts; do
    src="$(basename "$(trackname "$base" $t)")"
    if [[ "$ch" -eq 1 ]]; then
      if [[ $new -eq $t ]]; then
        echo "  $src  (mono, unchanged)"
      else
        echo "  $src  (mono)  ->  $(basename "$(trackname "$base" $new)")"
      fi
    else
      last=$((new + ch - 1))
      echo "  $src  (${ch}ch)  ->  ##$(printf %03d $new)## .. ##$(printf %03d $last)##"
    fi
    new=$((new + ch))
    t=$((t + 1))
  done
  echo "  $n tracks -> $((new - 1)) mono tracks"

  plans+=("$counts")
  work=$((work + 1))
  need_total=$((need_total + take_bytes))
  [[ $take_bytes -gt $need_max ]] && need_max=$take_bytes
  echo
done

if [[ $work -eq 0 ]]; then
  echo "nothing to convert."
  exit $any_fail
fi

# Splitting writes about as many bytes as it reads; allow 1% for headers.
if [[ $DELETE_ORIG -eq 1 ]]; then need=$need_max; else need=$need_total; fi
need=$((need + need / 100))
avail=$(( $(df -Pk "$DIR" | awk 'NR == 2 { print $4 }') * 1024 ))
gib() { awk -v b="$1" 'BEGIN { printf "%.1f GiB", b / 1073741824 }'; }
echo "free space needed: $(gib $need)$([[ $DELETE_ORIG -eq 1 ]] && echo " (largest take; originals deleted as we go)"), available: $(gib $avail)"
if [[ $need -gt $avail ]]; then
  echo "! not enough free space$([[ $DELETE_ORIG -eq 0 ]] && echo " — free some up, or use --delete-originals")" >&2
  exit 1
fi

if [[ $DOIT -eq 0 ]]; then
  echo
  echo "dry run only — re-run with --doit to actually convert."
  exit $any_fail
fi

# ---- Pass 2: convert.
[[ $DELETE_ORIG -eq 0 ]] && mkdir -p "$BACKUP"

for i in "${!bases[@]}"; do
  counts="${plans[$i]}"
  [[ -z "$counts" ]] && continue
  base="${bases[$i]}"
  name="$(basename "$base")"
  echo
  echo "== converting $name =="

  stage="$(mktemp -d "$DIR/.split-staging.XXXXXX")"
  stage_base="$stage/$name"

  # 1. Split every multichannel track into the staging dir, under its new
  #    track numbers. Nothing in DIR has been touched yet, so on failure we
  #    just throw the staging dir away.
  new=1
  t=1
  failed=0
  for ch in $counts; do
    src="$(trackname "$base" $t)"
    if [[ "$ch" -gt 1 ]]; then
      codec="$(probe "$src" codec_name)"
      # One ffmpeg pass per source: asplit the stream, pan one channel out of
      # each copy. pan addresses channels by index, so it works whatever (or
      # however unknown) the channel layout is.
      graph="[0:a]asplit=$ch"
      for ((c = 0; c < ch; c++)); do graph="$graph[s$c]"; done
      outs=()
      for ((c = 0; c < ch; c++)); do
        graph="$graph;[s$c]pan=mono|c0=c$c[o$c]"
        outs+=(-map "[o$c]" -map_metadata 0 -write_bext 1 -rf64 auto -c:a "$codec" "$(trackname "$stage_base" $((new + c)))")
      done
      echo "  splitting $(basename "$src") (${ch}ch, $codec)"
      if ! ffmpeg -nostdin -y -loglevel error -i "$src" -filter_complex "$graph" "${outs[@]}"; then
        echo "  ! ffmpeg failed on $(basename "$src") — leaving this take untouched"
        failed=1; break
      fi
    fi
    new=$((new + ch))
    t=$((t + 1))
  done
  total_new=$((new - 1))
  if [[ $failed -eq 1 ]]; then
    rm -rf "$stage"; any_fail=1; continue
  fi

  # 2. Commit: mono tracks into staging under their new names (renames), the
  #    multichannel originals out of the way, then staging back into DIR.
  #    All plain renames on one filesystem. If one fails, stop the script
  #    and say where everything is rather than guess.
  commit_fail() {
    echo "  ! $1" >&2
    echo "  ! stopped mid-commit for take '$name'. New files so far: $stage" >&2
    echo "  ! multichannel originals: $([[ $DELETE_ORIG -eq 1 ]] && echo "still in $DIR" || echo "$BACKUP or still in $DIR")" >&2
    exit 2
  }
  new=1
  t=1
  for ch in $counts; do
    src="$(trackname "$base" $t)"
    if [[ "$ch" -eq 1 ]]; then
      mv "$src" "$(trackname "$stage_base" $new)" || commit_fail "couldn't move $(basename "$src") into staging"
    fi
    new=$((new + ch))
    t=$((t + 1))
  done
  t=1
  for ch in $counts; do
    src="$(trackname "$base" $t)"
    if [[ "$ch" -gt 1 && $DELETE_ORIG -eq 0 ]]; then
      [[ -e "$BACKUP/$(basename "$src")" ]] && commit_fail "$BACKUP/$(basename "$src") already exists"
      mv "$src" "$BACKUP/" || commit_fail "couldn't move $(basename "$src") to $BACKUP"
    fi
    t=$((t + 1))
  done
  if [[ $DELETE_ORIG -eq 1 ]]; then
    # Originals are still in DIR under names the new files need: park them
    # in staging/old until the new files are verified, then delete.
    mkdir "$stage/old"
    t=1
    for ch in $counts; do
      src="$(trackname "$base" $t)"
      [[ "$ch" -gt 1 ]] && { mv "$src" "$stage/old/" || commit_fail "couldn't park $(basename "$src")"; }
      t=$((t + 1))
    done
  fi
  for ((t = 1; t <= total_new; t++)); do
    dst="$(trackname "$base" $t)"
    [[ -e "$dst" ]] && commit_fail "$(basename "$dst") unexpectedly exists in $DIR"
    mv "$(trackname "$stage_base" $t)" "$dst" || commit_fail "couldn't move $(basename "$dst") into $DIR"
  done

  # 3. Verify: every new track present and mono.
  ok=1
  for ((t = 1; t <= total_new; t++)); do
    dst="$(trackname "$base" $t)"
    ch="$(probe "$dst" channels)"
    [[ "$ch" == "1" ]] || { echo "  ! $(basename "$dst") has '${ch:-?}' channels after conversion"; ok=0; }
  done
  if [[ $ok -eq 1 ]]; then
    rm -rf "$stage"
    echo "  done: $total_new mono tracks$([[ $DELETE_ORIG -eq 1 ]] && echo ", originals deleted")"
  else
    any_fail=1
    echo "  ! verification failed$([[ $DELETE_ORIG -eq 1 ]] && echo "; originals kept in $stage/old")"
    [[ $DELETE_ORIG -eq 0 ]] && rm -rf "$stage"
  fi
done

echo
if [[ $DELETE_ORIG -eq 0 ]]; then
  echo "multichannel originals are in $BACKUP — delete it once you've checked the session in Pyramix."
fi
exit $any_fail
