#!/bin/bash
# Builds Veexy, joins small generated videos with it, and checks the results.
# Windows open and close by themselves while it runs. Your own session is not touched.
set -uo pipefail
cd "$(dirname "$0")/.."
./build.sh > /dev/null 2>&1 || { echo "build failed; run ./build.sh to see why"; exit 1; }
APP="$PWD/Veexy.app/Contents/MacOS/Veexy"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
swiftc -parse-as-library -target "$(uname -m)-apple-macos13.0" tests/media.swift -o "$T/media" 2> /dev/null \
  || { echo "could not build the test helper"; exit 1; }
M="$T/media"
# The video encoder can stall when the Mac is busy, so try a few times, then stop.
make() {
  for _ in 1 2 3; do "$M" make "$@" && return; sleep 2; done
  echo "could not make the test video $1; is the Mac very busy?"; exit 1
}
make "$T/red.mp4" 640 360 4 220,30,30 440
make "$T/green.mp4" 360 640 4 30,200,30 660
make "$T/blue.mp4" 640 360 4 30,30,220 880
make "$T/longsound.mp4" 640 360 2 200,200,30 440 5

failed=0
ok() { echo "ok    $1"; }
bad() { echo "FAIL  $1: $2"; failed=1; }
# near <name> <actual> <expected> <tolerance>
near() {
  if awk -v a="$2" -v b="$3" -v t="$4" 'BEGIN { d = a - b; if (d < 0) d = -d; exit !(a != "" && d <= t) }'
  then ok "$1"; else bad "$1" "got $2, expected $3"; fi
}
# color <name> <file> <time> <red|green|blue|black>
color() {
  local got; got="$("$M" color "$2" "$3" | awk '{ m = $1; n = "red"
    if ($2 > m) { m = $2; n = "green" } if ($3 > m) { m = $3; n = "blue" }
    print (m < 40 ? "black" : n) }')"
  if [ "$got" = "$4" ]; then ok "$1"; else bad "$1" "got $got, expected $4"; fi
}
has() { if grep -q -- "$3" "$2"; then ok "$1"; else bad "$1" "$(cat "$2")"; fi; }
# project <name> <clips json> <main transition> [music json] [fade edges]
project() {
  cat > "$T/$1.veexy" <<JSON
{"version":1,"clips":[$2],"transition":"$3","transitionLength":1,"outputSize":"matchFirst",
"fillFrame":false,"fadeEdges":${5:-false},"keepClipSound":true,"music":${4:-null},"musicVolume":0.8}
JSON
  "$APP" --selftest-project "$T/$1.veexy" "$T/$1.txt" "$T/$1.mp4" > /dev/null 2>&1
}
clip() { echo "{\"path\":\"$T/$1.mp4\",\"trimStart\":0,\"trimEnd\":${3:-4}${2:+,$2}}"; }

# A 1.0 project, with none of the newer fields.
project old "$(clip red),$(clip green),$(clip blue)" crossfade
near "1.0 project: length" "$("$M" duration "$T/old.mp4")" 10 0.1
color "1.0 project: first clip" "$T/old.mp4" 1 red
color "1.0 project: second clip" "$T/old.mp4" 5 green
color "1.0 project: last clip" "$T/old.mp4" 9 blue

# Straight cut by default, but fade through black, then crossfade, on two of the cuts.
project mixed "$(clip red '"transition":"fadeBlack","transitionLength":2'),$(clip green '"transition":"crossfade","transitionLength":1'),$(clip blue),$(clip red)" none
near "own cuts: length" "$("$M" duration "$T/mixed.mp4")" 15 0.1
color "own cuts: black in the middle of the fade" "$T/mixed.mp4" 4.0 black
color "own cuts: before the crossfade" "$T/mixed.mp4" 6.5 green
color "own cuts: after the crossfade" "$T/mixed.mp4" 8.5 blue
color "own cuts: straight cut, just before" "$T/mixed.mp4" 10.8 blue
color "own cuts: straight cut, just after" "$T/mixed.mp4" 11.2 red
near "own cuts: sound after a straight cut" "$("$M" level "$T/mixed.mp4" 12 14)" 0.345 0.03
near "own cuts: sound after a crossfade" "$("$M" level "$T/mixed.mp4" 8.5 10.5)" 0.345 0.03
has "own cuts: kept when saved" "$T/mixed.txt.veexy" '"transition" : "fadeBlack"'

