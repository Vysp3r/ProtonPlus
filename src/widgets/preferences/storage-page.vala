namespace ProtonPlus.Widgets.Preferences {
    internal class StoragePage : Adw.PreferencesPage {
        private Services.ToolStorage storage;
        private Gee.List<Services.ToolCollection> collections;
        private Adw.ActionRow folder_row;
        private Adw.ActionRow default_row;

        public StoragePage (Gee.LinkedList<Models.Launcher> launchers, Services.ToolStorage? storage) {
            Object (title: _("Storage"), name: "storage", icon_name: "drive-harddisk-symbolic");
            this.storage = storage ?? Services.ToolStorage.instance;
            collections = Services.ToolStorage.collections_for (launchers);
            var group = new Adw.PreferencesGroup ();
            add (group);
            folder_row = new Adw.ActionRow () {
                title = _("Compatibility tool storage folder"), activatable = true
            };
            folder_row.add_suffix (new Gtk.Image.from_icon_name ("folder-open-symbolic"));
            folder_row.activated.connect (() => pick_folder.begin ());
            group.add (folder_row);

            default_row = new Adw.ActionRow () {
                title = _("Use default storage"), activatable = true
            };
            default_row.add_suffix (new Gtk.Image.from_icon_name ("edit-undo-symbolic"));
            default_row.activated.connect (() => set_folder.begin (null));
            group.add (default_row);

            var move = new Adw.ActionRow () {
                title = _("Move installed tools…"), activatable = true
            };
            move.add_suffix (new Gtk.Image.from_icon_name ("go-next-symbolic"));
            move.activated.connect (() => new StorageMoveDialog (this.storage, collections).present_review.begin (this));
            group.add (move);
            map.connect (() => set_folder.begin (null, false));
        }

        private async void pick_folder () {
            var picker = new Gtk.FileDialog () { title = _("Compatibility tool storage folder") };
            try {
                var file = yield picker.select_folder (get_root () as Gtk.Window, null);
                var path = file.get_path ();
                if (path != null && get_mapped ())
                    yield set_folder (path);
            } catch (Error e) {
                if (!(e is Gtk.DialogError.DISMISSED) && get_mapped ())
                    StorageMoveDialog.show_error (this, e.message);
            }
        }

        private async void set_folder (string? path, bool save = true) {
            Error? failure = null;
            string? preferred = null;
            if (save) {
                folder_row.sensitive = false;
                default_row.sensitive = false;
            }
            SourceFunc resume = set_folder.callback;
            new Thread<void> ("storage-preferences", () => {
                try {
                    if (save)
                        storage.set_preferred_folder (path);
                    preferred = storage.preferred_folder ();
                } catch (Error e) {
                    failure = e;
                }
                Idle.add ((owned) resume);
            });
            yield;
            if (preferred != null)
                folder_row.subtitle = Markup.escape_text (preferred);
            if (!save && failure == null)
                return;
            folder_row.sensitive = true;
            default_row.sensitive = true;
            if (!get_mapped ())
                return;
            if (failure != null) {
                StorageMoveDialog.show_error (this, failure.message);
                return;
            }
            storage.changed ();
            if (path != null)
                return;
            try {
                var review = yield storage.review (collections, storage.default_folder);
                if (get_mapped () && review.any_match ((item) => item.unavailable))
                    new StorageMoveDialog (storage, collections).present_review.begin (this);
            } catch (Error e) {
                if (get_mapped ())
                    StorageMoveDialog.show_error (this, e.message);
            }
        }
    }

    internal class StorageMoveDialog : Adw.AlertDialog {
        private Services.ToolStorage storage;
        private Gee.List<Services.ToolCollection> collections;
        private Gee.Map<Services.ToolStorageReview, Gtk.CheckButton> choices =
            new Gee.HashMap<Services.ToolStorageReview, Gtk.CheckButton> ();
        private Gtk.CheckButton mixed_consent;
        private bool working;

        public StorageMoveDialog (Services.ToolStorage storage, Gee.List<Services.ToolCollection> collections) {
            Object (heading: _("Move installed tools"), body: _("Checking storage…"));
            this.storage = storage;
            this.collections = collections;
            add_response ("cancel", _("Cancel"));
            add_response ("apply", _("Apply selected"));
            set_response_enabled ("apply", false);
            set_response_appearance ("apply", Adw.ResponseAppearance.SUGGESTED);
            close_response = "cancel";
            can_close = false;
        }

        public static void show_error (Gtk.Widget parent, string message) {
            var dialog = new Adw.AlertDialog (_("Compatibility tool storage"), message);
            dialog.add_response ("close", _("Close"));
            dialog.close_response = "close";
            present_at (dialog, parent);
        }

        private static void present_at (Adw.Dialog dialog, Gtk.Widget parent) {
            var window = Window.resolve_controller_window (parent);
            if (window != null)
                window.present_controller_dialog (dialog, parent);
            else
                dialog.present (parent);
        }

        public async void present_review (Gtk.Widget parent) {
            present_at (this, parent);
            try {
                string folder = "";
                string space = "";
                Error? failure = null;
                SourceFunc resume = present_review.callback;
                new Thread<void> ("storage-space", () => {
                    try {
                        folder = storage.preferred_folder ();
                        space = storage.space_for (folder);
                    } catch (Error e) {
                        failure = e;
                    }
                    Idle.add ((owned) resume);
                });
                yield;
                if (failure != null)
                    throw (owned) failure;
                yield storage.recover_interrupted (collections);
                var review = yield storage.review (collections, folder);
                if (!get_mapped ())
                    return;
                populate (review, folder, space);
                can_close = true;
                string response = yield choose (parent, null);
                if (response == "apply" && parent.get_root () != null)
                    yield apply (parent);
            } catch (Error e) {
                force_close ();
                if (parent.get_mapped ())
                    show_error (parent, e.message);
            }
        }

        private void populate (Gee.List<Services.ToolStorageReview> review, string folder, string space) {
            body = _("Destination folder: %s\nAvailable space: %s").printf (folder, space);
            if (review.is_empty) {
                body += "\n\n" + _("No installed collections are eligible to move.");
                return;
            }
            var content = new Gtk.Box (Gtk.Orientation.VERTICAL, 10);
            foreach (var item in review) {
                var title = item.collection.title ();
                if (item.unavailable)
                    title = _("Recover %s in default storage").printf (title);
                if (item.pending_reinstall && !item.eligible)
                    title = _("Reinstall recorded tools for %s").printf (title);
                var check = new Gtk.CheckButton.with_label (title);
                check.sensitive = item.conflict == null && (item.unavailable ?
                    folder == storage.default_folder : item.eligible || item.pending_reinstall);
                var details = _("Source: %s\nDestination: %s").printf (item.source, item.destination);
                if (item.unavailable)
                    details += "\n" + _("Storage unavailable");
                if (item.unavailable && folder != storage.default_folder)
                    details += "\n" + _("Choose Use default storage to recover this collection.");
                if (item.mixed)
                    details += "\n" + _("Contains tools or files outside ProtonPlus inventory.");
                if (item.conflict != null)
                    details += "\n" + item.conflict;
                var label = new Gtk.Label (details) { wrap = true, xalign = 0, selectable = true, margin_start = 22 };
                content.append (check);
                content.append (label);
                choices.set (item, check);
                check.toggled.connect (update_response);
            }
            mixed_consent = new Gtk.CheckButton.with_label (_("Move the entire collection, including unmanaged files"));
            mixed_consent.visible = review.any_match ((item) => item.eligible && item.mixed && item.conflict == null);
            mixed_consent.toggled.connect (update_response);
            content.append (mixed_consent);
            extra_child = new Gtk.ScrolledWindow () {
                child = content, min_content_height = 140, max_content_height = 330,
                propagate_natural_height = true, hscrollbar_policy = Gtk.PolicyType.NEVER
            };
        }

        private void update_response () {
            var selected = false;
            var consent = true;
            foreach (var entry in choices.entries) {
                if (!entry.value.active)
                    continue;
                selected = true;
                if (entry.key.mixed && !mixed_consent.active)
                    consent = false;
            }
            set_response_enabled ("apply", selected && consent);
        }

        private async void apply (Gtk.Widget parent) {
            if (working)
                return;
            working = true;
            var progress = new Adw.AlertDialog (_("Moving compatibility tools…"),
                _("Keep ProtonPlus open until the selected collections are ready."));
            progress.can_close = false;
            var spinner = new Adw.Spinner ();
            progress.extra_child = spinner;
            present_at (progress, parent);
            var recovered = new Gee.ArrayList<Services.ToolCollection> ();
            var failures = new Gee.ArrayList<string> ();
            foreach (var entry in choices.entries) {
                if (!entry.value.active)
                    continue;
                var item = entry.key;
                if (item.pending_reinstall && !item.eligible) {
                    recovered.add (item.collection);
                    continue;
                }
                try {
                    yield storage.relocate (item, mixed_consent.active, item.unavailable,
                        Services.InstallationService.instance);
                    if (item.unavailable)
                        recovered.add (item.collection);
                } catch (Error e) {
                    failures.add (_("%s — %s").printf (item.collection.title (), e.message));
                }
            }
            progress.force_close ();
            if (!parent.get_mapped ())
                return;
            if (!failures.is_empty)
                show_error (parent, string.joinv ("\n", failures.to_array ()));
            foreach (var collection in recovered) {
                if (!parent.get_mapped ())
                    return;
                yield offer_reinstall (parent, collection);
            }
        }

        private async void offer_reinstall (Gtk.Widget parent, Services.ToolCollection collection) {
            var cancellable = new Cancellable ();
            try {
                var names = yield storage.reinstall (collection, Services.InstallationService.instance, cancellable, false);
                if (names.length == 0 || !parent.get_mapped ())
                    return;
                var dialog = new Adw.AlertDialog (_("Reinstall recorded tools?"), string.joinv ("\n", names));
                dialog.add_response ("later", _("Close"));
                dialog.add_response ("reinstall", _("Reinstall"));
                dialog.set_response_appearance ("reinstall", Adw.ResponseAppearance.SUGGESTED);
                dialog.close_response = "later";
                present_at (dialog, parent);
                if ((yield dialog.choose (parent, null)) != "reinstall" || parent.get_root () == null)
                    return;
                var progress = new Adw.AlertDialog (_("Reinstalling compatibility tools…"), collection.title ());
                progress.extra_child = new Adw.Spinner ();
                progress.add_response ("cancel", _("Stop after the current tool"));
                progress.response.connect (() => cancellable.cancel ());
                present_at (progress, parent);
                try {
                    var results = yield storage.reinstall (collection, Services.InstallationService.instance, cancellable);
                    if (parent.get_mapped () && results.length > 0)
                        show_error (parent, string.joinv ("\n", results));
                } finally {
                    progress.force_close ();
                }
            } catch (Error e) {
                if (!(e is IOError.CANCELLED) && parent.get_mapped ())
                    show_error (parent, e.message);
            }
        }
    }
}
