#!/bin/sh
# Exercises a mounted MobileDisk: big sequential write and read (with timings), a checksum
# round trip, many small files, renames and deletes. Run it in your own terminal:
#
#   Scripts/smoke-test.sh ~/MobileDisk [size-in-MB]
#
# The first run may ask to let your terminal access network volumes.
set -eu
MNT="${1:?usage: smoke-test.sh <mount point> [size-in-MB]}"
MB="${2:-512}"
DIR="$MNT/.smoke-test-$$"
LOCAL="${TMPDIR:-/tmp}/mobiledisk-smoke-$$"
mkdir -p "$DIR" "$LOCAL"
trap 'rm -rf "$DIR" "$LOCAL"' EXIT

now() { perl -MTime::HiRes=time -e 'printf "%.3f\n", time'; }
rate() { echo "scale=1; $MB / ($2 - $1)" | bc; }

echo "== Writing $MB MB"
dd if=/dev/urandom of="$LOCAL/big.bin" bs=1m count="$MB" 2>/dev/null
start=$(now); cp "$LOCAL/big.bin" "$DIR/big.bin"; sync; end=$(now)
echo "   $(rate $start $end) MB/s"

echo "== Reading it back (the Mac may serve part of it from its cache)"
start=$(now); cp "$DIR/big.bin" "$LOCAL/back.bin"; end=$(now)
echo "   $(rate $start $end) MB/s"
[ "$(shasum -a 256 < "$LOCAL/big.bin")" = "$(shasum -a 256 < "$LOCAL/back.bin")" ] && echo "   checksum OK" || { echo "   CHECKSUM MISMATCH"; exit 1; }

echo "== 1000 small files"
start=$(now)
mkdir "$DIR/small"
i=0; while [ $i -lt 1000 ]; do echo "file $i" > "$DIR/small/f$i.txt"; i=$((i+1)); done
end=$(now); echo "   created in $(echo "$end - $start" | bc) s"
[ "$(ls "$DIR/small" | wc -l | tr -d ' ')" = 1000 ] && echo "   listing OK" || { echo "   LISTING WRONG"; exit 1; }

echo "== Rename and delete"
mv "$DIR/small" "$DIR/renamed"
[ "$(cat "$DIR/renamed/f42.txt")" = "file 42" ] && echo "   rename OK"
start=$(now); rm -rf "$DIR/renamed"; end=$(now)
echo "   deleted 1000 files in $(echo "$end - $start" | bc) s"

echo "All good."
