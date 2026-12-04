#!/bin/bash
# launch.sh [campagne|zombies|multi] [BO2_X=…] — THE launcher of the three modes, each at its main menu.
# The game's menus switch from one mode to another (CAMPAIGN / ZOMBIES / MULTIPLAYER -> ShellExecuteA("steam://run/…")):
# the runtime's relay (bo2_relais_jeu) waits for the current game to end, then calls this script back with that mode.
#   BO2_NAME: player name on screen (default: the profile's).
#   BO2_GAMEMODE (the settings file, or the caller's environment): the mode the app opens on when this script
#   gets none — campaign, multiplayer or zombies. The relay always names its mode: its switches are not affected.
# The relay only passes on BO2_NAME and MTL_HUD_ENABLED: the rest of one game's environment does not
# suit the other (P-Z-NATIF-16j: the campaign stayed black with the Zombies environment).
cd "$(dirname "$0")/.." || exit 1
exec >> "$HOME/Library/Logs/BlackOpsII.log" 2>&1   # the relay discards its output: a launcher refusal shows up here
echo "--- $(date +%H:%M:%S) launch.sh $*"
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"   # launched by Finder (.app): minimal PATH, no python3
# Launched by Finder, the game only gets 256 open files (launchctl limit maxfiles) and holds ~290 of them at the
# menu: BO2_SHOT captures "FAILED", silent relay to another mode (Too many open files, 10/24). The terminal gives 1 M.
ulimit -n "$(/usr/sbin/sysctl -n kern.maxfilesperproc)" 2>/dev/null || ulimit -n 10240
echo "open files: $(ulimit -n) max"
# The player's settings (~/.bo2-native/env, one NAME=value per line, e.g. BO2_RENDER=1920x1200): read here, the
# common path of every launch, so the app's double-click and the relay's menu mode switches both see them. The
# bundle is read-only (its signature holds), the file is the player's. A variable already in the caller's
# environment (the terminal) wins over the file. A template appears once, so the setting is discoverable.
E="$HOME/.bo2-native/env"
if [ ! -f "$E" ]; then mkdir -p "$HOME/.bo2-native" && printf '# Black Ops II settings: one NAME=value per line, read at every launch.\n# BO2_RENDER=1920x1200 — 16:10 render resolution instead of the 16:9 default.\n# BO2_GAMEMODE=campaign — the mode the app opens on: campaign, multiplayer or zombies.\n' > "$E" 2>/dev/null; fi
if [ -f "$E" ]; then
  while IFS='=' read -r k v; do
    case "$k" in ''|'#'*|*[!A-Za-z0-9_]*) continue ;; esac   # empty, comment or not a name: skip
    case "$k" in [0-9]*) continue ;; esac
    [ -z "${!k+x}" ] && export "$k=$v"
  done < "$E"
fi
# The mode: the terminal and the relay name it ($1); the app's bundle gives none, and the player's choice
# BO2_GAMEMODE decides (settings file, or the caller's environment), the campaign otherwise. The English
# names are accepted alongside launch.sh's. An unknown value is refused aloud and falls back to the
# campaign, never half supported — like BO2_RENDER's unknown values.
MODE=${1:-${BO2_GAMEMODE:-campagne}}; shift
case "$MODE" in
  campaign|campagne) MODE=campagne ;;
  multiplayer|multi) MODE=multi ;;
  zombies|zm)        MODE=zombies ;;
  *) echo "unknown mode: \"$MODE\" (campaign, multiplayer, zombies): campaign" >&2; MODE=campagne ;;
esac
NOM=${BO2_NAME:+BO2_NAME=$BO2_NAME}
case "$MODE:${BO2_PANNEAU:-0}" in
  campagne:*) exec scripts/play_steam.sh sp ${NOM:+"$NOM"} "$@" ;;
  zombies:*)  set -- BO2_SPLIT=1 "$@"   # split screen armed; a second pad joins player 2 in the lobby
              exec scripts/play_steam.sh zm ${NOM:+"$NOM"} "$@" ;;
  multi:*)    exec scripts/play_steam.sh mp ${NOM:+"$NOM"} "$@" ;;
  *) echo "unknown mode: $MODE (campagne, zombies or multi)" >&2; exit 2 ;;
esac
