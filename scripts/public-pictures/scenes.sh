#!/bin/zsh
# scenes.sh buttons|rows|writing ... : stages the pictures. Real clicks, real notes, real agent answers.
source ${0:A:h}/common.sh
keep() { cp "$H/Library/Application Support/$DOMAIN/Notes.json" $SC/shots/notes-$1.json && say "notes kept"; }

one_scene() {
  H=$SC/home-$1; rm -rf $H
  case $1 in
  buttons) # three buttons that don't match, in a window with two plans
    CROP=120,116,730,535 TOOLBAR="{{400, 420}, {58, 50}}"
    start_backdrop
    start_sample -scene buttons -width 340 -remind NO -plans 1,3
    start_loupe $H
    steps click:429,511 wait:1400 move:700,120 wait:200
    steps drag:238,370,474,415,700 note:2000 move:700,120 wait:300
    snap a-new
    steps "type:Make these three match." wait:400
    snap a-typed
    steps key:return wait:800
    $KIT/tools/agent.py $BIN reply_to_note '{"number":1,"text":"Happy to. Should they all look like Save Plan?"}' | cut -c1-90 | sed 's/^/    /'
    steps wait:500
    snap a-asked
    open_again $H 1
    snap a-open 4
    ;;
  rows) # one note on four rows, another on the button
    CROP=120,110,738,540 TOOLBAR="{{400, 347}, {58, 50}}"
    start_backdrop
    start_sample -scene rows -width 340
    start_loupe $H
    steps click:429,584 wait:1400 move:700,120 wait:200
    steps drag:482,263,184,452,800 note:2000 move:700,120 wait:300
    steps "type:Group these by day." wait:300 key:return wait:800
    steps click:424,499 note:2000 move:700,120 wait:200
    steps "type:Make this stand out. It's the main action." wait:300 key:return wait:800
    $KIT/tools/agent.py $BIN reply_to_note '{"number":1,"text":"Sure. Should each day get its own heading?"}' | cut -c1-90 | sed 's/^/    /'
    steps wait:500
    snap b-asked
    open_again $H 1
    snap b-open 4
    ;;
  writing) # a note on the button, and one being written about four rows
    CROP=120,110,738,540 TOOLBAR="{{400, 347}, {58, 50}}"
    start_backdrop
    start_sample -scene rows -width 340
    start_loupe $H
    steps click:429,584 wait:1400 move:700,120 wait:200
    steps click:424,499 note:2000 move:700,120 wait:200
    steps "type:Make this stand out. It's the main action." wait:300 key:return wait:800
    steps drag:482,263,184,452,800 note:2000 move:700,120 wait:300
    steps "type:Group these by day." wait:400
    snap c-typed 3
    ;;
  esac
  [[ $1 == writing ]] || keep $1
}

for scene in $@; do
  # Straight on with the next scene if nobody has touched the Mac since the last one
  [[ -n $BASELINE ]] && still_quiet || wait_for_quiet ${IDLE:-75} ${LIMIT:-3000} || { say "gave up: the Mac stayed in use"; exit 3; }
  say "=== $scene"
  begin
  one_scene $scene
  finish; MINE=()
done
