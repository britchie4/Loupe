# Shared by scenes.sh. Starts the backdrop, the sample app and a debug build of the
# released Loupe, pictures only their windows, and puts everything back afterwards.
setopt no_nomatch
KIT=${${(%):-%x}:A:h}
SC=$KIT/work                  # everything built or pictured ends up here
S=$SC; T=$SC
APP=${LOUPE_APP:-$SC/loupe-build/Build/Products/Debug/Loupe.app}   # a debug copy of the released Loupe
BIN=$APP/Contents/MacOS/Loupe
DOMAIN=com.smughead.Loupe.debug
LOCK=${LOCK:-$SC/in-use.txt}   # says the debug Loupe and the mouse are taken. Agents that share a Mac share this file
ME="Loupe pictures"
mkdir -p $SC/shots $SC/backup
LOOK=${LOOK:-light}
AREA=(60 60 960 720)          # what each raw picture covers: left top width height
CROP=${CROP:-100,100,780,571} # the part the gradient is fitted to
TOOLBAR=${TOOLBAR:-"{{390, 347}, {58, 50}}"} # the closed toolbar: left, bottom, from the bottom of the screen
typeset -a MINE
STARTED=0

say() { print -r -- "$(date +%T) $*"; }

others_running() {
  # Another debug copy shares this one's settings and shortcuts, so wait for it. The Loupe in
  # Applications and the --mcp helpers are separate: left alone, never touched.
  ps -axo pid=,command= | grep "/Contents/MacOS/Loupe" | grep -v -- "--mcp" | grep -v "/Applications/Loupe.app/" | grep -v grep
}

wait_for_quiet() { # <seconds idle> <longest wait>
  local t0=$SECONDS
  while true; do
    $T/drive waitidle $1 $(( $2 - (SECONDS - t0) )) || return 1
    if [[ -e $LOCK ]] && ! grep -q "$ME" "$LOCK"; then say "waiting: $(head -1 "$LOCK")"; sleep 10
    elif [[ -n "$(others_running)" ]]; then say "waiting: another Loupe is open"; sleep 10
    else return 0; fi
    (( SECONDS - t0 > $2 )) && return 1
  done
}

begin() {
  print -r -- "$ME, since $(date '+%d %B %Y %H:%M:%S'). Short run, deleted at the end." > "$LOCK"
  STARTED=$(date +%s)
  export BASELINE=$($T/drive count)
  POINTER=$($T/drive pointer)
  FRONT=$($T/drive front | awk '{print $1}')
  defaults export $DOMAIN $SC/backup/defaults-now.plist
}

# zsh runs an EXIT trap set inside a function as soon as that function returns, so use its hook
zshexit() { (( STARTED )) && finish; }
trap 'exit 130' INT TERM

finish() {
  for p in $MINE; do kill $p 2>/dev/null; done
  sleep 0.8
  for p in $MINE; do kill -0 $p 2>/dev/null && kill -9 $p 2>/dev/null; done
  # Put the debug app's settings back exactly as they were
  defaults delete $DOMAIN 2>/dev/null; defaults import $DOMAIN $SC/backup/defaults-now.plist
  defaults export $DOMAIN $SC/backup/defaults-after.plist
  python3 -c 'import plistlib,sys; a,b=(plistlib.load(open(f,"rb")) for f in sys.argv[1:]); sys.exit(a!=b)' $SC/backup/defaults-now.plist $SC/backup/defaults-after.plist && say "settings back as they were" || say "WARNING: settings differ, see backup/defaults-now.plist"
  if still_quiet; then $T/drive pointer $POINTER; fi
  $T/drive activate $FRONT >/dev/null
  rm -f "$LOCK"
  say "finished after $(( $(date +%s) - STARTED )) s"
  STARTED=0
}

still_quiet() { [[ $($T/drive count) == $BASELINE ]]; } # nobody has used the Mac since begin

guard_quiet() { still_quiet || { say "STOPPED: someone started using the Mac"; exit 9; }; }

start_backdrop() {
  open -n -g $S/LoupeBackdrop.app --args -left 0 -top 33 -width 1260 -height 900 -look $LOOK -crop $CROP
  sleep 0.7; BACK=$(pgrep -f "$S/LoupeBackdrop.app/Contents/MacOS" | head -1); MINE+=($BACK)
}

