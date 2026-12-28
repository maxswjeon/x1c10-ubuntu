#!/usr/bin/env bash
# Makes the right end of the taskbar (Dash to Panel) look like Windows:
#   ^ | picked tray icons | input language | Wi-Fi, sound, battery | clock
# The arrow and the two-line clock come from the small extension in
# taskbar-tray@local; the order is a setting of Dash to Panel.
#
#   bash taskbar-tray.sh         install, or update after a change
#   bash taskbar-tray.sh undo    remove it and restore the old order
#
# Log out and back in afterwards; only the order changes at once. If a new
# external monitor still shows the old order, run this again. No sudo needed.
# GNOME 50 only: after a GNOME upgrade, raise shell-version in metadata.json.
set -euo pipefail

action="${1:-install}"
[[ "$action" = install || "$action" = undo ]] || { echo "Usage: $0 [undo]" >&2; exit 1; }

here="$(dirname "$(realpath "$0")")"
uuid=taskbar-tray@local
extensions="$HOME/.local/share/gnome-shell/extensions"

rm -rf "${extensions:?}/$uuid"
if [ "$action" = install ]; then
  mkdir -p "$extensions"
  cp -r "$here/$uuid" "$extensions/"
  glib-compile-schemas --strict "$extensions/$uuid/schemas"
fi

python3 -I - "$action" "$uuid" "$extensions/dash-to-panel@jderose9.github.com/schemas" <<'PY'
import json, sys
from gi.repository import Gio

action, uuid, schemas = sys.argv[1:]
install = action == "install"

shell = Gio.Settings.new("org.gnome.shell")
enabled = [u for u in shell.get_strv("enabled-extensions") if u != uuid]
shell.set_strv("enabled-extensions", enabled + [uuid] if install else enabled)

source = Gio.SettingsSchemaSource.new_from_directory(schemas, Gio.SettingsSchemaSource.get_default(), False)
panel = Gio.Settings.new_full(source.lookup("org.gnome.shell.extensions.dash-to-panel", False), None, None)
positions = json.loads(panel.get_string("panel-element-positions"))

# Dash to Panel's own defaults, for monitors that have no order of their own yet.
default = [{"element": name, "visible": name != "activitiesButton", "position": side}
           for side, names in (("stackedTL", ("showAppsButton", "activitiesButton", "leftBox", "taskbar")),
                               ("stackedBR", ("centerBox", "rightBox", "dateMenu", "systemMenu", "desktopButton")))
           for name in names]
if install:
    for monitor in "012":
        positions.setdefault(monitor, default)

first, second = ("systemMenu", "dateMenu") if install else ("dateMenu", "systemMenu")
for monitor, items in positions.items():
    items = [dict(item) for item in items]
    names = [item["element"] for item in items]
    a, b = names.index(first), names.index(second)
    if a > b:
        items.insert(b, items.pop(a))
    positions[monitor] = items
panel.set_string("panel-element-positions", json.dumps(positions))
Gio.Settings.sync()
PY

echo "Done. Log out and back in to finish."