# A faded track must come back for a later clip on that track that starts with a straight cut.
project comeback "$(clip red '"transition":"crossfade"'),$(clip green),$(clip blue)" none
near "sound returns after a fade" "$("$M" level "$T/comeback.mp4" 8 10)" 0.345 0.03

# Slide on one cut only.
project slide "$(clip red '"transition":"slide"'),$(clip blue),$(clip red)" none
near "one slide: length" "$("$M" duration "$T/slide.mp4")" 11 0.1
color "one slide: after it" "$T/slide.mp4" 4.5 blue

# Volume.
project volume "$(clip red '"volume":0.5'),$(clip green '"volume":0'),$(clip blue)" none
near "half volume" "$("$M" level "$T/volume.mp4" 1 3)" 0.172 0.02
near "muted clip" "$("$M" level "$T/volume.mp4" 5 7)" 0 0.005
near "full volume after a muted clip" "$("$M" level "$T/volume.mp4" 9 11)" 0.345 0.03
has "volume: kept when saved" "$T/volume.txt.veexy" '"volume" : 0.5'

# Music under muted clips, with faded edges.
project music "$(clip red '"volume":0'),$(clip blue '"volume":0')" none "\"$T/green.mp4\"" true
near "music plays under muted clips" "$("$M" level "$T/music.mp4" 2 5)" 0.276 0.03
color "fade in from black" "$T/music.mp4" 0 black

# An MP4 can be the music, unless it has no sound.
make "$T/silent.mp4" 640 360 2 30,30,220 440 0
"$APP" --selftest-music "$T/m1.txt" "$T/green.mp4" > /dev/null 2>&1
has "MP4 as music" "$T/m1.txt" 'green.mp4: Added'
"$APP" --selftest-music "$T/m2.txt" "$T/silent.mp4" > /dev/null 2>&1
has "MP4 with no sound is explained" "$T/m2.txt" 'none: silent.mp4 has no sound'

# Sound that outlasts the picture.
project outlast "$(clip longsound '' 5),$(clip blue)" none
near "long sound: real length" "$("$M" duration "$T/outlast.mp4")" 6 0.1
has "long sound: timeline agrees" "$T/outlast.txt" 'expected 6.0'

# Saving over a source file, including through a link to it.
before="$(md5 -q "$T/red.mp4")"
"$APP" --selftest none 1 - "$T/over.txt" "$T/red.mp4" "$T/red.mp4" "$T/blue.mp4" > /dev/null 2>&1
has "refuses to replace a source" "$T/over.txt" 'ERROR'
ln -s "$T/red.mp4" "$T/link.mp4"
"$APP" --selftest none 1 - "$T/over2.txt" "$T/link.mp4" "$T/red.mp4" "$T/blue.mp4" > /dev/null 2>&1
has "refuses to replace a source through a link" "$T/over2.txt" 'ERROR'
if [ "$before" = "$(md5 -q "$T/red.mp4")" ]; then ok "source is untouched"; else bad "source is untouched" "it changed"; fi

# Saving over some other, older file.
cp "$T/green.mp4" "$T/older.mp4"
"$APP" --selftest none 1 - "$T/older.txt" "$T/older.mp4" "$T/red.mp4" "$T/blue.mp4" > /dev/null 2>&1
near "replaces an older export" "$("$M" duration "$T/older.mp4")" 8 0.1

# A failed join must leave the older file alone.
cp "$T/green.mp4" "$T/broken.mp4"
before="$(md5 -q "$T/broken.mp4")"
echo "not music" > "$T/bad.mp3"
project broken "$(clip red)" none "\"$T/bad.mp3\""
has "bad music is reported" "$T/broken.txt" 'ERROR'
if [ "$before" = "$(md5 -q "$T/broken.mp4")" ]; then ok "failed join keeps the older file"; else bad "failed join keeps the older file" "it changed"; fi