start_sample() { # options for the sample app
  open -n $S/WeekendPlanner.app --args -left 150 -top 150 -look $LOOK "$@"
  sleep 1.0; SAMPLE=$(pgrep -f "$S/WeekendPlanner.app/Contents/MacOS/WeekendPlanner" | head -1); MINE+=($SAMPLE)
}

start_loupe() { # <scratch home> [more launch options]
  local home=$1; shift
  mkdir -p $home/Library
  # Launch options can't carry the toolbar's place (macOS reads the braces as a list), so it's
  # set in the debug app's settings, which finish() puts back
  defaults write $DOMAIN loupe.toolbarCollapsedFrame -string "$TOOLBAR"
  local -a look; [[ $LOOK == light ]] && look=(-NSRequiresAquaSystemAppearance YES)
  open -n -g --env CFFIXED_USER_HOME=$home $APP --args \
    -lastSelectedAppBundleID dev.loupe.sample.WeekendPlanner \
    -loupe.agentLinkEnabled YES -loupe.notifyOnAgentQuestions NO \
    -loupe.hasPickedSeveral YES -loupe.hasShownToolbarTip YES -loupe.namingStyle humanized \
    $look "$@"
  sleep ${LAUNCH_WAIT:-2.2}
  LOUPE=$(pgrep -f "$BIN" | while read p; do ps -o command= -p $p | grep -q -- --mcp || echo $p; done | head -1)
  MINE+=($LOUPE)
  say "sample $SAMPLE, backdrop $BACK, loupe $LOUPE"
  [[ -n $LOUPE ]] || { say "Loupe didn't start"; exit 4; }
  export ALLOWED=$SAMPLE,$BACK,$LOUPE LOUPE_PID=$LOUPE BACK_PID=$BACK
}

as_seen() { # <out.png> : this part of the screen as people see it, shadows included, in ordinary (sRGB) colours
  screencapture -x -t png -R${(j:,:)AREA} $1 && sips -m "/System/Library/ColorSync/Profiles/sRGB Profile.icc" $1 --out $1 >/dev/null
}

snap() { # <name> [frames] : pictures of the screen, and one of only our windows to check them against
  guard_quiet
  local area=${(j:,:)AREA} strangers i name
  $T/shoot $SC/shots/$1-only.png $AREA $BACK,$SAMPLE,$LOUPE 2 windows | sed 's/^/    /' > $SC/shots/$1.txt
  for i in {1..${2:-1}}; do
    name=$1; (( i > 1 )) && name=$1-$i
    rm -f $SC/shots/$name.png
    strangers=$($T/drive strangers $area)
    if [[ -z $strangers ]]; then as_seen $SC/shots/$name.png; strangers=$($T/drive strangers $area); fi
    if [[ -n $strangers ]]; then rm -f $SC/shots/$name.png; say "NOT OURS, in the picture area, so no picture of the screen: $strangers"; fi
  done
  say "pictured $1"
}

stop_loupe() { # quits our own debug copy, by its process id
  kill $LOUPE 2>/dev/null
  local i; for i in {1..30}; do kill -0 $LOUPE 2>/dev/null || break; sleep 0.1; done
  kill -0 $LOUPE 2>/dev/null && { kill -9 $LOUPE; sleep 0.3; }
  MINE=(${MINE:#$LOUPE})
}

open_again() { # <scratch home> <note number> : the same notes at 9:41 in the morning, opened the way a notification click does
  local file="$1/Library/Application Support/$DOMAIN/Notes.json" id
  stop_loupe
  python3 $KIT/retime.py "$file" "$file" 9:41 | sed 's/^/    /'
  id=$(python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print(next(n['id'] for a in d['apps'].values() for n in a if n['badgeNumber']==int(sys.argv[2])))" "$file" $2)
  LAUNCH_WAIT=2.4 start_loupe $1 -LoupeOpenNote $id
  steps note:6000 move:700,120 wait:900
}

steps() { guard_quiet; $T/drive run "$@" | grep -v '^done$'; (( ${pipestatus[1]} == 0 )) || exit 9; }
