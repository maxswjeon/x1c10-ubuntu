// Two changes to the taskbar, both modelled on Windows:
//  - tray icons that are not pinned move into a small window behind an arrow
//  - the clock shows AM/PM hh:mm:ss above YYYY-MM-DD
// The tray icons themselves come from Ubuntu's AppIndicators extension. This only
// moves its buttons, so clicks and menus work the same in both places.
import Clutter from 'gi://Clutter';
import GLib from 'gi://GLib';
import GnomeDesktop from 'gi://GnomeDesktop';
import GObject from 'gi://GObject';
import Meta from 'gi://Meta';
import St from 'gi://St';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import * as PanelMenu from 'resource:///org/gnome/shell/ui/panelMenu.js';
import * as PopupMenu from 'resource:///org/gnome/shell/ui/popupMenu.js';
import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';

const COLUMNS = 5;
const NAMES = {'explorer.exe': 'KakaoTalk (Wine)', 'livepatch': 'Ubuntu Livepatch'};

// A name that stays the same after the app restarts.
function keyOf(button) {
    const item = button._indicator;
    if (!item)
        return button.icon?.wm_class || 'unknown';      // old X11 tray icon

    const name = (item.id ?? '').replace(/_status_icon_\d+$/, '');
    // Older Electron apps are all called "chrome".
    return name && name !== 'chrome' ? name : button.accessible_name || name || 'unknown';
}

function trayButtons() {
    return Object.entries(Main.panel.statusArea)
        .filter(([role, button]) => button && role.startsWith('appindicator-'))
        .map(([, button]) => button);
}

const TrayOverflow = GObject.registerClass(
class TrayOverflow extends PanelMenu.Button {
    _init(settings) {
        super._init(0.5, 'Hidden tray icons');
        this._settings = settings;
        this._known = new Set();
        this._cells = [];
        this._syncId = 0;
        this._lastPress = 0;

        this.add_child(new St.Icon({icon_name: 'pan-up-symbolic', style_class: 'system-status-icon'}));

        this._gridLayout = new Clutter.GridLayout();
        this._grid = new St.Widget({
            style_class: 'tray-overflow-grid',
            layout_manager: this._gridLayout,
            x_align: Clutter.ActorAlign.CENTER,
        });
        this.menu.box.add_style_class_name('tray-overflow-menu');
        this.menu.box.add_child(this._grid);

        this._choices = new PopupMenu.PopupSubMenuMenuItem('Always show in taskbar');
        this.menu.addMenuItem(this._choices);

        Main.panel.addToStatusArea('taskbar-tray', this, 0, 'right');

        // A tray icon's own menu opens on top of this one. The panel allows a single open
        // menu, so this one gets a manager of its own.
        Main.panel.menuManager.removeMenu(this.menu);
        this._manager = new PopupMenu.PopupMenuManager(this);
        this._manager.addMenu(this.menu);

        Main.panel._rightBox.connectObject('child-added', () => this._queueSync(), this);
        this._settings.connectObject('changed::pinned', () => this._queueSync(), this);
        this._queueSync();
    }

    _queueSync() {
        this._syncId ||= global.compositor.get_laters().add(Meta.LaterType.BEFORE_REDRAW, () => {
            this._syncId = 0;
            this._sync();
            return GLib.SOURCE_REMOVE;
        });
    }

    _sync() {
        const buttons = trayButtons();
        buttons.filter(b => !this._known.has(b)).forEach(b => this._watch(b));

        // An app that is still starting has no name yet and is not visible.
        const visible = buttons.filter(b => b.visible);
        const pinned = this._settings.get_strv('pinned');
        const shown = visible.filter(b => pinned.includes(keyOf(b)))
            .sort((a, b) => pinned.indexOf(keyOf(a)) - pinned.indexOf(keyOf(b)));
        const hidden = visible.filter(b => !shown.includes(b))
            .sort((a, b) => keyOf(a).localeCompare(keyOf(b)));

        this._cells.filter(b => this._known.has(b) && !hidden.includes(b)).forEach(b => this._toPanel(b));
        if (hidden.length !== this._cells.length || hidden.some((b, i) => b !== this._cells[i]))
            this._fillGrid(hidden);

        const box = Main.panel._rightBox;
        [this, ...shown].forEach((b, i) => {
            if (b.container.get_parent() === box && box.get_child_at_index(i) !== b.container)
                box.set_child_at_index(b.container, i);
        });

        this._fillChoices(visible, pinned);
        this.visible = visible.length > 0;
    }

    _watch(button) {
        this._known.add(button);
        button.connectObject(
            'notify::visible', () => this._queueSync(),
            'button-press-event', (_b, event) => this._onPress(button, event),
            'button-release-event', () => this._onRelease(button),
            'destroy', () => {
                this._known.delete(button);
                this._queueSync();
            }, this);
        button.menu.connectObject('open-state-changed', (_menu, open) => {
            if (!open)
                this._onIconMenuClosed(button);
        }, this);
    }

    _toPanel(button) {
        button.container.get_parent()?.remove_child(button.container);
        button.container.remove_style_class_name('tray-overflow-cell');
        const child = button.get_first_child();
        if (child)
            child.x_align = Clutter.ActorAlign.FILL;
        Main.panel._rightBox.add_child(button.container);
    }

    _fillGrid(buttons) {
        this._grid.remove_all_children();
        buttons.forEach((button, i) => {
            button.container.get_parent()?.remove_child(button.container);
            button.container.add_style_class_name('tray-overflow-cell');
            const child = button.get_first_child();
            if (child)
                child.x_align = Clutter.ActorAlign.CENTER;
            this._gridLayout.attach(button.container, i % COLUMNS, Math.floor(i / COLUMNS), 1, 1);
        });
        this._cells = buttons;
        this._grid.visible = buttons.length > 0;
    }

    _fillChoices(visible, pinned) {
        const keys = [...new Set(visible.map(keyOf))].sort((a, b) => a.localeCompare(b));
        if (keys.join('\n') !== this._choiceKeys) {
            this._choiceKeys = keys.join('\n');
            this._choices.menu.removeAll();
            this._switches = new Map();
            for (const key of keys) {
                const item = new PopupMenu.PopupSwitchMenuItem(NAMES[key] ?? key, false);
                item.activate = () => item.toggle();        // keep the window open
                item.connect('toggled', (_item, on) => {
                    const rest = this._settings.get_strv('pinned').filter(k => k !== key);
                    this._settings.set_strv('pinned', on ? [...rest, key] : rest);
                });
                this._choices.menu.addMenuItem(item);
                this._switches.set(key, item);
            }
        }
        this._switches?.forEach((item, key) => item.setToggleState(pinned.includes(key)));
    }

    // This window takes all mouse input while it is open, so it has to close when a click
    // goes to the app instead of opening a menu here: a double or middle click, or any
    // click on an old X11 icon.
    _onPress(button, event) {
        if (!this._cells.includes(button) || !button._indicator)
            return Clutter.EVENT_PROPAGATE;

        const time = event.get_time();
        const double = event.get_button() === Clutter.BUTTON_PRIMARY &&
            time - this._lastPress < Clutter.Settings.get_default().doubleClickTime;
        this._lastPress = time;
        if (double || event.get_button() === Clutter.BUTTON_MIDDLE)
            this._closeSoon();
        return Clutter.EVENT_PROPAGATE;
    }

    _onRelease(button) {
        if (this._cells.includes(button) && !button._indicator)
            this._closeSoon();
        return Clutter.EVENT_PROPAGATE;
    }

    _closeSoon() {
        this._closeId ||= GLib.idle_add(GLib.PRIORITY_DEFAULT, () => {
            this._closeId = 0;
            this.menu.close();
            return GLib.SOURCE_REMOVE;
        });
    }

    _onIconMenuClosed(button) {
        const next = Main.panel.menuManager.activeMenu?.sourceActor;
        if (this._cells.includes(button) && !(next && next !== button && this._cells.includes(next)))
            this.menu.close();
    }

    // Call this before destroy(). It must not happen in _onDestroy, which also runs when
    // GNOME shuts down: adding to the panel while it is being destroyed crashes GNOME.
    restoreIcons() {
        this._cells.filter(button => this._known.has(button)).forEach(button => this._toPanel(button));
        this._cells = [];
    }

    _onDestroy() {
        if (this._syncId)
            global.compositor.get_laters().remove(this._syncId);
        if (this._closeId)
            GLib.source_remove(this._closeId);
        this._syncId = this._closeId = 0;

        Main.panel._rightBox.disconnectObject(this);
        this._settings.disconnectObject(this);
        for (const button of this._known) {
            button.disconnectObject(this);
            button.menu.disconnectObject(this);
        }
        this._known.clear();
        this._cells = [];
        super._onDestroy();
    }
});

