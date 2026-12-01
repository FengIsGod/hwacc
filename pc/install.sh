#!/usr/bin/env bash
# Install yt4k for the current user: symlink into ~/.local/bin and create a yt-dlp config template.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$HOME/.local/bin"
ln -sf "$here/yt4k" "$HOME/.local/bin/yt4k"
echo "installed: ~/.local/bin/yt4k -> $here/yt4k"

conf="$HOME/.config/yt4k/yt-dlp.conf"
if [ ! -e "$conf" ]; then
  mkdir -p "$(dirname "$conf")"
  cat > "$conf" <<'CONF'
# Options yt4k passes to yt-dlp (one per line, like a yt-dlp config file).
# YouTube usually needs your signed-in browser's cookies:
#--cookies-from-browser firefox
# Recent yt-dlp needs a JavaScript runtime for YouTube:
#--js-runtimes deno
# Do NOT force player_client=web_safari here: it only returns H.264, no AV1.
CONF
  echo "created: $conf (edit it to add your cookie options)"
fi