# A clip that cannot be found keeps its place when the project is saved again.
project gone "$(clip red),$(clip nowhere '"volume":0.3'),$(clip blue)" none
has "missing clip is reported" "$T/gone.txt" 'could not find: nowhere.mp4'
order="$(grep -o '[a-z]*\.mp4' "$T/gone.txt.veexy" | tr '\n' ' ')"
if [ "$order" = "red.mp4 nowhere.mp4 blue.mp4 " ]; then ok "missing clip keeps its place"; else bad "missing clip keeps its place" "$order"; fi

# Undo all the way back, then redo all the way forward.
# The sample clips a new person can try: three clips of three seconds, joined into one video.
VEEXY_SAMPLES="$T/samples" "$APP" --selftest-samples "$T/samples.txt" "$T/samples.mp4" > /dev/null 2>&1
has "sample clips join" "$T/samples.txt" "^OK: 3 clips"
near "sample clips length" "$("$M" duration "$T/samples.mp4")" "$(sed -E 's/.*expected ([0-9.]+)s.*/\1/' "$T/samples.txt")" 0.3
# The chosen "Made with Veexy" ending adds a card of 1.5 seconds that the last clip fades into over 0.4.
VEEXY_SAMPLES="$T/samples" VEEXY_MADE_WITH=1 "$APP" --selftest-samples "$T/signed.txt" "$T/signed.mp4" > /dev/null 2>&1
has "ending card: joins" "$T/signed.txt" "^OK: 3 clips"
near "ending card: adds its length" "$("$M" duration "$T/signed.mp4")" "$(awk -v a="$("$M" duration "$T/samples.mp4")" 'BEGIN { print a + 1.1 }')" 0.3
# The update check, asked of a stand-in server on this Mac: a newer version, the same version, no answer.
mkdir -p "$T/up/api"
ask() { rm -f "$T/update.txt"; touch "$T/update.txt"; VEEXY_UPDATE_URL="$1" "$APP" --selftest-update "$T/update.txt" > /dev/null 2>&1; }
PORT=$((20000 + RANDOM % 20000))
(cd "$T/up" && exec python3 -m http.server "$PORT" --bind 127.0.0.1 > "$T/up.log" 2>&1) &
SERVER=$!
sleep 1
echo '{"latest":"99.0"}' > "$T/up/api/version"
ask "http://127.0.0.1:$PORT/api/version"
has "update check finds a newer version" "$T/update.txt" "^OK: newer 99.0"
has "update check sends only version, macOS and first-time marks" "$T/up.log" 'GET /api/version?v=[0-9.]*&os=[0-9.]*&d=1&w=1&m=1&n=1 HTTP'
echo '{"latest":"0.9"}' > "$T/up/api/version"
ask "http://127.0.0.1:$PORT/api/version"
has "update check with nothing newer" "$T/update.txt" "^OK: up to date"
# An anonymous count: saving a video sends the action's name and the version, and nothing else.
: > "$T/up.log"
VEEXY_SAMPLES="$T/samples" VEEXY_COUNT_URL="http://127.0.0.1:$PORT/api/version" "$APP" --selftest-samples "$T/count.txt" "$T/count.mp4" > /dev/null 2>&1
has "a saved video is counted" "$T/up.log" 'GET /api/version?e=save&v=[0-9.]* HTTP'
if [ "$(grep -c 'GET ' "$T/up.log")" = 1 ]; then ok "the count is one request"; else bad "the count is one request" "$(cat "$T/up.log")"; fi
{ kill $SERVER; wait $SERVER; } 2>/dev/null
ask "http://127.0.0.1:$PORT/api/version"
has "update check with no server" "$T/update.txt" "^FAIL: no answer"
"$APP" --selftest-undo "$T/undo.txt" "$T/red.mp4" "$T/blue.mp4" > /dev/null 2>&1
want="0 none main|2 crossfade slide|2 crossfade main|2 none main|0 none main|0 none main|2 none main|2 crossfade main|2 crossfade slide|0 none main|0 none main"
got="$(paste -sd '|' "$T/undo.txt")"
if [ "$got" = "$want" ]; then ok "undo and redo"; else bad "undo and redo" "$got"; fi

[ $failed = 0 ] && echo "All passed." || echo "Some checks failed."
exit $failed
