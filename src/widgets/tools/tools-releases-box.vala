namespace ProtonPlus.Widgets.Tools {
    public class ReleasesBox : Gtk.Box, Utils.ControllerDirectionalFocus,
        Utils.ControllerActivationHandler {
        public signal void changelog_requested (Services.InstallJob job, Models.Release release);
        public signal void games_requested (Services.InstallJob job);
        public signal void reset_filter_requested ();
        public signal void installed_view_requested ();

        Gtk.Box tool_box { get; set; }
        public Gtk.Button refresh_button { get; private set; }
        Adw.ButtonContent refresh_button_content;
        Gtk.ListBox list_box { get; set; }
        Gtk.Stack content_stack { get; set; }
        Adw.StatusPage status_page { get; set; }
        Adw.StatusPage error_page { get; set; }
        Adw.Banner error_banner { get; set; }
        Gtk.Button empty_action_button { get; set; }
        Gtk.Button error_retry_button { get; set; }
        Gtk.Button error_installed_button;

        private Models.Tool? current_tool;
        // State changes are observed only for rows in the currently displayed
        // catalog.  Disconnect them before replacing the rows so completed
        // background jobs cannot refresh an unrelated tool's filters.
        private Gee.HashMap<Services.InstallJob, ulong> job_state_handlers = new Gee.HashMap<Services.InstallJob, ulong> ();
        // The guard owns the generation. Async completions must match both
        // their generation and tool before they may update the UI.
        private InlineReleaseRequestGuard request_guard = new InlineReleaseRequestGuard ();
        Models.Variant? selected_variant = null;
        private Gee.LinkedList<Models.Variant> displayed_variants = new Gee.LinkedList<Models.Variant> ();
        Gtk.DropDown variant_dropdown { get; set; }
        public Gtk.Box variant_box { get; private set; }
        bool provider_has_compatible_variants = true;
        bool updating_variant_dropdown = false;
        private Gtk.Box release_toolbar;
        private Gtk.Box channel_selector;
        private Gtk.ToggleButton stable_button;
        private Gtk.ToggleButton preview_button;
        private bool resetting_channel;
        private Gtk.ListBoxRow load_more_row;
        private Gtk.Button load_more_button;
        weak Gtk.Widget? controller_up_target;
        weak Gtk.Widget? controller_down_target;
        InlineReleaseRequestKind last_request_kind = InlineReleaseRequestKind.INITIAL;
        bool request_in_progress = false;
        bool error_active = false;
        bool background_request_started_empty = false;
        string last_announced_state = "";
        Models.ToolVariantPreferences variant_preferences;

        private Filter _filter = Filter.ALL;
        public Filter filter {
            get { return _filter; }
            set {
                var changed_source = (_filter == Filter.INSTALLED) != (value == Filter.INSTALLED);
                _filter = value;
                if (changed_source && current_tool != null) {
                    set_selected_tool.begin ((!) current_tool);
                    return;
                }
                list_box.invalidate_filter ();
                update_visibility ();
            }
        }

        public ReleasesBox () {
            Object (orientation : Gtk.Orientation.VERTICAL, spacing : 0);

            variant_preferences = new Models.ToolVariantPreferences (Globals.SETTINGS);

            refresh_button_content = new Adw.ButtonContent () {
                icon_name = "view-refresh-symbolic",
                label = _("Check for new releases")
            };
            refresh_button = new Gtk.Button () {
                valign = Gtk.Align.CENTER,
                hexpand = true,
                child = refresh_button_content
            };
            refresh_button.update_property (
                Gtk.AccessibleProperty.LABEL, _("Check for new releases"), -1
            );
            refresh_button.clicked.connect (on_refresh_clicked);

            variant_dropdown = BuildDropdown.create ();
            variant_dropdown.visible = false;
            variant_dropdown.tooltip_text = _("Choose which architecture or build variant to show.");
            variant_dropdown.hexpand = true;
            variant_dropdown.notify["selected"].connect (on_variant_selected);

            variant_box = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 0) { hexpand = true };
            variant_box.append (variant_dropdown);

            stable_button = new Gtk.ToggleButton.with_label (_("Stable"));
            preview_button = new Gtk.ToggleButton.with_label (_("Preview"));
            preview_button.set_group (stable_button);
            stable_button.active = true;
            preview_button.toggled.connect (() => {
                update_release_row_up_targets ();
                if (!resetting_channel && filter != Filter.INSTALLED && current_tool != null &&
                    current_tool.release_catalog?.preview_catalog != null) {
                    set_selected_tool.begin (current_tool);
                    return;
                }
                list_box.invalidate_filter ();
                update_visibility ();
            });

            channel_selector = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 0) {
                visible = false,
                css_classes = { "linked" }
            };
            channel_selector.append (stable_button);
            channel_selector.append (preview_button);
            channel_selector.update_property (Gtk.AccessibleProperty.LABEL, _("Release channel"), -1);

            release_toolbar = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 12) {
                visible = false,
                hexpand = true,
                valign = Gtk.Align.CENTER,
                margin_top = 8,
                margin_bottom = 8,
                margin_start = 12,
                margin_end = 12
            };
            release_toolbar.add_css_class ("tools-release-toolbar");
            release_toolbar.append (variant_box);
            release_toolbar.append (channel_selector);
            release_toolbar.append (refresh_button);

            list_box = new Gtk.ListBox () {
                selection_mode = Gtk.SelectionMode.NONE
            };
            list_box.add_css_class ("boxed-list");
            list_box.add_css_class ("tools-releases-card");
            list_box.set_filter_func (filter_func);

            load_more_button = new Gtk.Button.with_label (_("Load More")) {
                margin_top = 12,
                margin_bottom = 12,
                margin_start = 12,
                margin_end = 12,
                halign = Gtk.Align.CENTER,
                hexpand = true
            };
            load_more_button.add_css_class ("flat");
            load_more_button.clicked.connect (on_load_more_clicked);

            load_more_row = new Gtk.ListBoxRow () {
                child = load_more_button,
                activatable = false,
                selectable = false,
                focusable = false,
                visible = false
            };
            list_box.append (load_more_row);

            var spinner = new Gtk.Spinner () {
                spinning = true,
                halign = Gtk.Align.CENTER,
                valign = Gtk.Align.CENTER,
                hexpand = true,
                vexpand = false
            };
            spinner.set_size_request (32, 32);

            var spinner_box = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 0) {
                vexpand = false,
                hexpand = true,
            };
            var loading_box = new Gtk.Box (Gtk.Orientation.VERTICAL, 6) {
                halign = Gtk.Align.CENTER,
                margin_top = 18,
                margin_bottom = 18
            };
            loading_box.append (spinner);
            loading_box.append (new Gtk.Label (_("Loading releases")));
            spinner_box.append (loading_box);

            content_stack = new Gtk.Stack () {
                vexpand = false,
                vhomogeneous = false,
                overflow = Gtk.Overflow.HIDDEN
            };

            status_page = new Adw.StatusPage () {
                title = _("No releases available"),
                description = _("Check again for new releases."),
                icon_name = "protonplus-box-archive-symbolic"
            };
            empty_action_button = new Gtk.Button () {
                label = _("Refresh"),
                halign = Gtk.Align.CENTER
            };
            empty_action_button.add_css_class ("suggested-action");
            empty_action_button.clicked.connect (on_empty_action_clicked);
            status_page.set_child (empty_action_button);

            error_retry_button = new Gtk.Button.with_label (_("Retry")) {
                halign = Gtk.Align.CENTER
            };
            error_retry_button.add_css_class ("suggested-action");
            error_retry_button.clicked.connect (retry_current_request);
            error_installed_button = new Gtk.Button.with_label (_("View Installed")) {
                halign = Gtk.Align.CENTER
            };
            error_installed_button.clicked.connect (() => installed_view_requested ());
            var error_actions = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6) {
                halign = Gtk.Align.CENTER
            };
            error_actions.append (error_retry_button);
            error_actions.append (error_installed_button);
            error_page = new Adw.StatusPage () {
                title = _("Failed to Fetch Releases"),
                icon_name = "dialog-error-symbolic",
                child = error_actions
            };

            error_banner = new Adw.Banner (_("Couldn’t load releases"));
            error_banner.set_use_markup (false);
            error_banner.set_button_label (_("Retry"));
            error_banner.set_focusable (true);
            error_banner.button_clicked.connect (retry_current_request);
            error_banner.set_revealed (false);

            content_stack.add_named (list_box, "list");
            content_stack.add_named (spinner_box, "spinner");
            content_stack.add_named (status_page, "empty");
            content_stack.add_named (error_page, "error");

            tool_box = new Gtk.Box (Gtk.Orientation.VERTICAL, 0);
            tool_box.append (release_toolbar);
            tool_box.append (error_banner);
            tool_box.append (content_stack);
            append (tool_box);
        }

        void update_toolbar () {
            var show_browser_actions = current_tool != null && filter != Filter.INSTALLED;
            var has_build_picker = show_browser_actions && variant_dropdown.get_visible ();
            variant_box.visible = has_build_picker;
            refresh_button_content.label = has_build_picker ? "" : _("Check for new releases");
            refresh_button.hexpand = !has_build_picker;
            var provider = current_tool as Models.Tools.ProviderTool;
            channel_selector.visible = show_browser_actions && provider != null &&
                provider.definition.supports_previews;
            release_toolbar.visible = show_browser_actions;
            update_release_row_up_targets ();
        }

        public void set_controller_up_target (Gtk.Widget? target) {
            controller_up_target = target;
            update_release_row_up_targets ();
        }

        void update_release_row_up_targets () {
            var child = list_box.get_first_child ();
            while (child != null) {
                var row = child as ReleaseRow;
                if (row != null)
                    configure_release_row_up_targets ((!) row);
                child = child.get_next_sibling ();
            }
        }

        void configure_release_row_up_targets (ReleaseRow row) {
            Gtk.Widget? row_target = channel_selector.visible ? (Gtk.Widget) active_channel_button () :
                variant_box.visible ? (Gtk.Widget) variant_dropdown : refresh_button;
            row.set_controller_up_targets (
                controller_up_target, row_target, refresh_button
            );
        }

        public void set_controller_down_target (Gtk.Widget? target) {
            controller_down_target = target;
            var child = list_box.get_first_child ();
            while (child != null) {
                var row = child as ReleaseRow;
                if (row != null)
                    ((!) row).set_controller_down_target (target);
                child = child.get_next_sibling ();
            }
        }

        public async bool set_selected_tool (Models.Tool tool) {
            uint request_generation = request_guard.select (tool);
            var changed_tool = current_tool != tool;
            current_tool = tool;
            last_request_kind = InlineReleaseRequestKind.INITIAL;
            error_active = false;
            background_request_started_empty = false;
            error_banner.set_revealed (false);
            reset_load_more_button ();

            disconnect_job_state_handlers ();
            list_box.remove_all ();

            update_refresh_tooltip ();
            update_variant_row (tool);
            if (changed_tool || filter == Filter.INSTALLED) {
                resetting_channel = true;
                stable_button.active = true;
                resetting_channel = false;
            }

            if (filter == Filter.INSTALLED) {
                load_more_row.visible = false;
                set_request_in_progress (false);
                refresh_installed_rows ();
                return true;
            }

            refresh_button.sensitive = false;
            set_request_in_progress (true);
            apply_presentation (InlineReleasePresentation.evaluate (
                last_request_kind, true, false, false
            ));
            announce_state (_("Loading releases"));

            var catalog = browse_catalog (tool);
            if (catalog == null) {
                set_request_in_progress (false);
                update_empty_status ();
                apply_presentation (InlineReleasePresentation.evaluate (
                    last_request_kind, false, false, false
                ));
                refresh_button.sensitive = true;
                announce_state (_("No releases available"));
                return true;
            }

            Gee.LinkedList<Models.Release>? shown_releases = null;
            var result = yield catalog.load_with_cached_snapshot (() => {
                if (!is_current_tool_request (tool, request_generation) || !has_usable_cached_releases (catalog))
                    return;
                shown_releases = catalog.releases;
                show_loaded_releases (tool, catalog, (!) shown_releases);
                error_banner.set_title (cached_release_summary (catalog));
                error_banner.set_button_label (null);
                error_banner.set_revealed (true);
                announce_state (error_banner.get_title ());
            });

            if (!is_current_tool_request (tool, request_generation))
                return false;
            set_request_in_progress (false);
            refresh_button.sensitive = true;

            if (!result.succeeded && !has_usable_cached_releases (catalog)) {
                show_error (result.code);
                return false;
            }

            if (shown_releases == result.releases) {
                error_banner.set_revealed (false);
                reset_load_more_button ();
                update_visibility ();
                if (!result.succeeded)
                    show_error (result.code);
                else
                    announce_state (_("Releases loaded"));
            } else {
                show_loaded_releases (tool, catalog, result.releases, result.code);
            }
            return true;
        }

        public void clear_selected_tool () {
            request_guard.clear ();
            current_tool = null;
            update_toolbar ();
            update_refresh_tooltip ();
            disconnect_job_state_handlers ();
            list_box.remove_all ();
            reset_load_more_button ();
            refresh_button.sensitive = true;
            set_request_in_progress (false);
            error_active = false;
            background_request_started_empty = false;
            last_announced_state = "";
            error_banner.set_revealed (false);
            content_stack.set_visible_child_name ("empty");
        }

        public bool is_showing_tool (Models.Tool tool) {
            return current_tool == tool;
        }

        public bool is_loading_tool (Models.Tool tool) {
            return current_tool == tool && request_in_progress;
        }

        void announce_state (string message) {
            if (last_announced_state == message)
                return;
            last_announced_state = message;
            content_stack.update_property (Gtk.AccessibleProperty.LABEL, message, -1);
            content_stack.announce (message, Gtk.AccessibleAnnouncementPriority.MEDIUM);
        }

        void set_request_in_progress (bool in_progress) {
            request_in_progress = in_progress;
            content_stack.update_state (
                Gtk.AccessibleState.BUSY, in_progress, -1
            );
        }

        void show_error (ReturnCode code) {
            var presentation = InlineReleasePresentation.evaluate (
                last_request_kind, false, has_release_rows (), true,
                background_request_started_empty || (last_request_kind == InlineReleaseRequestKind.INITIAL &&
                    content_stack.get_visible_child_name () == "empty")
            );
            error_active = presentation.view == InlineReleaseView.ERROR;
            error_page.set_description (get_return_code_message (code));
            if (presentation.show_error_banner) {
                var title = last_request_kind == InlineReleaseRequestKind.LOAD_MORE
                    ? _("Couldn’t load more releases")
                    : _("Couldn’t refresh releases");
                var catalog = browse_catalog (current_tool);
                if (last_request_kind != InlineReleaseRequestKind.LOAD_MORE &&
                    catalog != null && catalog.last_updated != "")
                    title = "%s · %s".printf (title, cached_release_summary (catalog));
                error_banner.set_title (title);
                error_banner.set_button_label (_("Retry"));
                error_banner.set_revealed (true);
                announce_state (title);
            } else {
                error_banner.set_revealed (false);
                announce_state (_("Failed to Fetch Releases"));
            }
            apply_presentation (presentation);
            warning ("Release catalog request failed: %s", get_return_code_message (code));
        }

        string cached_release_summary (Models.ReleaseCatalog catalog) {
            var timestamp = Utils.format_timestamp (catalog.last_updated);
            return timestamp == "" ? _("Showing cached releases")
                : _("Showing cached releases from %s").printf (timestamp);
        }

        void retry_current_request () {
            if (current_tool == null || request_in_progress)
                return;
            if (last_request_kind == InlineReleaseRequestKind.REFRESH ||
                (last_request_kind == InlineReleaseRequestKind.INITIAL && error_banner.get_revealed ()))
                set_selected_tool_forced.begin ((!) current_tool);
            else if (last_request_kind == InlineReleaseRequestKind.LOAD_MORE)
                on_load_more_clicked.begin ();
            else
                set_selected_tool.begin ((!) current_tool);
        }

        void apply_presentation (InlineReleasePresentation presentation) {
            switch (presentation.view) {
            case InlineReleaseView.LOADING:
                content_stack.set_visible_child_name ("spinner");
                break;
            case InlineReleaseView.LIST:
                content_stack.set_visible_child_name ("list");
                break;
            case InlineReleaseView.ERROR:
                content_stack.set_visible_child_name ("error");
                break;
            default:
                content_stack.set_visible_child_name ("empty");
                break;
            }
        }

        void on_empty_action_clicked () {
            switch (InlineReleasePresentation.empty_reason (
                filter, provider_has_compatible_variants
            )) {
            case InlineReleaseEmptyReason.FILTER:
                reset_filter_requested ();
                break;
            case InlineReleaseEmptyReason.CATALOG:
                on_refresh_clicked ();
                break;
            default:
                break;
            }
        }

        void update_empty_status () {
            if (filter == Filter.INSTALLED) {
                status_page.set_title (_("No installed builds"));
                status_page.set_description (_("Install a compatibility tool to see it here."));
                status_page.set_icon_name ("protonplus-box-archive-symbolic");
                empty_action_button.set_label (_("Reset Filters"));
                empty_action_button.set_visible (true);
                return;
            }

            var reason = InlineReleasePresentation.empty_reason (
                filter, provider_has_compatible_variants
            );
            empty_action_button.set_visible (true);
            switch (reason) {
            case InlineReleaseEmptyReason.FILTER:
                status_page.set_title (_("No releases match this filter"));
                status_page.set_description (_("Reset the filters to see all releases."));
                status_page.set_icon_name ("filter-2-symbolic");
                empty_action_button.set_label (_("Reset Filters"));
                break;
            case InlineReleaseEmptyReason.UNAVAILABLE:
                status_page.set_title (_("No compatible releases"));
                status_page.set_description (_("No compatible variants are available for this system."));
                status_page.set_icon_name ("dialog-warning-symbolic");
                empty_action_button.set_visible (false);
                break;
            default:
                status_page.set_title (channel_selector.visible && preview_button.active
                    ? _("No preview releases available") : _("No releases available"));
                status_page.set_description (_("Check again for new releases."));
                status_page.set_icon_name ("protonplus-box-archive-symbolic");
                empty_action_button.set_label (_("Refresh"));
                break;
            }
        }

        public bool focus_first_controller_target () {
            return focus_first_content_target ();
        }

        bool focus_first_content_target () {
            var variant_control = focusable_inline_control (variant_dropdown);
            if (variant_control != null)
                return ((!) variant_control).grab_focus ();

            var channel = focusable_inline_control (active_channel_button ());
            var target = channel ?? focusable_inline_control (refresh_button);
            return target != null ? target.grab_focus () : focus_first_release_target ();
        }

        Gtk.ToggleButton active_channel_button () {
            return preview_button.active ? preview_button : stable_button;
        }

        bool focus_first_release_target () {
            if (error_banner.get_revealed () && error_banner.get_mapped () &&
                error_banner.is_sensitive () && error_banner.get_focusable ())
                return error_banner.grab_focus ();

            var child = list_box.get_first_child ();
            while (child != null) {
                if (child is ReleaseRow && child.get_mapped () &&
                    child.is_visible () && child.get_child_visible () &&
                    child.is_sensitive () && child.get_focusable ())
                    return child.grab_focus ();
                child = child.get_next_sibling ();
            }

            if (load_more_row.get_mapped () && load_more_row.is_visible () &&
                load_more_row.get_child_visible () && load_more_button.is_sensitive ())
                return load_more_button.grab_focus ();

            if (error_retry_button.get_mapped () && error_retry_button.is_visible () &&
                error_retry_button.is_sensitive ())
                return error_retry_button.grab_focus ();

            if (empty_action_button.get_mapped () && empty_action_button.is_visible () &&
                empty_action_button.is_sensitive ())
                return empty_action_button.grab_focus ();

            return controller_up_target != null &&
                ((!) controller_up_target).get_mapped () &&
                ((!) controller_up_target).is_visible () &&
                ((!) controller_up_target).is_sensitive () &&
                ((!) controller_up_target).grab_focus ();
        }

        public bool controller_focus_direction (
            Object focused_object, Utils.ControllerNavigationDirection direction
        ) {
            var focused = focused_object as Gtk.Widget;
            if (focused == null)
                return false;

            if (focused == variant_dropdown || ((!) focused).is_ancestor (variant_dropdown)) {
                if (direction == Utils.ControllerNavigationDirection.UP)
                    return focus_controller_up_target ();
                if (direction == Utils.ControllerNavigationDirection.DOWN)
                    return focus_first_release_target ();
                if (direction == Utils.ControllerNavigationDirection.RIGHT)
                    return (focusable_inline_control (stable_button) ?? focusable_inline_control (refresh_button))?.grab_focus () == true;
                return false;
            }

            if (focused.is_ancestor (channel_selector)) {
                if (direction == Utils.ControllerNavigationDirection.UP)
                    return focus_controller_up_target ();
                if (direction == Utils.ControllerNavigationDirection.DOWN)
                    return focus_first_release_target ();
                bool on_preview = focused == preview_button || focused.is_ancestor (preview_button);
                if (direction == Utils.ControllerNavigationDirection.LEFT) {
                    var target = on_preview ? (Gtk.Widget) stable_button : variant_dropdown;
                    return focusable_inline_control (target)?.grab_focus () == true;
                }
                if (direction == Utils.ControllerNavigationDirection.RIGHT)
                    return focusable_inline_control (on_preview ? refresh_button : preview_button)?.grab_focus () == true;
                return false;
            }

            if (focused == refresh_button || focused.is_ancestor (refresh_button)) {
                if (direction == Utils.ControllerNavigationDirection.UP)
                    return focus_controller_up_target ();
                if (direction == Utils.ControllerNavigationDirection.DOWN)
                    return focus_first_release_target ();
                if (direction == Utils.ControllerNavigationDirection.LEFT)
                    return (focusable_inline_control (preview_button) ?? focusable_inline_control (variant_dropdown))?.grab_focus () == true;
                return false;
            }

            if (focused == error_banner || ((!) focused).is_ancestor (error_banner)) {
                if (direction == Utils.ControllerNavigationDirection.UP) {
                    var target = focusable_inline_control (active_channel_button ()) ??
                        focusable_inline_control (variant_dropdown) ?? focusable_inline_control (refresh_button);
                    return target != null
                        ? ((!) target).grab_focus ()
                        : focus_controller_up_target ();
                }
                if (direction == Utils.ControllerNavigationDirection.DOWN) {
                    var child = list_box.get_first_child ();
                    while (child != null) {
                        if (child is ReleaseRow && child.get_mapped () &&
                            child.is_visible () && child.get_child_visible () &&
                            child.is_sensitive () && child.get_focusable ())
                            return child.grab_focus ();
                        child = child.get_next_sibling ();
                    }
                    return focus_controller_down_target ();
                }
                return false;
            }

            if (focused == error_retry_button || ((!) focused).is_ancestor (error_retry_button) ||
                focused == error_installed_button || ((!) focused).is_ancestor (error_installed_button) ||
                focused == empty_action_button || ((!) focused).is_ancestor (empty_action_button)) {
                if (direction == Utils.ControllerNavigationDirection.RIGHT && focused == error_retry_button)
                    return error_installed_button.grab_focus ();
                if (direction == Utils.ControllerNavigationDirection.LEFT && focused == error_installed_button)
                    return error_retry_button.grab_focus ();
                if (direction == Utils.ControllerNavigationDirection.UP) {
                    var target = focusable_inline_control (active_channel_button ()) ??
                        focusable_inline_control (variant_dropdown) ?? focusable_inline_control (refresh_button);
                    return target != null
                        ? ((!) target).grab_focus ()
                        : focus_controller_up_target ();
                }
                if (direction == Utils.ControllerNavigationDirection.DOWN)
                    return focus_controller_down_target ();
                return false;
            }

            if (focused != load_more_row && !((!) focused).is_ancestor (load_more_row))
                return false;

            if (direction == Utils.ControllerNavigationDirection.UP) {
                var child = list_box.get_last_child ();
                while (child != null) {
                    if (child is ReleaseRow && child.get_mapped () &&
                        child.is_visible () && child.get_child_visible () &&
                        child.is_sensitive () && child.get_focusable ())
                        return child.grab_focus ();
                    child = child.get_prev_sibling ();
                }
            }

            if (direction == Utils.ControllerNavigationDirection.DOWN &&
                focus_controller_down_target ())
                return true;

            return load_more_button.grab_focus ();
        }

        public bool controller_activate (Object focused_object) {
            var focused = focused_object as Gtk.Widget;
            if (focused == null)
                return false;
            if (focused == variant_dropdown || ((!) focused).is_ancestor (variant_dropdown))
                return ((Gtk.Widget) variant_dropdown).activate ();
            return ((!) focused).activate ();
        }

        bool focus_controller_up_target () {
            return controller_up_target != null &&
                ((!) controller_up_target).get_mapped () &&
                ((!) controller_up_target).is_visible () &&
                ((!) controller_up_target).is_sensitive () &&
                ((!) controller_up_target).grab_focus ();
        }

        bool focus_controller_down_target () {
            return controller_down_target != null &&
                ((!) controller_down_target).get_mapped () &&
                ((!) controller_down_target).is_visible () &&
                ((!) controller_down_target).is_sensitive () &&
                ((!) controller_down_target).grab_focus ();
        }

        Gtk.Widget? focusable_inline_control (Gtk.Widget? control) {
            return control != null && ((!) control).get_mapped () &&
                ((!) control).is_visible () && ((!) control).is_sensitive () &&
                ((!) control).get_can_focus ()
                ? control : null;
        }

        private void on_refresh_clicked () {
            if (current_tool == null)
                return;
            set_selected_tool_forced.begin (current_tool);
        }

        private async void set_selected_tool_forced (Models.Tool tool) {
            if (request_in_progress || filter == Filter.INSTALLED)
                return;
            uint request_generation = request_guard.select (tool);
            current_tool = tool;
            last_request_kind = InlineReleaseRequestKind.REFRESH;
            background_request_started_empty =
                content_stack.get_visible_child_name () == "empty";
            set_request_in_progress (true);
            error_active = false;
            error_banner.set_revealed (false);
            var has_cached_content = has_release_rows ();
            apply_presentation (InlineReleasePresentation.evaluate (
                last_request_kind, true, has_cached_content, false,
                background_request_started_empty
            ));
            refresh_button.sensitive = false;
            announce_state (_("Loading releases"));
            update_refresh_tooltip (true);
            reset_load_more_button ();
            load_more_button.sensitive = false;

            var catalog = browse_catalog (tool);
            if (catalog == null) {
                set_request_in_progress (false);
                update_empty_status ();
                apply_presentation (InlineReleasePresentation.evaluate (
                    last_request_kind, false, false, false
                ));
                refresh_button.sensitive = true;
                update_refresh_tooltip ();
                reset_load_more_button ();
                return;
            }

            var result = yield catalog.refresh ();

            if (!is_current_tool_request (tool, request_generation))
                return;
            set_request_in_progress (false);

            if (!result.succeeded) {
                refresh_button.sensitive = true;
                reset_load_more_button ();
                update_refresh_tooltip ();
                show_error (result.code);
                return;
            }

            show_loaded_releases (tool, catalog, result.releases);
        }

        private void show_loaded_releases (
            Models.Tool tool, Models.ReleaseCatalog catalog,
            Gee.LinkedList<Models.Release> releases, ReturnCode code = ReturnCode.RELEASES_LOADED
        ) {
            var focused = get_root ()?.get_focus ();
            var focused_row = focused as ReleaseRow ?? focused?.get_ancestor (typeof (ReleaseRow)) as ReleaseRow;
            var focused_job = focused_row?.get_parent () == list_box
                ? focused_row.get_data<Services.InstallJob> ("job") : null;
            var focused_operation = focused_job?.operation_id;
            disconnect_job_state_handlers ();
            list_box.remove_all ();
            // Legacy installed-state fallback depends on the new release names.
            tool.group.installed_tool_inventory.reproject ();
            var stable = catalog.latest_release_for_installation ();
            if (tool is Models.Tools.ProviderTool && stable != null)
                add_release_row (stable, Services.InstallJob.Mode.LATEST);
            foreach (var release in releases)
                add_release_row (release);
            list_box.append (load_more_row);
            load_more_row.visible = catalog.has_more && can_show_provider_release_rows ();

            content_stack.set_visible_child_name ("list");
            error_banner.set_revealed (false);
            update_refresh_tooltip ();
            update_visibility ();
            refresh_button.sensitive = !request_in_progress;
            reset_load_more_button ();
            if (focused_operation != null) {
                for (var child = list_box.get_first_child (); child != null; child = child.get_next_sibling ()) {
                    if (child.get_data<Services.InstallJob> ("job")?.operation_id == focused_operation && child.grab_focus ())
                        break;
                }
            }
            if (code == ReturnCode.RELEASES_LOADED && !request_in_progress)
                announce_state (_("Releases loaded"));
            else if (code != ReturnCode.RELEASES_LOADED)
                show_error (code);
        }

        private bool has_usable_cached_releases (Models.ReleaseCatalog catalog) {
            if (catalog.last_updated == "" || !can_show_provider_release_rows ())
                return false;
            foreach (var release in catalog.releases) {
                if (channel_selector.visible && release.is_preview != preview_button.active)
                    continue;
                if (!(current_tool is Models.Tools.ProviderTool) ||
                    !Models.VariantSelector.available_variants (release, Globals.CPU_CAPABILITIES).is_empty)
                    return true;
            }
            return false;
        }

        private void update_variant_row (Models.Tool tool) {
            selected_variant = null;
            displayed_variants.clear ();
            provider_has_compatible_variants = true;
            variant_dropdown.set_visible (false);
            update_toolbar ();

            if (filter == Filter.INSTALLED)
                return;

            var provider_tool = tool as Models.Tools.ProviderTool;
            if (provider_tool == null)
                return;

            displayed_variants = Models.VariantSelector.compatible_variants (
                provider_tool.variants, Globals.CPU_CAPABILITIES
            );
            provider_has_compatible_variants = displayed_variants.size > 0;
            if (!provider_has_compatible_variants)
                return;
            if (provider_tool.definition.has_release_variant_sets)
                return;
            selected_variant = Models.VariantSelector.select_variant (
                displayed_variants, Globals.CPU_CAPABILITIES, variant_preferences.load (tool)
            );
            if (!Models.VariantSelector.should_show_dropdown (displayed_variants))
                return;

            var model = new Gtk.StringList (null);
            int selected_index = 0;
            int index = 0;
            foreach (var variant in displayed_variants) {
                model.append (Utils.safe_translate (variant.name));
                if (variant == selected_variant)
                    selected_index = index;
                index++;
            }

            updating_variant_dropdown = true;
            variant_dropdown.model = model;
            variant_dropdown.selected = (uint) selected_index;
            updating_variant_dropdown = false;
            variant_dropdown.set_visible (true);
            update_toolbar ();
        }

        private void on_variant_selected () {
            if (updating_variant_dropdown || current_tool == null || displayed_variants.size <= 1)
                return;

            int selected_index = (int) variant_dropdown.selected;
            var variant = Models.VariantSelector.variant_at_display_index (displayed_variants, selected_index);
            if (variant == null)
                return;


            if (selected_variant == variant)
                return;

            selected_variant = variant;
            variant_preferences.save (current_tool, variant.name);
            apply_selected_variant_to_rows ();
        }

        private Models.Variant? resolve_release_variant (Models.Release release, Services.InstallJob.Mode mode) {
            return Models.VariantSelector.resolve_release_variant (
                release, selected_variant, Globals.CPU_CAPABILITIES,
                mode == Services.InstallJob.Mode.LATEST
            );
        }

        private bool apply_selected_variant_to_job (Services.InstallJob job) {
            if (!(job.tool is Models.Tools.ProviderTool))
                return true;

            var provider = (Models.Tools.ProviderTool) job.tool;
            if (provider.definition.has_release_variant_sets) {
                // Each row owns its choice. Refresh/filter passes must not
                // replace it, especially while an operation is in progress.
                if (job.selected_variant_id != null)
                    return Models.VariantSelector.resolve_installation_variant (
                        job.release, job.selected_variant_id, job.selected_variant_name,
                        Globals.CPU_CAPABILITIES
                    ).variant != null;
                var available = Models.VariantSelector.available_variants (job.release, Globals.CPU_CAPABILITIES);
                var chosen = Models.VariantSelector.select_variant (
                    available, Globals.CPU_CAPABILITIES, variant_preferences.load (job.tool)
                );
                if (chosen == null)
                    return false;
                job.set_selected_variant (chosen.name, chosen.resolved_asset (), chosen.id);
                return true;
            }

            var variant = resolve_release_variant (job.release, job.mode);
            if (variant == null) {
                // Keep state, usage, folder, and removal checks bound to the
                // selected installation slot even when this release has no
                // installable asset for it.  The row then disables only the
                // unavailable install/update action.
                if (selected_variant != null) {
                    job.set_selected_variant (
                        ((!) selected_variant).name,
                        null,
                        ((!) selected_variant).id
                    );
                }
                return false;
            }

            job.set_selected_variant (variant.name, variant.resolved_asset (), variant.id);
            return true;
        }

        private void apply_selected_variant_to_rows () {
            var child = list_box.get_first_child ();
            while (child != null) {
                var job = child.get_data<Services.InstallJob> ("job");
                if (job != null && job.state != Services.InstallJob.State.BUSY_INSTALLING &&
                    job.state != Services.InstallJob.State.BUSY_UPDATING && job.state != Services.InstallJob.State.BUSY_REMOVING) {
                    var row = child as ReleaseRow;
                    var available = apply_selected_variant_to_job (job);
                    if (row != null)
                        ((!) row).set_release_action_available (available);
                }

                child = child.get_next_sibling ();
            }

            list_box.invalidate_filter ();
            update_visibility ();
        }

        private void update_refresh_tooltip (bool refreshing = false) {
            var tooltip = refreshing
                ? _("Refreshing…")
                : _("Check for new releases");
            var catalog = browse_catalog (current_tool);
            if (catalog == null || catalog.last_updated == "") {
                refresh_button.set_tooltip_text (tooltip);
                return;
            }

            var timestamp = Utils.format_timestamp (catalog.last_updated);
            if (timestamp != "")
                tooltip = "%s\n%s".printf (
                    tooltip, _("Last updated: %s").printf (timestamp)
                );
            refresh_button.set_tooltip_text (tooltip);
        }

        public void refresh_usage_pills () {
            var child = list_box.get_first_child ();
            while (child != null) {
                if (child is ReleaseRow) {
                    ((ReleaseRow) child).refresh_usage_pill ();
                }
                child = child.get_next_sibling ();
            }
            list_box.invalidate_filter ();
            update_visibility ();
        }

        public ReleaseRow? focus_job_row (Services.InstallJob target, bool highlight = false) {
            var row = find_job_row (target);
            if (row == null || !((!) row).get_mapped () || !((!) row).is_visible () ||
                !((!) row).get_child_visible ())
                return null;
            ((!) row).grab_focus ();
            if (highlight) {
                ((!) row).add_css_class ("download-highlight");
                var weak_row = WeakRef ((!) row);
                Timeout.add (1200, () => {
                    var current_row = weak_row.get () as ReleaseRow;
                    if (current_row != null)
                        ((!) current_row).remove_css_class ("download-highlight");
                    return Source.REMOVE;
                });
            }
            return row;
        }

        private ReleaseRow? find_job_row (Services.InstallJob target) {
            var child = list_box.get_first_child ();
            while (child != null) {
                var job = child.get_data<Services.InstallJob> ("job");
                if (job != null && (job == target || jobs_have_same_identity (job, target))) {
                    return child as ReleaseRow;
                }
                child = child.get_next_sibling ();
            }

            return null;
        }

        private bool jobs_have_same_identity (Services.InstallJob left, Services.InstallJob right) {
            if (left.tool.id != right.tool.id || left.mode != right.mode)
                return false;

            if (left.install_location != right.install_location &&
                Services.InstallationService.operation_target (left.install_location) !=
                Services.InstallationService.operation_target (right.install_location))
                return false;
            if (left.operation_id == right.operation_id)
                return true;
            if (left.selected_variant_id != right.selected_variant_id)
                return false;

            if (left.release.upstream_release_id != "" && right.release.upstream_release_id != "")
                return left.release.upstream_release_id == right.release.upstream_release_id;

            return left.release.source_tag != "" && right.release.source_tag != "" &&
                   left.release.source_tag == right.release.source_tag;
        }

        private void add_release_row (
            Models.Release release,
            Services.InstallJob.Mode mode = Services.InstallJob.Mode.VERSIONED
        ) {
            if (current_tool == null)
                return;
            var job = new Services.InstallJob (release, current_tool, mode);
            var release_action_available = apply_selected_variant_to_job (job);
            append_job_row (job, release_action_available);
        }

        private void append_job_row (
            Services.InstallJob job,
            bool release_action_available,
            Models.InstalledToolEntry? installed_entry = null,
            bool release_details_available = true
        ) {
            var active_job = Utils.DownloadManager.instance.get_active_download (job);
            if (active_job != null)
                job = active_job;

            if (job_state_handlers.has_key (job))
                job.disconnect (job_state_handlers.get (job));
            job_state_handlers.set (job, job.notify["state"].connect (() => {
                if (job.state != Services.InstallJob.State.BUSY_INSTALLING &&
                    job.state != Services.InstallJob.State.BUSY_REMOVING &&
                    job.state != Services.InstallJob.State.BUSY_UPDATING) {
                    list_box.invalidate_filter ();
                    update_visibility ();
                }
            }));

            ReleaseRow row;
            if (job.steam_tinker_launch_context != null) {
                row = new STLReleaseRow (job, release_action_available, installed_entry, release_details_available);
                if (active_job == null && installed_entry == null)
                    Services.InstallationService.instance.refresh_steam_tinker_launch_release.begin (job);
            } else {
                row = new ReleaseRow (job, release_action_available, installed_entry, release_details_available);
            }
            configure_release_row_up_targets (row);
            row.set_controller_down_target (controller_down_target);
            row.set_data ("job", job);
            row.variant_selected.connect (() => {
                list_box.invalidate_filter ();
                update_visibility ();
            });
            row.changelog_requested.connect ((selected_job, release) => {
                changelog_requested (selected_job, release);
            });
            row.games_requested.connect ((selected_job) => {
                games_requested (selected_job);
            });
            list_box.append (row);
        }

        internal void refresh_installed_state () {
            if (filter == Filter.INSTALLED) {
                refresh_installed_rows ();
                return;
            }

            var latest = current_tool?.release_catalog?.latest_release_for_installation ();
            for (var child = list_box.get_first_child (); child != null; child = child.get_next_sibling ()) {
                var row = child as ReleaseRow;
                if (row == null)
                    continue;
                var job = row.get_data<Services.InstallJob> ("job");
                if (latest != null && job.mode == Services.InstallJob.Mode.LATEST && job.release != latest &&
                    job.state != Services.InstallJob.State.BUSY_INSTALLING &&
                    job.state != Services.InstallJob.State.BUSY_UPDATING &&
                    job.state != Services.InstallJob.State.BUSY_REMOVING) {
                    job.set_release_for_update (latest);
                    row.set_release_action_available (apply_selected_variant_to_job (job));
                }
                row.refresh_installed_state ();
            }
            list_box.invalidate_filter ();
            update_visibility ();
        }

        public void refresh_installed_rows () {
            if (filter != Filter.INSTALLED || current_tool == null)
                return;

            var tool = (!) current_tool;
            var root = get_root ();
            var focused = root?.get_focus ();
            var focused_path = "";
            if (focused != null && focused.is_ancestor (list_box)) {
                var row = focused as ReleaseRow ?? focused.get_ancestor (typeof (ReleaseRow)) as ReleaseRow;
                var focused_job = row != null ? row.get_data<Services.InstallJob> ("job") : null;
                focused_path = focused_job?.install_location ?? "";
            }

            disconnect_job_state_handlers ();
            list_box.remove_all ();
            var inventory = tool.group.installed_tool_inventory;
            Gtk.Widget? replacement_focus = null;
            var rows_without_details = new Gee.ArrayList<ReleaseRow> ();
            foreach (var entry in inventory.get_installations_for_tool (tool)) {
                var row = create_installed_row (tool, entry, inventory);
                configure_release_row_up_targets (row);
                row.set_controller_down_target (controller_down_target);
                row.changelog_requested.connect ((selected_job, release) => changelog_requested (selected_job, release));
                row.games_requested.connect ((selected_job) => games_requested (selected_job));
                list_box.append (row);
                if (row.needs_cached_release_details ())
                    rows_without_details.add (row);
                var job = row != null ? row.get_data<Services.InstallJob> ("job") : null;
                if (job != null && job.install_location == focused_path)
                    replacement_focus = row;
            }
            read_installed_release_details.begin (tool, rows_without_details);
            update_visibility ();
            if (focused_path != "" && (replacement_focus == null || !replacement_focus.grab_focus ()))
                focus_first_release_target ();
        }

        internal static async void read_installed_release_details (Models.Tool tool, Gee.List<ReleaseRow> rows) {
            var catalog = tool.release_catalog;
            if (catalog == null || rows.is_empty)
                return;
            var releases = yield catalog.read_cached_releases ();
            if (releases != null)
                foreach (var row in rows)
                    row.apply_cached_release_details (releases);
        }

        internal static ReleaseRow create_installed_row (
            Models.Tool tool, Models.InstalledToolEntry entry, Models.InstalledToolInventory inventory,
            bool show_tool_title = false
        ) {
            var release = inventory.find_installed_release (tool, entry);
            var provider = tool as Models.Tools.ProviderTool;
            var mode = Services.InstallJob.Mode.VERSIONED;
            if (tool is Models.Tools.SteamTinkerLaunch)
                mode = Services.InstallJob.Mode.STEAM_TINKER_LAUNCH;
            else if (tool is Models.Tools.TinkerGame)
                mode = Services.InstallJob.Mode.TINKER_GAME;
            else if (provider != null && inventory.is_latest_installation (entry, provider))
                mode = Services.InstallJob.Mode.LATEST;

            // A local release stand-in carries identity only. The workflow
            // still resolves any real update data through the tool's catalog.
            var job = new Services.InstallJob (release ?? new Models.Release (
                entry.display_title, "", "", new Models.Assets.Asset ("", ""), "",
                null, entry.release_id, entry.tag
            ), tool, mode, entry.path);
            var variant = provider != null ? inventory.find_installed_variant (provider, entry, release) : null;
            if (variant != null)
                job.set_selected_variant (variant.name, variant.resolved_asset (), variant.id);
            else if (entry.variant_id != "")
                job.set_selected_variant (entry.variant_id, null, entry.variant_id);

            var can_check_for_update = false;
            if (mode == Services.InstallJob.Mode.STEAM_TINKER_LAUNCH)
                can_check_for_update = job.selected_asset.is_archive ();
            else if (mode == Services.InstallJob.Mode.TINKER_GAME)
                can_check_for_update = Services.TinkerGameWorkflow.is_supported_on (tool.group.launcher);
            else if (mode == Services.InstallJob.Mode.LATEST && variant != null)
                can_check_for_update = variant.is_compatible_with (Globals.CPU_CAPABILITIES);
            var active_job = Utils.DownloadManager.instance.get_active_download (job);
            if (active_job != null)
                job = active_job;

            ReleaseRow row;
            if (job.steam_tinker_launch_context != null)
                row = new STLReleaseRow (job, can_check_for_update, entry, release != null, show_tool_title, release);
            else
                row = new ReleaseRow (job, can_check_for_update, entry, release != null, show_tool_title, release);
            row.set_data ("job", job);
            return row;
        }

        private void disconnect_job_state_handlers () {
            foreach (var entry in job_state_handlers.entries)
                entry.key.disconnect (entry.value);
            job_state_handlers.clear ();
        }

        public override void dispose () {
            request_guard.clear ();
            disconnect_job_state_handlers ();
            base.dispose ();
        }

        private async void on_load_more_clicked () {
            if (current_tool == null || request_in_progress)
                return;

            Models.Tool tool = current_tool;
            uint request_generation = request_guard.generation;
            last_request_kind = InlineReleaseRequestKind.LOAD_MORE;
            background_request_started_empty = false;
            set_request_in_progress (true);
            error_active = false;
            error_banner.set_revealed (false);
            content_stack.set_visible_child_name ("list");
            refresh_button.sensitive = false;
            load_more_button.sensitive = false;
            load_more_button.set_label (_("Loading…"));
            announce_state (_("Loading releases"));

            var catalog = browse_catalog (tool);
            if (catalog == null) {
                set_request_in_progress (false);
                reset_load_more_button ();
                refresh_button.sensitive = true;
                return;
            }

            var result = channel_selector.visible && tool.release_catalog?.preview_catalog == null
                ? yield catalog.load_more_in_channel (preview_button.active)
                : yield catalog.load_more ();

            if (!is_current_tool_request (tool, request_generation))
                return;
            set_request_in_progress (false);

            if (result.succeeded) {
                list_box.remove (load_more_row);
                foreach (var release in result.releases)
                    add_release_row (release);
                tool.group.installed_tool_inventory.reproject ();
                list_box.append (load_more_row);
            } else {
                reset_load_more_button ();
                refresh_button.sensitive = true;
                show_error (result.code);
                return;
            }

            load_more_row.visible = catalog.has_more && can_show_provider_release_rows ();
            reset_load_more_button ();
            refresh_button.sensitive = true;
            update_visibility ();
            error_banner.set_revealed (false);
            announce_state (_("Releases loaded"));
        }

        void reset_load_more_button () {
            load_more_button.sensitive = !request_in_progress;
            load_more_button.set_label (_("Load More"));
        }

        private Models.ReleaseCatalog? browse_catalog (Models.Tool? tool) {
            var catalog = tool?.release_catalog;
            return preview_button.active ? catalog?.preview_catalog ?? catalog : catalog;
        }

        private bool is_current_tool_request (Models.Tool tool, uint request_generation) {
            return current_tool == tool && request_guard.is_current (tool, request_generation);
        }

        private bool can_show_provider_release_rows () {
            return !(current_tool is Models.Tools.ProviderTool) || provider_has_compatible_variants;
        }

        void update_visibility () {
            if (request_in_progress || error_active)
                return;

            bool has_visible = false;
            var child = list_box.get_first_child ();
            while (child != null) {
                if (child is Gtk.ListBoxRow && child != load_more_row) {
                    if (filter_func ((Gtk.ListBoxRow) child)) {
                        has_visible = true;
                        break;
                    }
                }
                child = child.get_next_sibling ();
            }

            if (has_visible || (load_more_row != null && load_more_row.visible)) {
                content_stack.set_visible_child_name ("list");
            } else {
                update_empty_status ();
                content_stack.set_visible_child_name ("empty");
                announce_state (status_page.get_title ());
            }
        }

        bool has_release_rows () {
            var child = list_box.get_first_child ();
            while (child != null) {
                if (child.get_data<Services.InstallJob> ("job") != null)
                    return true;
                child = child.get_next_sibling ();
            }
            return false;
        }

        bool filter_func (Gtk.ListBoxRow row) {
            var job = row.get_data<Services.InstallJob> ("job");
            if (job == null)
                return true;

            if (filter == Filter.INSTALLED)
                return true;

            var provider_tool = current_tool as Models.Tools.ProviderTool;
            if (provider_tool != null && !provider_has_compatible_variants)
                return false;
            if (channel_selector.visible && job.release.is_preview != preview_button.active)
                return false;

            if (filter == Filter.ALL)
                return true;

            var usage_count = job.tool.group.launcher.get_installed_tool_usage_count (
                job.get_usage_identifier (), job.install_location);

            if (filter == Filter.USED)
                return usage_count > 0;

            return true;
        }
    }
}