class TwoLineClock {
    constructor() {
        this._labels = new Map();
        this._clock = new GnomeDesktop.WallClock({force_seconds: true});
        this._clock.connectObject('notify::clock', () => this._update(), this);

        // Dash to Panel makes a second clock for every extra monitor.
        this._dtp = global.dashToPanel;
        this._dtp?.connectObject?.('panels-created', () => this._attachAll(), this);
        this._attachAll();
    }

    _attachAll() {
        this._attach(Main.panel.statusArea.dateMenu);
        this._dtp?.panels?.forEach(panel => this._attach(panel.statusArea?.dateMenu));
        this._update();
    }

    _attach(dateMenu) {
        const original = dateMenu?._clockDisplay;
        if (!original || this._labels.has(original))
            return;

        const label = new St.Label({
            style_class: 'clock two-line-clock',
            y_align: Clutter.ActorAlign.CENTER,
        });
        original.get_parent().insert_child_above(label, original);
        original.hide();
        dateMenu.label_actor = label;
        original.connectObject('destroy', () => this._labels.delete(original), this);
        this._labels.set(original, {label, dateMenu});
    }

    _update() {
        const now = GLib.DateTime.new_now(this._clock.timezone);
        const half = now.get_hour() < 12 ? 'AM' : 'PM';
        const text = `${half} ${now.format('%I:%M:%S')}\n${now.format('%Y-%m-%d')}`;
        this._labels.forEach(({label}) => (label.text = text));
    }

    destroy() {
        this._clock.disconnectObject(this);
        this._dtp?.disconnectObject?.(this);
        this._labels.forEach(({label, dateMenu}, original) => {
            original.disconnectObject(this);
            dateMenu.label_actor = original;
            label.destroy();
            original.show();
        });
        this._labels.clear();
    }
}

export default class TaskbarTray extends Extension {
    enable() {
        this._clock = new TwoLineClock();
        this._overflow = new TrayOverflow(this.getSettings());
    }

    disable() {
        this._overflow.restoreIcons();
        this._overflow.destroy();
        this._overflow = null;
        this._clock.destroy();
        this._clock = null;
    }
}
