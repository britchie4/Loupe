#!/bin/zsh
# build.sh <Loupe checkout at the released tag> : builds the sample app, the backdrop, the helpers and a
# debug copy of that Loupe, all into work/. Nothing is installed.
set -e
KIT=${0:A:h}; W=$KIT/work; mkdir -p $W
for t in drive shoot axdump icon; do swiftc -O -o $W/$t $KIT/tools/$t.swift; done
app() { # <folder> <app name> <executable>
  mkdir -p $W/$2.app/Contents/MacOS $W/$2.app/Contents/Resources
  cp $KIT/$1/Info.plist $W/$2.app/Contents/Info.plist
  swiftc -O -o $W/$2.app/Contents/MacOS/$3 $KIT/$1/main.swift
}
app sample WeekendPlanner WeekendPlanner
app backdrop LoupeBackdrop LoupeBackdrop
mkdir -p $W/AppIcon.iconset; $W/icon $W/AppIcon.iconset && iconutil -c icns -o $W/WeekendPlanner.app/Contents/Resources/AppIcon.icns $W/AppIcon.iconset
for a in WeekendPlanner LoupeBackdrop; do codesign -f -s - $W/$a.app; done
if [[ -n $1 ]]; then
  (cd "$1" && xcodebuild -workspace Loupe.xcworkspace -scheme Loupe -configuration Debug -derivedDataPath $W/loupe-build build | tail -3)
fi
echo "Built into $W"
