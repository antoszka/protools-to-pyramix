#!/bin/bash

set -u
shopt -s nullglob   # a glob that matches nothing expands to nothing, not to itself

### naming structure (sample source files)
#
# blah_mvt_1-1-03-052.wav
# blah_mvt_1-2-05-021.wav
# blah_mvt_1-3-38-101.wav ---> blah_mvt_1_take_101_##038##_.wav
# |            |  +----------> take number
# |            +-------------> lane (track) name
# +--------------------------> piece name
#
# OUTPUT: ${piece}_take_${take}_##${lane}##_.wav
#
# USAGE: REAPER-CONVERT-TO-PYRAMIX.sh SRCDIR DSTDIR [doit|doitmv]
#
# Filenames may contain spaces, quotes, &, \, :, *, ?, [, ], a leading dash, etc.
# Names are never word-split, globbed, or passed through sed.

SECONDS=0

human_duration() {
    local t=$1
    local d=$(( t / 86400 ))
    local h=$(( t % 86400 / 3600 ))
    local m=$(( t % 3600 / 60 ))
    local s=$(( t % 60 ))
    local parts=()

    plural() { if (( $1 == 1 )); then echo "$1 $2"; else echo "$1 ${2}s"; fi; }

    (( d > 0 )) && parts+=("$(plural "$d" day)")
    (( h > 0 )) && parts+=("$(plural "$h" hour)")
    (( m > 0 )) && parts+=("$(plural "$m" minute)")
    (( s > 0 || ${#parts[@]} == 0 )) && parts+=("$(plural "$s" second)")

    local n=${#parts[@]}
    if (( n == 1 )); then
        echo "${parts[0]}"
    else
        local head
        head=$(printf '%s, ' "${parts[@]:0:n-1}")
        echo "${head%, } and ${parts[n-1]}"
    fi
}

# Return 0 if $1 equals any of the remaining arguments
contains() {
    local needle=$1 item
    shift
    for item in "$@"; do
        [[ $item == "$needle" ]] && return 0
    done
    return 1
}

# Check arguments (with set -u, a missing $1/$2 would otherwise abort with "unbound variable")
if (( $# < 2 )); then
  echo "Usage: $(basename -- "$0") SRCDIR DSTDIR [doit|doitmv]"
  exit 1
fi

# Optional third argument; empty means dry run
MODE=${3:-}
case $MODE in
  ""|doit|doitmv) ;;
  *) echo "Unknown mode '${MODE}' (expected doit, doitmv, or nothing for a dry run)"; exit 1 ;;
esac

SRCDIR=$(realpath -- "$1") || { echo 'SRCDIR does not exist'; exit 1; }
DSTDIR=$(realpath -- "$2") || { echo 'DSTDIR does not exist'; exit 1; }

[[ -d "$SRCDIR" ]] || { echo 'SRCDIR does not exist or is not a directory'; exit 1; }
[[ -d "$DSTDIR" ]] || { echo 'DSTDIR does not exist or is not a directory'; exit 1; }

# Private temp directory for the split L/R files, on the OUTPUT drive so the
# final mv is an instant rename instead of a full copy. Hidden; removed on any exit.
# (After a hard crash / power loss, delete leftover DSTDIR/.reaper2pyramix.* by hand.)
TMPWORK=$(mktemp -d "${DSTDIR}/.reaper2pyramix.XXXXXX") || { echo "Cannot create temp directory in ${DSTDIR}"; exit 1; }

on_exit() {
    [[ -n ${TMPWORK:-} && -d $TMPWORK ]] && rm -rf -- "$TMPWORK"
    echo "Conversion took $(human_duration "$SECONDS")."
}
trap on_exit EXIT

### COLLECT SOURCE FILES
# Parse each name once with a bash regex (same pattern as the old sed: greedy piece, then -track-take.wav)
re='^(.*)-([0-9]+)-([0-9]+)\.wav$'

f_name=(); f_piece=(); f_track=(); f_take=()
pieces=(); tracks=()

for path in "$SRCDIR"/*.wav; do
  name=${path##*/}
  if [[ $name =~ $re ]]; then
    p=${BASH_REMATCH[1]}; t=${BASH_REMATCH[2]}; k=${BASH_REMATCH[3]}
    f_name+=("$name"); f_piece+=("$p"); f_track+=("$t"); f_take+=("$k")
    contains "$p" ${pieces[@]+"${pieces[@]}"} || pieces+=("$p")
  else
    echo "Skipping (name does not match pattern): ${name}"
  fi
done

if (( ${#f_name[@]} == 0 )); then
  echo "No matching .wav files found in ${SRCDIR}"
  exit 1
fi

# Track numbers are digits only, so sorting them line by line is safe
while IFS= read -r t; do
  tracks+=("$t")
done < <(printf '%s\n' "${f_track[@]}" | sort -u)

# show some debug:
echo "Found the following pieces:"
printf '%s\n' "${pieces[@]}"
echo

echo "Found the following tracks:"
printf '%s\n' "${tracks[@]}"
echo

### MAIN PIECE LOOP
for piece in "${pieces[@]}"; do

  ## reset track number to one
  tracknoraw=1

  ### MAIN REAPER TRACK LOOP
  for track in "${tracks[@]}"; do

    CHANNELS=""

    ### MAIN REAPER SOURCEFILE LOOP
    for (( i = 0; i < ${#f_name[@]}; i++ )); do
      [[ ${f_piece[i]} == "$piece" && ${f_track[i]} == "$track" ]] || continue

      src=${f_name[i]}
      take=${f_take[i]}
      srcpath="${SRCDIR}/${src}"

      # CHECK NUMBER OF CHANNELS (first audio stream)
      # "file:" stops ffmpeg/ffprobe from reading a name containing ':' as a protocol
      CHANNELS=$(ffprobe -v error -select_streams a:0 -show_entries stream=channels \
                   -of default=noprint_wrappers=1:nokey=1 "file:${srcpath}")
      echo "Found ${CHANNELS} channels."

      ### CASE FOR MONO FILES
      if [[ $CHANNELS == "1" ]]; then
        trackno=$(printf '%03d' "$tracknoraw")
        dst="${piece}_take_${take}_##${trackno}##_.wav"

        if   [[ $MODE == "doit" ]];   then
          cp -iv -- "$srcpath" "${DSTDIR}/${dst}"
        elif [[ $MODE == "doitmv" ]]; then
          mv -iv -- "$srcpath" "${DSTDIR}/${dst}"
        else
          :
          #echo cp -iv -- "$srcpath" "${DSTDIR}/${dst}"
        fi
      fi

      ### CASE FOR STEREO FILES
      if [[ $CHANNELS == "2" ]]; then
        trackno_l=$(printf '%03d' "$tracknoraw")
        trackno_r=$(printf '%03d' $(( tracknoraw + 1 )))

        # Get L/R destination names
        dst_l="${piece}_take_${take}_##${trackno_l}##_.wav"
        dst_r="${piece}_take_${take}_##${trackno_r}##_.wav"

        # Temp files for split src
        src_l="${TMPWORK}/L.wav"
        src_r="${TMPWORK}/R.wav"

        # Split src
        ffmpeg -nostdin -y -loglevel 8 -i "file:${srcpath}" \
          -filter_complex "channelsplit[left][right]" \
          -map "[left]"  -c:a pcm_s24le "file:${src_l}" \
          -map "[right]" -c:a pcm_s24le "file:${src_r}" \
          || { echo "Error converting ${src}; exiting..."; exit 127; }

        # copy/move the tmpfiles
        if [[ $MODE == "doit" ]]; then
          printf '%s: ' "$src"; mv -fv -- "$src_l" "${DSTDIR}/${dst_l}"
          printf '%s: ' "$src"; mv -fv -- "$src_r" "${DSTDIR}/${dst_r}"
        else
          echo "REAL SRC IS:  ${srcpath}"
          echo "WOULD MOVE L: ${src_l} -> ${DSTDIR}/${dst_l}" ### DEBUG
          echo "WOULD MOVE R: ${src_r} -> ${DSTDIR}/${dst_r}" ### DEBUG
          rm -f -- "$src_l" "$src_r"
        fi
      fi
    done

    [[ $CHANNELS == "1" ]] && (( tracknoraw += 1 ))
    [[ $CHANNELS == "2" ]] && (( tracknoraw += 2 ))
  done
done
