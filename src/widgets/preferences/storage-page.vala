namespace ProtonPlus.Widgets.Preferences {
    internal class StoragePage : Adw.PreferencesPage {
        private Services.ToolStorage storage;
        private Gee.List<Services.ToolCollection> collections;
        private Adw.ActionRow folder_row;
        private Gtk.Button choose_button;
        private Gtk.Button default_button;
        private bool loading_folder;

        public StoragePage (Gee.LinkedList<Models.Launcher> launchers, Services.ToolStorage? storage) {
            Object (title: _("Storage"), name: "storage", icon_name: "drive-harddisk-symbolic");
            this.storage = storage ?? Services.ToolStorage.instance;
            collections = Services.ToolStorage.collections_for (launchers);
            var group = new Adw.PreferencesGroup ();
            add (group);
            folder_row = new Adw.ActionRow () {
                title = _("Tool storage folder"), title_lines = 2, subtitle_lines = 2
            };
            choose_button = new Gtk.Button.with_label (_("Choose…"));
            choose_button.clicked.connect (() => pick_folder.begin ());
            folder_row.activatable_widget = choose_button;

            default_button = new Gtk.Button.with_label (_("Use default")) {
                visible = false, css_classes = { "flat" }
            };
            default_button.clicked.connect (() => set_folder.begin (null));

            var actions = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6) { valign = Gtk.Align.CENTER };
            actions.append (default_button);
            actions.append (choose_button);
            folder_row.add_suffix (actions);
            group.add (folder_row);

            var move = new Adw.ActionRow () {
                title = _("Move installed tools…"),
                subtitle = _("Move existing tools without downloading them again."),
                activatable = true
            };
            move.add_suffix (new Gtk.Image.from_icon_name ("go-next-symbolic"));
            move.activated.connect (() => new StorageMoveDialog (this.storage, collections).present_review.begin (this));
            group.add (move);
            map.connect (() => set_folder.begin (null, false));
        }

        private async void pick_folder () {
            var picker = new Gtk.FileDialog () { title = _("Tool storage folder") };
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
            if (loading_folder)
                return;
            loading_folder = true;
            choose_button.sensitive = false;
            default_button.sensitive = false;
            Error? failure = null;
            string? preferred = null;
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
            loading_folder = false;
            choose_button.sensitive = true;
            default_button.sensitive = true;
            if (preferred != null) {
                folder_row.subtitle = Markup.escape_text (preferred);
                default_button.visible = preferred != storage.default_folder;
            }
            if (!save && failure == null)
                return;
            if (!get_mapped ())
                return;
            if (failure != null) {
                StorageMoveDialog.show_error (this, failure.message);
                return;
            }
            storage.changed ();
            if (path != null)
                return;
            choose_button.grab_focus ();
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

    internal class StorageMoveDialog : Adw.Dialog {
        private Services.ToolStorage storage;
        private Gee.List<Services.ToolCollection> collections;
        private Gee.Map<Services.ToolStorageReview, Gtk.CheckButton> choices =
            new Gee.HashMap<Services.ToolStorageReview, Gtk.CheckButton> ();
        private Gee.List<Services.ToolStorageReview> review_order = new Gee.ArrayList<Services.ToolStorageReview> ();
        private Gtk.Label storage_summary;
        private string destination_summary;
        private Gtk.Box collection_rows;
        private Gtk.CheckButton mixed_consent;
        private Gtk.Label sharing_summary;
        private Gtk.Button apply_button;
        private bool working;

        public StorageMoveDialog (Services.ToolStorage storage, Gee.List<Services.ToolCollection> collections) {
            Object (title: _("Move installed tools"), content_width: 680, content_height: 590,
                width_request: 300, height_request: 360);
            this.storage = storage;
            this.collections = collections;

            storage_summary = wrapped_label (_("Checking storage…"));
            storage_summary.margin_start = 24;
            storage_summary.margin_end = 24;
            storage_summary.margin_top = 14;
            storage_summary.margin_bottom = 14;
            collection_rows = new Gtk.Box (Gtk.Orientation.VERTICAL, 0) {
                margin_start = 24, margin_end = 24, margin_top = 4, margin_bottom = 12
            };
            var scroller = new Gtk.ScrolledWindow () {
                child = collection_rows, vexpand = true, hscrollbar_policy = Gtk.PolicyType.NEVER
            };
            var body = new Gtk.Box (Gtk.Orientation.VERTICAL, 0);
            body.append (storage_summary);
            body.append (new Gtk.Separator (Gtk.Orientation.HORIZONTAL));
            body.append (scroller);

            var footer = new Gtk.Box (Gtk.Orientation.VERTICAL, 10) {
                margin_start = 24, margin_end = 24, margin_top = 12, margin_bottom = 12
            };
            mixed_consent = new Gtk.CheckButton () {
                child = wrapped_label (_("Include unmanaged files in the selected collections")),
                visible = false
            };
            mixed_consent.toggled.connect (update_response);
            footer.append (mixed_consent);
            sharing_summary = wrapped_label ("");
            sharing_summary.visible = false;
            footer.append (sharing_summary);

            var cancel_button = new Gtk.Button.with_label (_("Cancel"));
            cancel_button.clicked.connect (() => close ());
            apply_button = new Gtk.Button.with_label (_("Move collections")) {
                sensitive = false, css_classes = { "suggested-action" }
            };
            var actions = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 8) { halign = Gtk.Align.END };
            actions.append (cancel_button);
            actions.append (apply_button);
            footer.append (actions);

            var toolbar = new Adw.ToolbarView () { content = body, bottom_bar_style = Adw.ToolbarStyle.RAISED };
            toolbar.add_top_bar (new Adw.HeaderBar () { show_end_title_buttons = false });
            toolbar.add_bottom_bar (footer);
            child = toolbar;
            set_focus (cancel_button);
            set_default_widget (apply_button);

            var narrow = new Adw.Breakpoint (new Adw.BreakpointCondition.length (
                Adw.BreakpointConditionLengthType.MAX_WIDTH, 400, Adw.LengthUnit.PX
            ));
            narrow.add_setter (actions, "orientation", Gtk.Orientation.VERTICAL);
            narrow.add_setter (actions, "halign", Gtk.Align.FILL);
            add_breakpoint ((owned) narrow);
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

        public async void present_review (Gtk.Widget parent, Gee.Set<string>? retry = null) {
            var opener = WeakRef (parent);
            apply_button.clicked.connect (() => {
                var widget = opener.get () as Gtk.Widget;
                if (widget?.get_root () != null && close ())
                    apply.begin (widget);
            });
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
                var review = yield storage.review (collections, folder, true);
                if (!get_mapped ())
                    return;
                populate (review, folder, space, retry);
            } catch (Error e) {
                if (!get_mapped ())
                    return;
                force_close ();
                if (parent.get_root () != null)
                    show_error (parent, e.message);
            }
        }

        private void populate (Gee.List<Services.ToolStorageReview> review, string folder, string space,
            Gee.Set<string>? retry) {
            destination_summary = _("Destination folder: %s\nAvailable space: %s").printf (folder, space);
            foreach (var item in review) {
                if (retry != null && !retry.contains (item.collection.id))
                    continue;
                if (!review_order.is_empty)
                    collection_rows.append (new Gtk.Separator (Gtk.Orientation.HORIZONTAL));
                review_order.add (item);
                collection_rows.append (collection_row (item, folder));
                var choice = choices.get (item);
                if (retry != null && choice.sensitive)
                    choice.active = true;
            }
            if (review_order.is_empty) {
                collection_rows.append (new Adw.StatusPage () {
                    title = _("No installed collections are eligible to move."),
                    vexpand = true
                });
            }
            update_response ();
        }

        private static Gtk.Label wrapped_label (string text) {
            return new Gtk.Label (text) {
                wrap = true, wrap_mode = Pango.WrapMode.WORD_CHAR, xalign = 0
            };
        }

        private Gtk.Widget collection_row (Services.ToolStorageReview item, string folder) {
            var row = new Gtk.Box (Gtk.Orientation.VERTICAL, 4) { margin_top = 8, margin_bottom = 8 };
            var heading = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 12);
            row.append (heading);
            var check = new Gtk.CheckButton () {
                child = wrapped_label (item.collection.title ()), hexpand = true,
                sensitive = item.conflict == null && (item.unavailable ?
                    folder == storage.default_folder : item.eligible || item.pending_reinstall)
            };
            heading.append (check);
            var summary = new Gtk.Box (Gtk.Orientation.VERTICAL, 2) { margin_start = 24 };
            row.append (summary);

            var recorded_only = item.unavailable || (item.pending_reinstall && !item.eligible);
            var count = recorded_only ? item.recorded_build_count : item.build_count;
            var count_label = wrapped_label (recorded_only
                ? ngettext ("%d recorded build", "%d recorded builds", count).printf (count)
                : ngettext ("%d build", "%d builds", count).printf (count));
            count_label.add_css_class ("dim-label");
            count_label.xalign = 1;
            heading.append (count_label);
            if (item.unavailable) {
                summary.append (wrapped_label (_("Storage unavailable")));
                if (folder != storage.default_folder)
                    summary.append (wrapped_label (_("Choose Use default in Storage preferences to recover this collection.")));
            } else if (item.pending_reinstall && !item.eligible) {
                summary.append (wrapped_label (_("Recorded builds are ready for reinstall.")));
            }
            if (item.mixed)
                summary.append (wrapped_label (_("Contains unmanaged tools or files.")));
            if (item.conflict != null)
                summary.append (wrapped_label (item.conflict));

            var details = new Gtk.Expander (_("Details")) {
                child = path_details (item.source, item.destination)
            };
            summary.append (details);
            choices.set (item, check);
            check.toggled.connect (() => {
                if (item.mixed)
                    mixed_consent.active = false;
                update_response ();
            });
            return row;
        }

        private static Gtk.Widget path_details (string source, string destination) {
            var paths = new Gtk.Box (Gtk.Orientation.VERTICAL, 6) { margin_top = 6 };
            foreach (var value in new string[] {
                _("Source: %s").printf (source),
                _("Destination: %s").printf (destination)
            }) {
                var label = wrapped_label (value);
                label.selectable = true;
                paths.append (label);
            }
            return paths;
        }

        private void update_response () {
            var selection = selected_items ();
            int selected = selection.size, recover = 0, reinstall = 0;
            bool needs_consent = false;
            foreach (var item in selection) {
                if (item.unavailable)
                    recover++;
                else if (item.pending_reinstall && !item.eligible)
                    reinstall++;
                else
                    needs_consent |= item.mixed;
            }
            mixed_consent.visible = needs_consent;
            int shared_entries;
            uint64 saved_bytes;
            var sharing = shared_selection (selection, out shared_entries, out saved_bytes);
            storage_summary.label = destination_summary;
            if (selected > recover + reinstall) {
                var estimate = Services.ToolStorage.estimate_staging_bytes (selection, sharing);
                storage_summary.label += "\n" + _("Estimated staging space: %s").printf (
                    estimate == null ? _("Unknown") : GLib.format_size ((!) estimate));
            }
            sharing_summary.visible = !sharing.is_empty;
            if (sharing_summary.visible) {
                var entries = ngettext ("%d launcher entry", "%d launcher entries", shared_entries).printf (shared_entries);
                var payloads = ngettext ("%d shared copy", "%d shared copies", sharing.size).printf (sharing.size);
                sharing_summary.label = _("%s → %s\nEstimated space saved: %s").printf (
                    entries, payloads, GLib.format_size (saved_bytes));
            }
            string label;
            if (selected == 0)
                label = _("Move collections");
            else if (recover == selected)
                label = ngettext ("Recover %d collection", "Recover %d collections", selected).printf (selected);
            else if (reinstall == selected)
                label = ngettext ("Review %d collection", "Review %d collections", selected).printf (selected);
            else if (recover + reinstall == 0)
                label = ngettext ("Move %d collection", "Move %d collections", selected).printf (selected);
            else
                label = ngettext ("Apply to %d collection", "Apply to %d collections", selected).printf (selected);
            apply_button.label = label;
            apply_button.sensitive = selected > 0 && (!needs_consent || mixed_consent.active);
        }

        private Gee.List<Services.ToolStorageReview> selected_items () {
            var selection = new Gee.ArrayList<Services.ToolStorageReview> ();
            foreach (var item in review_order)
                if (choices.get (item).active)
                    selection.add (item);
            return selection;
        }

        private Gee.Set<string> shared_selection (Gee.List<Services.ToolStorageReview> selection,
            out int entries, out uint64 bytes) {
            var counts = new Gee.HashMap<string, int> ();
            var sizes = new Gee.HashMap<string, uint64?> ();
            var existing = new Gee.HashSet<string> ();
            foreach (var item in selection) {
                if (!item.eligible)
                    continue;
                existing.add_all (item.existing_payloads);
                var category = Path.get_dirname (item.destination);
                foreach (var payload in item.payloads.values) {
                    var target = payload.path_in (category);
                    counts.set (target, counts.get (target) + 1);
                    sizes.set (target, payload.bytes);
                }
            }

            entries = 0;
            bytes = 0;
            var selected = new Gee.HashSet<string> ();
            foreach (var candidate in counts.entries) {
                var copies_saved = candidate.value - (existing.contains (candidate.key) ? 0 : 1);
                if (copies_saved == 0)
                    continue;
                selected.add (candidate.key);
                entries += candidate.value;
                bytes += ((!) sizes.get (candidate.key)) * copies_saved;
            }
            return selected;
        }

        private async void apply (Gtk.Widget parent) {
            if (working)
                return;
            working = true;
            var selection = selected_items ();
            if (selection.is_empty)
                return;
            var progress = new Adw.AlertDialog (null, null);
            progress.can_close = false;
            var spinner = new Adw.Spinner ();
            var meter = new Gtk.ProgressBar () { visible = false };
            var activity = new Gtk.Box (Gtk.Orientation.VERTICAL, 0);
            activity.append (spinner);
            activity.append (meter);
            progress.extra_child = activity;
            var recovered = new Gee.ArrayList<Services.ToolCollection> ();
            var results = new Gee.ArrayList<string> ();
            var failures = new Gee.ArrayList<Services.ToolCollection> ();
            var retry = new Gee.HashSet<string> ();
            int shared_entries;
            uint64 saved_bytes;
            var share = shared_selection (selection, out shared_entries, out saved_bytes);
            var consent = mixed_consent.active;
            bool showing_progress = false;
            for (var index = 0; index < selection.size; index++) {
                if (!parent.get_mapped ())
                    break;
                var item = selection[index];
                var title = item.collection.title ();
                if (item.pending_reinstall && !item.eligible) {
                    recovered.add (item.collection);
                    results.add (_("%s — Ready to reinstall").printf (title));
                    continue;
                }
                var position = _("%s (%d of %d)").printf (title, index + 1, selection.size);
                progress.heading = _("Checking storage access…");
                progress.body = position;
                spinner.visible = true;
                meter.visible = false;
                if (!showing_progress) {
                    present_at (progress, parent);
                    showing_progress = true;
                }
                bool committed = false;
                try {
                    var moved = yield move_with_access (parent, item, share, consent, (phase, bytes, total) => {
                        switch (phase) {
                        case Services.ToolStorage.RelocationPhase.CHECKING_SOURCE:
                            progress.heading = _("Checking source files…");
                            break;
                        case Services.ToolStorage.RelocationPhase.COPYING:
                            progress.heading = _("Copying files…");
                            break;
                        case Services.ToolStorage.RelocationPhase.VERIFYING:
                            progress.heading = _("Verifying files…");
                            break;
                        case Services.ToolStorage.RelocationPhase.SHARING:
                            progress.heading = _("Preparing shared files…");
                            break;
                        case Services.ToolStorage.RelocationPhase.SWITCHING:
                            progress.heading = _("Switching storage paths…");
                            break;
                        case Services.ToolStorage.RelocationPhase.COMMITTED:
                            committed = true;
                            progress.heading = _("Finishing storage move…");
                            break;
                        }
                        var determinate = total > 0 && bytes <= total;
                        meter.visible = determinate;
                        spinner.visible = !determinate;
                        if (determinate) {
                            meter.fraction = (double) bytes / total;
                            progress.body = position + "\n" + _("%s of %s").printf (format_size (bytes), format_size (total));
                        } else {
                            progress.body = bytes == 0 ? position :
                                position + "\n" + _("%s processed").printf (format_size (bytes));
                        }
                    });
                    if (!moved) {
                        results.add (_("%s — Skipped").printf (title));
                        continue;
                    }
                    if (item.unavailable || item.pending_reinstall)
                        recovered.add (item.collection);
                    results.add ((item.unavailable ? _("%s — Recovered") : _("%s — Moved")).printf (title));
                } catch (Error e) {
                    if (committed) {
                        results.add (_("%s — Storage path switched\n%s").printf (title, e.message));
                    } else {
                        results.add (_("%s — Failed\n%s").printf (title, e.message));
                        failures.add (item.collection);
                        retry.add (item.collection.id);
                    }
                }
            }
            if (showing_progress)
                progress.force_close ();
            if (!parent.get_mapped ())
                return;

            var summary = new Adw.AlertDialog (_("Tool storage results"), null);
            var summary_text = wrapped_label (string.joinv ("\n\n", results.to_array ()));
            summary_text.selectable = true;
            summary.extra_child = new Gtk.ScrolledWindow () {
                child = summary_text, propagate_natural_height = true, max_content_height = 330,
                hscrollbar_policy = Gtk.PolicyType.NEVER
            };
            summary.add_response ("close", _("Close"));
            summary.close_response = "close";
            if (!failures.is_empty)
                summary.add_response ("retry", _("Retry failed moves"));
            if (!recovered.is_empty)
                summary.add_response ("reinstall", _("Review reinstalls"));
            present_at (summary, parent);
            var response = yield summary.choose (parent, null);
            if (!parent.get_mapped ())
                return;
            if (response == "retry") {
                new StorageMoveDialog (storage, failures).present_review.begin (parent, retry);
                return;
            }
            if (response != "reinstall")
                return;
            foreach (var collection in recovered) {
                if (!parent.get_mapped ())
                    return;
                yield offer_reinstall (parent, collection);
            }
        }

        private async bool move_with_access (Gtk.Widget parent, Services.ToolStorageReview item,
            Gee.Set<string> share, bool consent, Services.ToolStorage.RelocationProgress progress) throws Error {
            var attempted = new Gee.HashSet<string> ();
            while (parent.get_mapped ()) {
                try {
                    yield storage.relocate (item, consent, item.unavailable,
                        Services.InstallationService.instance, share, progress);
                    return true;
                } catch (Error e) {
                    var grant = item.flatpak_grant;
                    if (grant == null || !attempted.add (grant.app_id))
                        throw e;
                    if (!yield StorageAccessDialog.request (parent, grant))
                        return false;
                }
            }
            return false;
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
