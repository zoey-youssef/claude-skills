#!/bin/sh
# Installs (or reinstalls) the LaunchAgent that runs `watch.py tick` every 180 s: it checks every
# watch, gates Linear, wakes the supervisor after a usage limit, and starts a Haiku deliverer only
# when there is something to send (watch.py's docstring). Log: ~/code/.supervisor/watch-job.log.
# Usage: install_watch_job.sh            (run it as ~/.claude/skills/orchestrate/install_watch_job.sh,
#        install_watch_job.sh --uninstall so the job follows the main checkout, not a worktree)
set -eu
LABEL=io.github.zoeyyoussef.supervisor.watch-job
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
SCRIPT=$(cd "$(dirname "$0")" && pwd)/watch.py
LOG="$HOME/code/.supervisor/watch-job.log"
if [ "${1:-}" = "--uninstall" ]; then
  launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
  rm -f "$PLIST"; echo "uninstalled $LABEL"; exit 0
fi
# Checks first, so a failed reinstall leaves the running job alone.
CLAUDE=$(command -v claude) || { echo "claude isn't on PATH" >&2; exit 1; }
GH=$(command -v gh) || { echo "gh isn't on PATH" >&2; exit 1; }
[ -e "$HOME/.claude/agents/deliverer.md" ] ||
  echo "warning: no ~/.claude/agents/deliverer.md, so deliveries will fail until it's linked" >&2
mkdir -p "$(dirname "$PLIST")" "$(dirname "$LOG")"
NEW=$(mktemp "${TMPDIR:-/tmp}/watch-job.XXXXXX")
trap 'rm -f "$NEW"' EXIT
cat > "$NEW" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>$LABEL</string>
<key>ProgramArguments</key><array><string>/usr/bin/python3</string><string>$SCRIPT</string><string>tick</string></array>
<key>EnvironmentVariables</key><dict><key>PATH</key><string>$(dirname "$CLAUDE"):$(dirname "$GH"):/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin</string></dict>
<key>StartInterval</key><integer>180</integer>
<key>RunAtLoad</key><true/>
<key>StandardOutPath</key><string>$LOG</string>
<key>StandardErrorPath</key><string>$LOG</string>
</dict></plist>
PL
plutil -lint -s "$NEW"
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
mv "$NEW" "$PLIST"
launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "installed $LABEL (every 180 s); log $LOG"
