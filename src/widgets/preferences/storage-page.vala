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
        private Gtk.Label destination_name;
        private Gtk.Label destination_path;
        private Gtk.Label available_space;
        private Gtk.Label staging_space;
        private Gtk.Box checking_space;
        private Gtk.Label check_error;
        private Gtk.Box collection_loading;
        private Gtk.Label collection_empty;
        private Gtk.ScrolledWindow collection_scroller;
        private Gtk.Box collection_rows;
        private Gtk.Label collections_heading;
        private Gtk.CheckButton mixed_consent;
        private Gtk.Label consent_label;
        private Gtk.Label consent_collections;
        private Gtk.Label savings_summary;
        private Gtk.Label selection_summary;
        private Gtk.Button apply_button;
        private Gee.Set<Services.ToolStorageReview> checked_items = new Gee.HashSet<Services.ToolStorageReview> ();
        private Cancellable? move_check;
        private bool review_closed;
        private bool working;

        public StorageMoveDialog (Services.ToolStorage storage, Gee.List<Services.ToolCollection> collections) {
            Object (title: _("Move installed tools"), follows_content_size: true,
                width_request: 300, height_request: 280);
            this.storage = storage;
            this.collections = collections;

            var destination = new Gtk.Box (Gtk.Orientation.VERTICAL, 4) {
                margin_start = 24, margin_end = 24, margin_top = 14, margin_bottom = 14
            };
            destination_name = wrapped_label (_("Checking storage…"));
            destination_name.add_css_class ("heading");
            destination.append (destination_name);
            destination_path = wrapped_label ("");
            destination_path.add_css_class ("dim-label");
            destination_path.selectable = true;
            destination_path.visible = false;
            destination.append (destination_path);

            available_space = wrapped_label ("");
            available_space.margin_top = 4;
            available_space.visible = false;
            destination.append (available_space);
            collection_rows = new Gtk.Box (Gtk.Orientation.VERTICAL, 0) {
                margin_start = 24, margin_end = 24, margin_bottom = 12
            };
            collections_heading = wrapped_label (_("Launcher collections"));
            collections_heading.add_css_class ("heading");
            collections_heading.margin_start = 24;
            collections_heading.margin_end = 24;
            collections_heading.margin_top = 12;
            collections_heading.margin_bottom = 4;
            collections_heading.visible = false;
            collection_scroller = new Gtk.ScrolledWindow () {
                child = collection_rows, vexpand = true, visible = false, hscrollbar_policy = Gtk.PolicyType.NEVER,
                propagate_natural_height = true, max_content_height = 300
            };
            collection_loading = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 8) {
                halign = Gtk.Align.CENTER, valign = Gtk.Align.CENTER, vexpand = true,
                margin_start = 24, margin_end = 24
            };
            collection_loading.append (new Adw.Spinner ());
            collection_loading.append (wrapped_label (_("Finding launcher collections…")));
            collection_empty = wrapped_label (_("No installed collections are eligible to move."));
            collection_empty.xalign = 0.5f;
            collection_empty.justify = Gtk.Justification.CENTER;
            collection_empty.vexpand = true;
            collection_empty.margin_start = 24;
            collection_empty.margin_end = 24;
            collection_empty.margin_top = 20;
            collection_empty.margin_bottom = 20;
            collection_empty.add_css_class ("dim-label");
            collection_empty.visible = false;
            var body = new Gtk.Box (Gtk.Orientation.VERTICAL, 0);
            body.append (destination);
            body.append (new Gtk.Separator (Gtk.Orientation.HORIZONTAL));
            body.append (collections_heading);
            body.append (collection_loading);
            body.append (collection_empty);
            body.append (collection_scroller);

            var footer = new Gtk.Box (Gtk.Orientation.VERTICAL, 10) {
                margin_start = 24, margin_end = 24, margin_top = 12, margin_bottom = 12
            };
            consent_label = wrapped_label ("");
            consent_collections = wrapped_label ("");
            consent_collections.add_css_class ("dim-label");
            var consent_content = new Gtk.Box (Gtk.Orientation.VERTICAL, 2);
            consent_content.append (consent_label);
            consent_content.append (consent_collections);
            mixed_consent = new Gtk.CheckButton () { child = consent_content, visible = false };
            mixed_consent.toggled.connect (update_response);
            footer.append (mixed_consent);
            var move_summary = new Gtk.Box (Gtk.Orientation.VERTICAL, 4);
            selection_summary = wrapped_label ("");
            selection_summary.add_css_class ("heading");
            selection_summary.visible = false;
            move_summary.append (selection_summary);
            staging_space = wrapped_label ("");
            staging_space.visible = false;
            move_summary.append (staging_space);
            checking_space = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 8) { visible = false };
            checking_space.append (new Adw.Spinner ());
            checking_space.append (wrapped_label (_("Checking selected builds…")));
            move_summary.append (checking_space);
            check_error = wrapped_label ("");
            check_error.visible = false;
            move_summary.append (check_error);
            savings_summary = wrapped_label ("");
            savings_summary.add_css_class ("dim-label");
            savings_summary.visible = false;
            move_summary.append (savings_summary);
            footer.append (move_summary);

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
            child = new StorageMoveContent (toolbar);
            set_focus (cancel_button);
            set_default_widget (apply_button);
            closed.connect (() => {
                review_closed = true;
                move_check?.cancel ();
            });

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
                if (review_closed || !get_mapped ())
                    return;
                if (failure != null)
                    throw (owned) failure;
                show_destination (folder, space);
                yield storage.recover_interrupted (collections);
                if (review_closed || !get_mapped ())
                    return;
                var review = yield storage.review (collections, folder);
                if (review_closed || !get_mapped ())
                    return;
                populate (review, folder, retry);
            } catch (Error e) {
                if (review_closed || !get_mapped ())
                    return;
                force_close ();
                if (parent.get_root () != null)
                    show_error (parent, e.message);
            }
        }

        private void show_destination (string folder, string space) {
            var name = folder == storage.default_folder ? _("Default tool storage")
                : Filename.display_name (Path.get_basename (folder));
            destination_name.label = _("Destination: %s").printf (name);
            destination_path.label = Filename.display_name (folder);
            destination_path.visible = true;
            available_space.label = _("Available space: %s").printf (space);
            available_space.visible = true;
        }

        private void populate (Gee.List<Services.ToolStorageReview> review, string folder, Gee.Set<string>? retry) {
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
            var has_collections = !review_order.is_empty;
            collections_heading.visible = has_collections;
            collection_loading.visible = false;
            collection_empty.visible = !has_collections;
            collection_scroller.visible = has_collections;
            update_response ();
        }

        private static Gtk.Label wrapped_label (string text) {
            return new Gtk.Label (text) {
                wrap = true, wrap_mode = Pango.WrapMode.WORD_CHAR, xalign = 0
            };
        }

        private Gtk.Widget collection_row (Services.ToolStorageReview item, string folder) {
            var row = new Gtk.Box (Gtk.Orientation.VERTICAL, 2) { margin_top = 3, margin_bottom = 3 };
            var heading = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 8);
            row.append (heading);
            var check = new Gtk.CheckButton () {
                child = wrapped_label (item.collection.title ()), hexpand = true,
                sensitive = item.conflict == null && (item.unavailable ?
                    folder == storage.default_folder : item.eligible || item.pending_reinstall)
            };
            heading.append (check);
            var recorded_only = item.unavailable || (item.pending_reinstall && !item.eligible);
            var count = recorded_only ? item.recorded_build_count : item.build_count;
            var count_label = wrapped_label (recorded_only
                ? ngettext ("%d recorded build", "%d recorded builds", count).printf (count)
                : ngettext ("%d build", "%d builds", count).printf (count));
            count_label.wrap = recorded_only;
            count_label.add_css_class ("dim-label");
            count_label.xalign = 1;
            heading.append (count_label);

            var unmanaged = item.unmanaged_names.size;
            var unmanaged_title = item.mixed
                ? ngettext ("%d unmanaged item", "%d unmanaged items", unmanaged).printf (unmanaged) : null;
            var unmanaged_summary = unmanaged_title != null ? wrapped_label (unmanaged_title) : null;
            var details = path_details (item, unmanaged_title);
            var disclosure = new Gtk.ToggleButton () {
                icon_name = "pan-end-symbolic", valign = Gtk.Align.CENTER, css_classes = { "flat" },
                tooltip_text = _("Details for %s").printf (item.collection.title ())
            };
            disclosure.update_property (Gtk.AccessibleProperty.LABEL, disclosure.tooltip_text, -1);
            disclosure.update_state (Gtk.AccessibleState.EXPANDED, false, -1);
            disclosure.toggled.connect (() => {
                details.visible = disclosure.active;
                unmanaged_summary?.set_visible (!disclosure.active);
                disclosure.icon_name = disclosure.active ? "pan-down-symbolic" : "pan-end-symbolic";
                disclosure.update_state (Gtk.AccessibleState.EXPANDED, disclosure.active, -1);
            });
            heading.append (disclosure);

            var summary = new Gtk.Box (Gtk.Orientation.VERTICAL, 2) { margin_start = 24 };
            row.append (summary);
            if (item.unavailable) {
                summary.append (wrapped_label (_("Storage unavailable")));
                if (folder != storage.default_folder)
                    summary.append (wrapped_label (_("Choose Use default in Storage preferences to recover this collection.")));
            } else if (item.pending_reinstall && !item.eligible) {
                summary.append (wrapped_label (_("Recorded builds are ready for reinstall.")));
            }
            if (unmanaged_summary != null)
                summary.append (unmanaged_summary);
            if (item.conflict != null)
                summary.append (wrapped_label (item.conflict));

            row.append (details);
            choices.set (item, check);
            check.toggled.connect (() => {
                if (item.mixed)
                    mixed_consent.active = false;
                if (item.eligible)
                    move_check?.cancel ();
                update_response ();
                check_selection.begin ();
            });
            return row;
        }

        private static Gtk.Widget path_details (Services.ToolStorageReview item, string? unmanaged_title) {
            var paths = new Gtk.Box (Gtk.Orientation.VERTICAL, 6) {
                margin_start = 24, margin_top = 6, visible = false
            };
            paths.append (detail_group (_("From"), Filename.display_name (item.source)));
            paths.append (detail_group (_("To"), Filename.display_name (item.destination)));
            if (unmanaged_title != null)
                paths.append (detail_group (unmanaged_title, string.joinv ("\n", item.unmanaged_names.to_array ())));
            return paths;
        }

        private static Gtk.Widget detail_group (string title, string value) {
            var group = new Gtk.Box (Gtk.Orientation.VERTICAL, 2);
            var heading = wrapped_label (title);
            heading.add_css_class ("dim-label");
            var contents = wrapped_label (value);
            contents.selectable = true;
            group.append (heading);
            group.append (contents);
            return group;
        }

        private bool needs_move_check (Services.ToolStorageReview item) {
            return item.eligible && item.conflict == null && !checked_items.contains (item);
        }

        private async void check_selection () {
            if (review_closed || move_check != null)
                return;
            var selection = selected_items ();
            if (!selection.any_match (needs_move_check))
                return;
            var cancellable = new Cancellable ();
            move_check = cancellable;
            try {
                yield storage.check_move (selection, cancellable);
                checked_items.clear ();
                checked_items.add_all (selection);
            } catch (IOError.CANCELLED e) {
                // The selection changed or the dialog closed.
            } catch (Error e) {
                foreach (var item in selection)
                    if (needs_move_check (item))
                        item.conflict = e.message;
            }
            move_check = null;
            if (!review_closed && get_mapped ()) {
                update_response ();
                check_selection.begin ();
            }
        }

        private void update_response () {
            var selection = selected_items ();
            int selected = selection.size, recover = 0, reinstall = 0;
            int builds = 0, recorded_builds = 0, unmanaged = 0;
            var mixed_titles = new Gee.ArrayList<string> ();
            bool checking = false;
            string? conflict = null;
            foreach (var item in selection) {
                checking |= needs_move_check (item);
                conflict = conflict ?? item.conflict;
                if (item.unavailable || (item.pending_reinstall && !item.eligible)) {
                    recorded_builds += item.recorded_build_count;
                    if (item.unavailable)
                        recover++;
                    else
                        reinstall++;
                } else {
                    builds += item.build_count;
                    if (item.mixed) {
                        mixed_titles.add (item.collection.title ());
                        unmanaged += item.unmanaged_names.size;
                    }
                }
            }
            mixed_consent.visible = !mixed_titles.is_empty;
            if (mixed_consent.visible) {
                consent_label.label = ngettext ("Confirm moving %d unmanaged item", "Confirm moving %d unmanaged items",
                    unmanaged).printf (unmanaged);
                consent_collections.label = mixed_titles.size == 2 ? _("%s and %s").printf (mixed_titles[0], mixed_titles[1])
                    : string.joinv (C_("launcher list separator", ", "), mixed_titles.to_array ());
                mixed_consent.update_property (
                    Gtk.AccessibleProperty.LABEL, consent_label.label,
                    Gtk.AccessibleProperty.DESCRIPTION, consent_collections.label, -1);
            }
            checking_space.visible = checking && conflict == null;
            check_error.visible = conflict != null;
            check_error.label = conflict ?? "";
            staging_space.visible = selected > recover + reinstall && !checking && conflict == null;
            savings_summary.visible = false;
            if (staging_space.visible) {
                uint64 saved_bytes;
                var sharing = shared_selection (selection, out saved_bytes);
                var estimate = Services.ToolStorage.estimate_staging_bytes (selection, sharing);
                staging_space.label = _("Estimated space needed: %s").printf (
                    estimate == null ? _("Unknown") : GLib.format_size ((!) estimate));
                savings_summary.visible = !sharing.is_empty;
                if (savings_summary.visible)
                    savings_summary.label = ngettext ("Sharing %d matching build saves %s",
                        "Sharing %d matching builds saves %s", sharing.size)
                        .printf (sharing.size, GLib.format_size (saved_bytes));
            }
            selection_summary.visible = !review_order.is_empty;
            if (selected == 0) {
                selection_summary.label = _("No collections selected");
            } else {
                var selected_label = ngettext ("%d collection selected", "%d collections selected", selected).printf (selected);
                string builds_label;
                if (recover + reinstall == 0)
                    builds_label = ngettext ("%d build", "%d builds", builds).printf (builds);
                else if (recover + reinstall == selected)
                    builds_label = ngettext ("%d recorded build", "%d recorded builds", recorded_builds).printf (recorded_builds);
                else
                    builds_label = ngettext ("%d build to move", "%d builds to move", builds).printf (builds);
                selection_summary.label = _("%s · %s").printf (selected_label, builds_label);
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
            apply_button.sensitive = selected > 0 && !checking && conflict == null &&
                (!mixed_consent.visible || mixed_consent.active);
        }

        private Gee.List<Services.ToolStorageReview> selected_items () {
            var selection = new Gee.ArrayList<Services.ToolStorageReview> ();
            foreach (var item in review_order)
                if (choices.get (item).active)
                    selection.add (item);
            return selection;
        }

        private Gee.Set<string> shared_selection (Gee.List<Services.ToolStorageReview> selection, out uint64 bytes) {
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

            bytes = 0;
            var selected = new Gee.HashSet<string> ();
            foreach (var candidate in counts.entries) {
                var copies_saved = candidate.value - (existing.contains (candidate.key) ? 0 : 1);
                if (copies_saved == 0)
                    continue;
                selected.add (candidate.key);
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
            var batch = new Services.ToolStorage.MoveBatch ();
            var cancel = new Gtk.Button.with_label (_("Cancel")) {
                halign = Gtk.Align.CENTER, margin_top = 12
            };
            var cancel_handler = cancel.clicked.connect (() => {
                cancel.sensitive = false;
                cancel.label = _("Cancelling…");
                batch.cancel ();
            });
            activity.append (cancel);
            progress.extra_child = activity;
            var recovered = new Gee.ArrayList<Services.ToolCollection> ();
            var results = new Gee.ArrayList<string> ();
            var failures = new Gee.ArrayList<Services.ToolCollection> ();
            var retry = new Gee.HashSet<string> ();
            uint64 saved_bytes;
            var share = shared_selection (selection, out saved_bytes);
            var consent = mixed_consent.active;
            bool showing_progress = false;
            for (var index = 0; index < selection.size; index++) {
                if (!parent.get_mapped () || batch.is_cancelled ())
                    break;
                cancel.sensitive = true;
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
                    var moved = yield move_with_access (parent, item, share, consent, batch, (phase, bytes, total) => {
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
                            cancel.sensitive = index + 1 < selection.size && !batch.is_cancelled ();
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
                    if (e is IOError.CANCELLED) {
                        results.add (_("%s — Cancelled").printf (title));
                        break;
                    } else if (committed) {
                        results.add (_("%s — Storage path switched\n%s").printf (title, e.message));
                    } else {
                        results.add (_("%s — Failed\n%s").printf (title, e.message));
                        failures.add (item.collection);
                        retry.add (item.collection.id);
                    }
                }
            }
            cancel.disconnect (cancel_handler);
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
            Gee.Set<string> share, bool consent, Services.ToolStorage.MoveBatch batch,
            Services.ToolStorage.RelocationProgress progress) throws Error {
            var attempted = new Gee.HashSet<string> ();
            while (parent.get_mapped ()) {
                try {
                    yield storage.relocate (item, consent, item.unavailable,
                        Services.InstallationService.instance, share, progress, batch);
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

    private class StorageMoveContent : Gtk.Widget {
        private const int PREFERRED_WIDTH = 680;
        private const int MAX_HEIGHT = 590;

        private Gtk.Widget content;

        public StorageMoveContent (Gtk.Widget content) {
            this.content = content;
            content.set_parent (this);
        }

        public override Gtk.SizeRequestMode get_request_mode () {
            return Gtk.SizeRequestMode.HEIGHT_FOR_WIDTH;
        }

        public override void measure (Gtk.Orientation orientation, int for_size, out int minimum,
            out int natural, out int minimum_baseline, out int natural_baseline) {
            content.measure (orientation, for_size, out minimum, out natural, out minimum_baseline, out natural_baseline);
            if (orientation == Gtk.Orientation.HORIZONTAL)
                natural = int.max (minimum, PREFERRED_WIDTH);
            else
                natural = int.max (minimum, int.min (natural, MAX_HEIGHT));
        }

        public override void size_allocate (int width, int height, int baseline) {
            content.allocate (width, height, baseline, null);
        }

        public override void snapshot (Gtk.Snapshot snapshot) {
            snapshot_child (content, snapshot);
        }

        public override void dispose () {
            if (content.get_parent () == this)
                content.unparent ();
            base.dispose ();
        }
    }
}
