#!/bin/sh
# Builds every app in this repo, installs it in /Applications and starts it.
# macOS 27 hides menu bar icons of apps running from anywhere else once Toolbox hides any icon.
# With arguments, only those folders: sh build.sh toolbox pulse
set -e
cd "$(dirname "$0")"
[ $# -gt 0 ] || set -- */
for dir in "$@"; do
    dir=${dir%/}
    [ -f "$dir/build.sh" ] || continue
    sh "$dir/build.sh"
    for app in "$dir"/*.app; do
        name=$(basename "$app")
        id=$(defaults read "$PWD/$app/Contents/Info" CFBundleIdentifier)
        # Quit politely, so Toolbox can undo a deafen.
        osascript -l JavaScript -e "ObjC.import('AppKit'); \$.NSRunningApplication.runningApplicationsWithBundleIdentifier('$id').js.forEach(a => a.terminate)" >/dev/null 2>&1 || true
        sleep 1
        rm -rf "/Applications/$name"
        mv "$app" /Applications/
        open "/Applications/$name"
    done
done
