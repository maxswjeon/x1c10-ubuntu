#!/usr/bin/env bash
# Sets the left/right padding of the icon inside open-window entries of the
# Dash to Panel extension. It has no setting for this, so this edits its code.
#
#   ./dash-to-panel-icon-padding.sh        apply the default (2 px)
#   ./dash-to-panel-icon-padding.sh 0      tighter; any number of px works
#   ./dash-to-panel-icon-padding.sh undo   restore the original code
#
# The extension adds a fixed 4 px on each side on top of this value.
# Log out and back in afterwards. Run it again if an extension update undoes it.
# No sudo needed.
set -euo pipefail

value="${1:-2}"
if [[ "$value" != undo && ! "$value" =~ ^[0-9]{1,2}$ ]]; then
  echo "Usage: $0 [pixels|undo]" >&2
  exit 1
fi

ext="${DTP_DIR:-$HOME/.local/share/gnome-shell/extensions/dash-to-panel@jderose9.github.com}"

python3 -I - "$ext/appIcons.js" "$value" <<'PY'
import os, re, sys

path, value = sys.argv[1:]
source = open(path, encoding="utf-8").read()

original = "this._iconContainer.set_style('padding: ' + padding + 'px;')"
patched = (
    "this._iconContainer.set_style("
    "'padding: ' + padding + 'px' + (this.window && !vertical ? ' %spx' : '') + ';')"
)
pattern = re.escape(original) + "|" + re.escape(patched).replace("%s", r"\d+")

wanted = original if value == "undo" else patched % value
result, count = re.subn(pattern, lambda _: wanted, source)
if count != 1:
    sys.exit(f"Expected 1 matching line in {path}, found {count}. "
             "The extension's code has changed; nothing was edited.")

if result == source:
    print("Already set, nothing to change.")
else:
    temporary = path + ".tmp"
    with open(temporary, "w", encoding="utf-8") as f:
        f.write(result)
    os.replace(temporary, path)
    print("Done. Log out and back in to see it.")
PY
