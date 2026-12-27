// GNOME ignores Enter in an empty password field. After "Face recognized. Press Enter
// to confirm." this passes the empty answer on, and lets the Authenticate button do the
// same. Before the field appears, Cancel has the focus, so an early Enter would close
// the window; that Enter is ignored here (Esc still cancels). It decides nothing: /usr/local/libexec/x1c11-ir/face-or-finger checks the face.
import Clutter from 'gi://Clutter';
import GLib from 'gi://GLib';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';

const TEXT = 'Press Enter to confirm';     // CONFIRM_TEXT in face-or-finger.py

const ENTER = [Clutter.KEY_Return, Clutter.KEY_KP_Enter, Clutter.KEY_ISO_Enter];

export default class FaceConfirm extends Extension {
    enable() {
        if (this._attach())
            return;
        // At login GNOME may still be loading the part that shows the window.
        this._timer = GLib.timeout_add_seconds(GLib.PRIORITY_DEFAULT, 1, () => {
            if (!this._attach())
                return GLib.SOURCE_CONTINUE;
            this._timer = 0;
            return GLib.SOURCE_REMOVE;
        });
    }

    disable() {
        if (this._timer)
            GLib.source_remove(this._timer);
        this._timer = 0;
        if (this._id)
            this._agent.disconnect(this._id);
        this._id = 0;
        this._agent = null;
    }

    _attach() {
        this._agent = Main.componentManager._allComponents['polkitAgent'] ?? null;
        // GNOME's own handler runs first and creates the window.
        this._id = this._agent?.connect('initiate', () => this._extend(this._agent._currentDialog)) ?? 0;
        return this._id !== 0;
    }

    _extend(dialog) {
        if (!dialog)
            return;

        const entry = dialog._passwordEntry;
        const waiting = () => entry.visible && entry.reactive && entry.get_text() === '' &&
            dialog._infoMessageLabel.visible && dialog._infoMessageLabel.text.includes(TEXT);

        const confirm = () => {
            if (!waiting())
                return false;
            entry.reactive = false;
            dialog._okButton.reactive = false;
            dialog._session.response('');
            return true;
        };

        entry.clutter_text.connect('activate', confirm);
        entry.clutter_text.connect('key-focus-in', () => {
            if (waiting())
                dialog._okButton.reactive = true;
        });
        dialog.connect('captured-event', (_actor, event) => {
            const isKey = [Clutter.EventType.KEY_PRESS, Clutter.EventType.KEY_RELEASE].includes(event.type());
            return isKey && !entry.visible && ENTER.includes(event.get_key_symbol())
                ? Clutter.EVENT_STOP : Clutter.EVENT_PROPAGATE;
        });
        const original = dialog._onEntryActivate.bind(dialog);
        dialog._onEntryActivate = () => confirm() || original();    // used by the button
    }
}
