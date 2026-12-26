namespace ProtonPlus.Widgets.Tools {
    public class ReleaseRow : Adw.ActionRow, Utils.ControllerDirectionalFocus,
        Utils.ControllerActivationHandler, ReleaseRowJobSignalTarget {
        private enum ControllerFocusLane {
            ROW,
            BUILD,
            PRIMARY_ACTION,
            MORE_ACTIONS
        }

        public signal void changelog_requested (Services.InstallJob job, Models.Release release);
        public signal void games_requested (Services.InstallJob job);
        public signal void variant_selected ();

        protected Services.InstallJob job { get; set; }
        protected bool action_request_in_progress { get; private set; default = false; }
        protected bool row_disposed { get; private set; default = false; }
        protected ReleaseRowRetryAction retry_action { get; private set; default = ReleaseRowRetryAction.NONE; }

        Gtk.Box input_box;
        Gtk.Box build_control;
        Gtk.DropDown build_picker;
        Gee.List<Models.Variant> build_choices;
        bool syncing_build_picker;
        Gtk.Button primary_button;
        Gtk.Button cancel_button;
        Gtk.Button progress_button;
        Widgets.CircularProgressBar progress_bar;
        Gtk.Label target_version_label;
        Gtk.Label step_label;
        Gtk.Label speed_label;
        Gtk.Label time_label;
        Gtk.Popover info_popover;
        Gtk.MenuButton actions_button;
        Gtk.PopoverMenu actions_popover;
        Gtk.SizeGroup action_button_size_group;
        SimpleAction update_action;
        SimpleAction changelog_action;
        SimpleAction games_action;
        SimpleAction open_release_page_action;
        SimpleAction open_folder_action;
        SimpleAction delete_action;
        SimpleAction migrate_action;
        weak Gtk.Widget? controller_up_target;
        weak Gtk.Widget? controller_row_up_target;
        weak Gtk.Widget? controller_action_up_target;
        weak Gtk.Widget? controller_down_target;

        ReleaseRowJobSignalBinding job_signal_binding;
        uint progress_pulse_timeout_id = 0;
        bool release_action_available;
        Models.InstalledToolEntry? installed_entry;
        bool release_details_available;
        Models.Release? installed_release_details;
        Models.Release? pending_installed_release_details;
        bool show_tool_title;
        bool show_inline_update;
        bool update_checked;
        bool update_status_unknown;
        string? checked_update_version;
        string? operation_error_message = null;

        public ReleaseRow (
            Services.InstallJob job,
            bool release_action_available = true,
            Models.InstalledToolEntry? installed_entry = null,
            bool release_details_available = true,
            bool show_tool_title = false,
            Models.Release? installed_release_details = null
        ) {
            Object (
                title: Markup.escape_text (installed_entry?.display_title ?? release_display_title (job)),
                subtitle: release_display_timestamp (job),
                subtitle_lines: 0,
                title_lines: 0,
                activatable: true
            );
            this.job = job;
            this.release_action_available = release_action_available;
            this.installed_entry = installed_entry;
            this.release_details_available = release_details_available;
            this.installed_release_details = installed_release_details;
            this.show_tool_title = show_tool_title;
            add_css_class ("tools-release-row");

            activated.connect (activate_row);

            create_primary_button ();
            create_build_picker ();
            create_progress_button ();
            create_cancel_button ();
            create_actions_menu ();

            action_button_size_group = new Gtk.SizeGroup (Gtk.SizeGroupMode.VERTICAL);
            action_button_size_group.add_widget (primary_button);
            action_button_size_group.add_widget (actions_button);

            input_box = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 4) {
                margin_end = 12,
                valign = Gtk.Align.CENTER
            };
            input_box.add_css_class ("tools-release-row-input-box");
            input_box.append (build_control);
            input_box.append (primary_button);
            input_box.append (progress_button);
            input_box.append (cancel_button);
            input_box.append (actions_button);
            add_suffix (input_box);

            job_signal_binding = new ReleaseRowJobSignalBinding (job, this);

            refresh_presentation ();
            release_row_job_step_changed ();
            release_row_job_progress_changed ();
        }

        void create_primary_button () {
            primary_button = new Gtk.Button () {
                valign = Gtk.Align.CENTER
            };
            primary_button.add_css_class ("flat");
            primary_button.add_css_class ("tools-release-install-button");
            primary_button.clicked.connect (primary_button_clicked);
        }

        void create_build_picker () {
            var label = new Gtk.Label (_("Build")) {
                xalign = 0,
                css_classes = { "dim-label" }
            };
            build_picker = BuildDropdown.create ();
            build_picker.notify["selected"].connect (build_selected);
            build_control = new Gtk.Box (Gtk.Orientation.VERTICAL, 2) { valign = Gtk.Align.CENTER };
            build_control.append (label);
            build_control.append (build_picker);
            load_build_choices ();
        }

        void load_build_choices () {
            build_choices = new Gee.LinkedList<Models.Variant> ();
            var provider = job.tool as Models.Tools.ProviderTool;
            if (installed_entry == null && provider != null && provider.definition.has_release_variant_sets)
                build_choices = Models.VariantSelector.available_variants (job.release, Globals.CPU_CAPABILITIES);
            var names = new Gtk.StringList (null);
            foreach (var build in build_choices)
                names.append (Utils.safe_translate (build.name));

            syncing_build_picker = true;
            build_picker.model = names;
            syncing_build_picker = false;
        }

        void refresh_build_picker (ReleaseRowPresentation presentation) {
            build_control.visible = build_choices.size > 1 && !presentation.busy;
            build_picker.sensitive = !action_request_in_progress;
            var selected_index = Gtk.INVALID_LIST_POSITION;
            for (var index = 0; index < build_choices.size; index++) {
                if (build_choices[index].id == job.selected_variant_id) {
                    selected_index = (uint) index;
                    break;
                }
            }
            syncing_build_picker = true;
            build_picker.selected = selected_index;
            syncing_build_picker = false;
        }

        void build_selected () {
            if (syncing_build_picker || row_disposed || action_request_in_progress || is_busy_state (job.state))
                return;
            var build = Models.VariantSelector.variant_at_display_index (build_choices, (int) build_picker.selected);
            if (build == null || build.id == job.selected_variant_id)
                return;

            job.set_selected_variant (build.name, build.resolved_asset (), build.id);
            new Models.ToolVariantPreferences (Globals.SETTINGS).save (job.tool, build.name);
            set_release_action_available (true);
            variant_selected ();
        }

        void create_progress_button () {
            progress_bar = new Widgets.CircularProgressBar () {
                valign = Gtk.Align.CENTER,
                show_text = true,
                line_width = 2,
                accessible_role = Gtk.AccessibleRole.PROGRESS_BAR
            };
            progress_bar.set_size_request (24, 24);
            progress_bar.update_property (
                Gtk.AccessibleProperty.VALUE_MIN, 0.0,
                Gtk.AccessibleProperty.VALUE_MAX, 100.0,
                -1
            );

            progress_button = new Gtk.Button () {
                child = progress_bar,
                valign = Gtk.Align.CENTER
            };
            progress_button.add_css_class ("flat");
            progress_button.set_tooltip_text (_("Show installation details"));
            progress_button.update_property (
                Gtk.AccessibleProperty.LABEL, _("Show installation details"), -1
            );
            progress_button.clicked.connect (progress_button_clicked);

            target_version_label = new Gtk.Label ("") { halign = Gtk.Align.START };
            step_label = new Gtk.Label ("") { halign = Gtk.Align.START };
            speed_label = new Gtk.Label (_("Speed: 0 KB/s")) {
                halign = Gtk.Align.START
            };
            time_label = new Gtk.Label (_("Remaining time: --")) {
                halign = Gtk.Align.START
            };
            var info_box = new Gtk.Box (Gtk.Orientation.VERTICAL, 12) {
                margin_top = 12,
                margin_bottom = 12,
                margin_start = 12,
                margin_end = 12
            };
            info_box.append (target_version_label);
            info_box.append (step_label);
            info_box.append (speed_label);
            info_box.append (time_label);

            info_popover = new Gtk.Popover ();
            info_popover.set_parent (progress_button);
            info_popover.set_autohide (true);
            info_popover.set_child (info_box);
            Window.register_popover_for_controller (
                info_popover, progress_button, step_label
            );
        }

        void create_cancel_button () {
            cancel_button = new Gtk.Button.with_label (_("Cancel")) {
                valign = Gtk.Align.CENTER
            };
            cancel_button.add_css_class ("flat");
            cancel_button.clicked.connect (cancel_button_clicked);
        }

        static SimpleAction register_action (SimpleActionGroup group, string name) {
            var action = new SimpleAction (name, null);
            group.add_action (action);
            return action;
        }

        void create_actions_menu () {
            var action_group = new SimpleActionGroup ();
            migrate_action = register_action (action_group, "migrate");
            migrate_action.activate.connect (request_migration);
            changelog_action = register_action (action_group, "changelog");
            changelog_action.activate.connect (changelog_action_activated);
            games_action = register_action (action_group, "games");
            games_action.activate.connect (games_action_activated);
            open_release_page_action = register_action (action_group, "open-release-page");
            open_release_page_action.activate.connect (
                open_release_page_action_activated
            );
            update_action = register_action (action_group, "update");
            update_action.activate.connect (update_action_activated);
            open_folder_action = register_action (action_group, "open-folder");
            open_folder_action.activate.connect (open_folder_action_activated);
            delete_action = register_action (action_group, "delete");
            delete_action.activate.connect (delete_action_activated);
            actions_button = new Gtk.MenuButton () {
                icon_name = "view-more-symbolic",
                valign = Gtk.Align.CENTER
            };
            actions_button.insert_action_group ("release", action_group);
            actions_button.set_has_frame (false);
            actions_button.add_css_class ("flat");
            actions_button.set_tooltip_text (_("More Release Actions"));
            actions_button.update_property (
                Gtk.AccessibleProperty.LABEL,
                _("Actions for %s").printf (job.title),
                -1
            );

            actions_popover = new Gtk.PopoverMenu.from_model (new Menu ());
            actions_popover.closed.connect (actions_popover_closed);
            actions_popover.map.connect (actions_popover_mapped);
            actions_button.set_popover (actions_popover);
            Window.register_popover_for_controller (actions_popover, actions_button);
        }

        void changelog_action_activated (Variant? parameter) {
            request_release_details ();
        }

        bool has_legacy_installation () {
            if (job.mode != Services.InstallJob.Mode.TINKER_GAME)
                return false;
            foreach (var tool in job.tool.group.tools)
                if (tool is Models.Tools.SteamTinkerLaunch && tool.is_installed ())
                    return true;
            return false;
        }

        void request_migration (Variant? parameter) {
            if (row_disposed || action_request_in_progress || !has_legacy_installation ())
                return;
            job.refresh_state ();
            if (job.state != Services.InstallJob.State.UP_TO_DATE) {
                var warning = new Main.WarningDialog (_("Install TinkerGame First"),
                    _("Install or update TinkerGame before copying SteamTinkerLaunch settings."));
                ProtonPlus.Widgets.Window.present_dialog_for_controller (warning, (Gtk.Window) get_root ());
                return;
            }
            var dialog = new Adw.AlertDialog (_("Copy SteamTinkerLaunch Settings?"),
                _("The original settings and installation will be kept. Existing TinkerGame settings will never be overwritten. Review custom commands, scripts, symbolic links and absolute paths before playing. Steam assignments and launch options will stay unchanged. After testing your games, you can remove SteamTinkerLaunch separately."));
            dialog.add_response ("cancel", _("Cancel"));
            dialog.add_response ("copy", _("Copy Settings"));
            dialog.set_default_response ("cancel");
            dialog.set_close_response ("cancel");
            var owner_ref = WeakRef (this);
            dialog.response.connect ((response) => {
                var row = owner_ref.get () as ReleaseRow;
                if (response != "copy" || row == null || row.row_disposed || row.action_request_in_progress)
                    return;
                row.update_action_request_state (true);
                migrate_settings.begin (row, row.job);
            });
            ProtonPlus.Widgets.Window.present_dialog_for_controller (dialog, (Gtk.Window) get_root ());
        }

        static async void migrate_settings (ReleaseRow owner, Services.InstallJob job) {
            var owner_ref = WeakRef (owner);
            var config_root = Globals.IS_FLATPAK
                ? Environment.get_variable ("HOST_XDG_CONFIG_HOME") ?? Path.build_filename (Environment.get_home_dir (), ".config")
                : Environment.get_user_config_dir ();
            var result = yield Services.TinkerGameMigration.copy_configuration (job, config_root);
            var row = owner_ref.get () as ReleaseRow;
            if (row == null || row.row_disposed)
                return;
            row.update_action_request_state (false);
            var message = result == ReturnCode.RUNNER_INSTALLED
                ? _("Settings copied. Review custom commands and paths before playing. Select TinkerGame for individual games in Games when ready; SteamTinkerLaunch remains installed.")
                : result == ReturnCode.RUNNER_ALREADY_INSTALLED
                ? _("TinkerGame settings already exist. Nothing was overwritten. Review and merge your settings manually.")
                : _("Settings could not be copied. The original settings were preserved. You can retry after resolving the problem.");
            var dialog = new Main.WarningDialog (_("TinkerGame Migration"), message);
            ProtonPlus.Widgets.Window.present_dialog_for_controller (dialog, (Gtk.Window) row.get_root ());
        }

        void request_release_details () {
            if (!row_disposed && release_details_available)
                changelog_requested (job, installed_release_details ?? job.release);
        }

        void activate_row () {
            if (release_details_available)
                request_release_details ();
            else if (actions_button.is_visible () && actions_button.is_sensitive ())
                actions_button.popup ();
        }

        void games_action_activated (Variant? parameter) {
            games_requested (job);
        }

        void open_release_page_action_activated (Variant? parameter) {
            var release = installed_release_details ?? job.release;
            if (action_request_in_progress || row_disposed ||
                release.page_url == "")
                return;
            Utils.System.open_uri (release.page_url);
        }

        void progress_button_clicked () {
            if (info_popover.get_mapped ())
                info_popover.popdown ();
            else
                info_popover.popup ();
        }

        void cancel_button_clicked () {
            if (!is_busy_state (job.state) || job.canceled)
                return;
            job.canceled = true;
        }

        void update_action_activated (Variant? parameter) {
            request_update ();
        }

        void open_folder_action_activated (Variant? parameter) {
            open_folder ();
        }

        void delete_action_activated (Variant? parameter) {
            request_removal ();
        }

        void actions_popover_closed () {
            if (row_disposed)
                return;
            if (pending_installed_release_details != null) {
                var release = (!) pending_installed_release_details;
                pending_installed_release_details = null;
                set_installed_release_details (release);
            }
            if (actions_button.get_mapped () &&
                actions_button.is_visible () && actions_button.is_sensitive ())
                actions_button.grab_focus ();
        }

        void actions_popover_mapped () {
            focus_actions_popover_when_mapped (this);
        }

        static void focus_actions_popover_when_mapped (ReleaseRow owner) {
            var owner_ref = WeakRef (owner);
            Idle.add (() => {
                var row = owner_ref.get () as ReleaseRow;
                if (row != null && !((!) row).row_disposed &&
                    ((!) row).actions_popover.get_mapped ()) {
                    ((!) row).actions_popover.child_focus (
                        Gtk.DirectionType.TAB_FORWARD
                    );
                }
                return Source.REMOVE;
            });
        }

        public void set_controller_up_targets (
            Gtk.Widget? fallback_target,
            Gtk.Widget? row_target,
            Gtk.Widget? action_target
        ) {
            controller_up_target = fallback_target;
            controller_row_up_target = row_target;
            controller_action_up_target = action_target;
        }

        public void set_controller_down_target (Gtk.Widget? target) {
            controller_down_target = target;
        }

        public bool controller_focus_direction (
            Object focused_object,
            Utils.ControllerNavigationDirection direction
        ) {
            var focused = focused_object as Gtk.Widget;
            if (focused == null)
                return false;

            if (direction == Utils.ControllerNavigationDirection.UP ||
                direction == Utils.ControllerNavigationDirection.DOWN)
                return focus_vertical ((!) focused, direction);

            if (direction == Utils.ControllerNavigationDirection.LEFT ||
                direction == Utils.ControllerNavigationDirection.RIGHT)
                return focus_horizontal ((!) focused, direction);

            return false;
        }

        public bool controller_activate (Object focused_object) {
            var focused = focused_object as Gtk.Widget;
            if (focused == null)
                return false;

            var action = find_action_ancestor ((!) focused);
            if (action == build_picker)
                return ((Gtk.Widget) build_picker).activate ();
            if (action == actions_button) {
                actions_button.popup ();
                return true;
            }
            if (action != null)
                return ((!) action).activate ();

            activate_row ();
            return true;
        }

        bool focus_vertical (
            Gtk.Widget focused,
            Utils.ControllerNavigationDirection direction
        ) {
            var focus_lane = controller_focus_lane (focused);
            var adjacent = find_adjacent_release (direction);
            if (adjacent != null)
                return ((!) adjacent).focus_controller_lane (focus_lane);

            if (direction == Utils.ControllerNavigationDirection.UP) {
                var preferred_target = focus_lane != ControllerFocusLane.ROW
                    ? controller_action_up_target
                    : controller_row_up_target;
                if (focus_controller_target (preferred_target))
                    return true;
                return focus_controller_target (controller_up_target);
            }

            if (focus_next_list_control ())
                return true;

            return controller_down_target != null &&
                ((!) controller_down_target).get_mapped () &&
                ((!) controller_down_target).is_visible () &&
                ((!) controller_down_target).is_sensitive () &&
                ((!) controller_down_target).grab_focus ();
        }

        ControllerFocusLane controller_focus_lane (Gtk.Widget focused) {
            var action = find_action_ancestor (focused);
            if (action == build_picker)
                return ControllerFocusLane.BUILD;
            if (action == actions_button)
                return ControllerFocusLane.MORE_ACTIONS;
            if (action != null)
                return ControllerFocusLane.PRIMARY_ACTION;
            return ControllerFocusLane.ROW;
        }

        bool focus_controller_lane (ControllerFocusLane lane) {
            switch (lane) {
            case ControllerFocusLane.BUILD:
                if (focus_controller_target (build_picker))
                    return true;
                break;
            case ControllerFocusLane.PRIMARY_ACTION:
                var primary_action = find_focusable_primary_action ();
                if (focus_controller_target (primary_action))
                    return true;
                break;
            case ControllerFocusLane.MORE_ACTIONS:
                if (focus_controller_target (actions_button))
                    return true;
                break;
            default:
                break;
            }
            return grab_focus ();
        }

        public bool focus_more_actions_controller_target () {
            return focus_controller_lane (ControllerFocusLane.MORE_ACTIONS);
        }

        Gtk.Widget? find_focusable_primary_action () {
            var action = find_focusable_action (build_picker, true);
            return action != actions_button ? action : null;
        }

        bool focus_controller_target (Gtk.Widget? target) {
            return target != null && ((!) target).get_mapped () &&
                ((!) target).is_visible () && ((!) target).is_sensitive () &&
                ((!) target).grab_focus ();
        }

        ReleaseRow? find_adjacent_release (
            Utils.ControllerNavigationDirection direction
        ) {
            Gtk.Widget? sibling = direction == Utils.ControllerNavigationDirection.UP
                ? get_prev_sibling () : get_next_sibling ();
            while (sibling != null) {
                if (sibling is ReleaseRow && sibling.get_mapped () &&
                    sibling.is_visible () && sibling.get_child_visible () &&
                    sibling.is_sensitive () && sibling.get_focusable ())
                    return (ReleaseRow) sibling;
                sibling = direction == Utils.ControllerNavigationDirection.UP
                    ? sibling.get_prev_sibling () : sibling.get_next_sibling ();
            }
            return null;
        }

        bool focus_next_list_control () {
            var sibling = get_next_sibling ();
            while (sibling != null) {
                if (sibling.get_mapped () && sibling.is_visible () &&
                    sibling.get_child_visible () && sibling.is_sensitive ())
                    return sibling.child_focus (Gtk.DirectionType.TAB_FORWARD) ||
                        sibling.grab_focus ();
                sibling = sibling.get_next_sibling ();
            }
            return false;
        }

        bool focus_horizontal (
            Gtk.Widget focused,
            Utils.ControllerNavigationDirection direction
        ) {
            var action = find_action_ancestor (focused);
            if (direction == Utils.ControllerNavigationDirection.RIGHT) {
                if (focused == this)
                    return focus_first_action ();
                if (action != null)
                    return focus_action_sibling ((!) action, true);
            } else {
                if (focused == this)
                    return grab_focus ();
                if (action == primary_button && focus_controller_target (build_picker))
                    return true;
                if (action != null)
                    return grab_focus ();
            }
            return false;
        }

        bool focus_first_action () {
            var action = find_focusable_action (null, true);
            return action != null ? ((!) action).grab_focus () : grab_focus ();
        }

        bool focus_action_sibling (Gtk.Widget action, bool forward) {
            var sibling = find_focusable_action (action, forward);
            return sibling != null
                ? ((!) sibling).grab_focus ()
                : action.grab_focus ();
        }

        Gtk.Widget? find_focusable_action (Gtk.Widget? current, bool forward) {
            Gtk.Widget? child;
            if (current == null)
                child = forward
                    ? input_box.get_first_child ()
                    : input_box.get_last_child ();
            else {
                var slot = current == build_picker ? (Gtk.Widget) build_control : current;
                child = forward ? slot.get_next_sibling () : slot.get_prev_sibling ();
            }

            while (child != null) {
                var target = child == build_control ? (Gtk.Widget) build_picker : child;
                if (target.get_mapped () && target.is_visible () &&
                    target.is_sensitive () && target.get_can_focus ())
                    return target;
                child = forward
                    ? child.get_next_sibling ()
                    : child.get_prev_sibling ();
            }
            return null;
        }

        Gtk.Widget? find_action_ancestor (Gtk.Widget focused) {
            Gtk.Widget? current = focused;
            while (current != null && current != input_box) {
                if (current.get_parent () == input_box)
                    return current == build_control ? (Gtk.Widget) build_picker : current;
                current = current.get_parent ();
            }
            return null;
        }

        public override void dispose () {
            row_disposed = true;
            job_signal_binding.disconnect_handlers ();
            stop_progress_pulse ();
            info_popover.popdown ();
            actions_button.popdown ();
            actions_button.set_popover (null);
            actions_button.insert_action_group ("release", null);
            if (info_popover.get_parent () != null)
                info_popover.unparent ();
            base.dispose ();
        }

        public void release_row_job_state_changed () {
            if (row_disposed)
                return;
            if (is_busy_state (job.state))
                update_operation_labels ();
            refresh_presentation ();
        }

        public void release_row_job_step_changed () {
            if (row_disposed)
                return;

            progress_bar.show_text = job.step == Services.InstallJob.Step.DOWNLOADING;

            update_operation_labels ();
            refresh_presentation ();
        }

        bool update_operation_labels () {
            var operation_text = operation_step_text ();
            var step_text = _("Step: %s").printf (operation_text);
            var step_changed = step_label.label != step_text;
            step_label.set_label (step_text);
            var transferring = job.step == Services.InstallJob.Step.DOWNLOADING && !job.canceled &&
                job.download_phase == Utils.Web.DownloadPhase.DOWNLOADING;
            speed_label.set_visible (transferring);
            time_label.set_visible (transferring);
            progress_bar.update_property (
                Gtk.AccessibleProperty.LABEL,
                _("Progress for %s").printf (job.title),
                Gtk.AccessibleProperty.VALUE_TEXT,
                operation_text,
                -1
            );
            return step_changed;
        }

        public void release_row_job_canceled_changed () {
            if (row_disposed)
                return;
            update_operation_labels ();
            refresh_presentation ();
        }

        public void release_row_job_variant_changed () {
            if (row_disposed)
                return;
            retry_action = ReleaseRowRetryAction.NONE;
            operation_error_message = null;
            refresh_presentation ();
        }

        public void release_row_job_release_changed () {
            if (row_disposed)
                return;
            load_build_choices ();
            retry_action = ReleaseRowRetryAction.NONE;
            operation_error_message = null;
            actions_button.update_property (
                Gtk.AccessibleProperty.LABEL,
                _("Actions for %s").printf (job.title),
                -1
            );
            refresh_presentation ();
        }

        ReleaseRowPresentation current_presentation () {
            var has_directory = job.install_location != "" &&
                FileUtils.test (job.install_location, FileTest.IS_DIR);
            var state = job.state;
            if (installed_entry != null && job.tool is Models.Tools.ProviderTool) {
                // A provider's current layout is unnecessary for operations on
                // the precise directory already resolved from local inventory.
                Posix.Stat status;
                has_directory = Posix.lstat (job.install_location, out status) == 0 &&
                    Posix.S_ISDIR (status.st_mode);
                if (!is_busy_state (state)) {
                    if (!has_directory)
                        state = Services.InstallJob.State.NOT_INSTALLED;
                    else if (state == Services.InstallJob.State.NOT_INSTALLED)
                        state = Services.InstallJob.State.UP_TO_DATE;
                }
            }
            return ReleaseRowPresentation.evaluate (
                state,
                job.step,
                supports_update_check (),
                has_directory,
                job.canceled,
                job.mode != Services.InstallJob.Mode.VERSIONED,
                usage_count () > 0,
                release_action_available && tinker_game_platform_error () == null,
                retry_action,
                installed_entry != null
            );
        }

        string? tinker_game_platform_error () {
            return job.mode == Services.InstallJob.Mode.TINKER_GAME
                ? Services.TinkerGameWorkflow.get_platform_error (job.tool.group.launcher)
                : null;
        }

        public static string release_display_title (Services.InstallJob job, Models.Release? release_details = null) {
            var context = job.steam_tinker_launch_context;
            if (context != null)
                return latest_title (context.local_date != "" ? context.local_date : context.latest_date);
            var release = release_details ?? job.release;
            if (job.mode == Services.InstallJob.Mode.LATEST)
                return latest_title (release_version (release));
            var title = release.title != "" ? release.title : job.title;
            return release.is_preview ? _("Preview (%s)").printf (title) : title;
        }

        static string release_version (Models.Release release) {
            return release.source_tag != "" ? release.source_tag : release.title;
        }

        static string latest_title (string version) {
            return version != "" ? _("Latest (%s)").printf (version) : _("Latest");
        }

        string? find_available_latest_version (Models.InstalledToolEntry installed) {
            if (update_checked)
                return checked_update_version;
            var candidate = installed_entry == null ? job.release : job.tool.release_catalog?.latest_release_for_installation ();
            if (candidate == null || (installed.tag == "" && installed.release_id == ""))
                return null;
            var version = release_version (candidate);
            if (installed.tag == version || installed.tag == candidate.title ||
                (installed.release_id != "" && installed.release_id == candidate.upstream_release_id))
                return null;
            var chosen = Models.VariantSelector.resolve_installation_variant (
                candidate, installed.variant_id != "" ? installed.variant_id : job.selected_variant_id,
                job.selected_variant_name, Globals.CPU_CAPABILITIES
            ).variant;
            return chosen?.resolved_asset ()?.is_archive () == true ? version : null;
        }

        string? install_explanation () {
            switch (job.mode) {
            case Services.InstallJob.Mode.LATEST:
                return _("Eligible for ProtonPlus updates.");
            case Services.InstallJob.Mode.TINKER_GAME:
                return _("ProtonPlus updates this installation in place.");
            case Services.InstallJob.Mode.STEAM_TINKER_LAUNCH:
                return _("Update this installation from the release menu.");
            default:
                return (job.tool is Models.Tools.ProviderTool) ? _("Stays on this version.") : null;
            }
        }

        internal void set_checked_update (Models.Release? release) {
            update_checked = true;
            update_status_unknown = false;
            checked_update_version = release != null ? release_version (release) : null;
            refresh_presentation ();
        }

        internal void set_update_status_unknown () {
            update_status_unknown = true;
            update_checked = true;
            checked_update_version = null;
            refresh_presentation ();
        }

        internal bool needs_cached_release_details () {
            return !row_disposed && installed_entry != null && !release_details_available;
        }

        internal void apply_cached_release_details (Gee.Iterable<Models.Release> releases) {
            if (!needs_cached_release_details () || get_parent () == null)
                return;
            var inventory = job.tool.group.installed_tool_inventory;
            var release = inventory.find_installed_release (job.tool, (!) installed_entry, releases);
            if (release == null)
                return;
            // Keep the selected menu item intact if a disk read finishes while the menu is open.
            if (actions_popover.get_visible ())
                pending_installed_release_details = release;
            else
                set_installed_release_details (release);
        }

        void set_installed_release_details (Models.Release release) {
            installed_release_details = release;
            release_details_available = true;
            refresh_presentation ();
        }

        public static string release_display_timestamp (Services.InstallJob job) {
            return job.mode == Services.InstallJob.Mode.VERSIONED
                ? Utils.format_timestamp (job.release.release_date)
                : "";
        }

        public void set_release_action_available (bool available) {
            if (release_action_available == available)
                return;
            release_action_available = available;
            retry_action = ReleaseRowRetryAction.NONE;
            if (!row_disposed)
                refresh_presentation ();
        }

        bool supports_update_check () {
            return job.mode == Services.InstallJob.Mode.LATEST ||
                job.mode == Services.InstallJob.Mode.TINKER_GAME || job.steam_tinker_launch_context != null;
        }

        int usage_count () {
            return job.tool.group.launcher.get_installed_tool_usage_count (
                job.get_usage_identifier (), job.install_location
            );
        }

        void refresh_presentation () {
            var focused = get_focused_widget ();
            var replace_focus = focused != null &&
                (focused == input_box || ((!) focused).is_ancestor (input_box) ||
                 focused == actions_popover || ((!) focused).is_ancestor (actions_popover));
            var presentation = current_presentation ();

            primary_button.set_sensitive (!action_request_in_progress);
            progress_button.set_visible (
                presentation.primary_action == ReleaseRowPrimaryAction.PROGRESS
            );
            if (!progress_button.visible)
                info_popover.popdown ();
            cancel_button.set_visible (presentation.show_cancel);
            cancel_button.set_sensitive (presentation.cancel_enabled);
            update_cancel_accessibility ();
            refresh_build_picker (presentation);
            rebuild_actions_menu (presentation);
            update_progress_pulse (presentation);
            refresh_status_text (presentation);

            if (replace_focus && !is_valid_focus_target (focused))
                focus_replacement ();
        }

        void configure_primary_action (ReleaseRowPrimaryAction action) {
            switch (action) {
            case ReleaseRowPrimaryAction.INSTALL:
                primary_button.set_label (_("Install"));
                primary_button.set_tooltip_text (_("Install %s").printf (job.title));
                primary_button.update_property (
                    Gtk.AccessibleProperty.LABEL,
                    _("Install %s").printf (job.title),
                    -1
                );
                break;
            case ReleaseRowPrimaryAction.RETRY:
                primary_button.set_label (_("Retry"));
                primary_button.set_tooltip_text (_("Retry %s").printf (get_title ()));
                primary_button.update_property (
                    Gtk.AccessibleProperty.LABEL,
                    _("Retry %s").printf (get_title ()),
                    -1
                );
                break;
            default:
                break;
            }
        }

        void update_cancel_accessibility () {
            var label = job.canceled
                ? _("Cancelling %s").printf (job.title)
                : _("Cancel %s").printf (job.title);
            cancel_button.set_tooltip_text (label);
            cancel_button.update_property (
                Gtk.AccessibleProperty.LABEL, label, -1
            );
        }

        void rebuild_actions_menu (ReleaseRowPresentation presentation) {
            var release = installed_release_details ?? job.release;
            changelog_action.set_enabled (!action_request_in_progress);
            games_action.set_enabled (!action_request_in_progress);
            open_release_page_action.set_enabled (
                release_details_available && release.page_url != "" && !action_request_in_progress
            );
            update_action.set_enabled (
                presentation.show_update_action && !action_request_in_progress
            );
            open_folder_action.set_enabled (
                presentation.show_open_folder && !action_request_in_progress
            );
            delete_action.set_enabled (
                presentation.show_delete && !action_request_in_progress
            );

            var menu = new Menu ();
            var details_section = new Menu ();
            if (release_details_available)
                details_section.append (_("View _Changelog"), "release.changelog");
            if (release_details_available && release.page_url != "") {
                details_section.append (
                    _("Open Release Page"), "release.open-release-page"
                );
            }
            if (job.tool.group.launcher is Models.Launchers.Steam) {
                details_section.append (
                    _("_Games Using This Tool"), "release.games"
                );
            }
            if (details_section.get_n_items () > 0)
                menu.append_section (null, details_section);

            var management_section = new Menu ();
            if (has_legacy_installation ()) {
                management_section.append (_("Copy SteamTinkerLaunch Settings…"), "release.migrate");
            }
            migrate_action.set_enabled (!action_request_in_progress && !is_busy_state (job.state));
            if (presentation.show_update_action) {
                var label = retry_action == ReleaseRowRetryAction.UPDATE
                    ? _("Retry")
                    : presentation.update_available && installed_entry == null
                        ? _("Update")
                        : _("_Check for Updates");
                management_section.append (label, "release.update");
            }
            if (presentation.show_open_folder)
                management_section.append (_("_Open Install Folder"), "release.open-folder");
            if (presentation.show_delete)
                management_section.append (_("_Uninstall…"), "release.delete");
            if (management_section.get_n_items () > 0)
                menu.append_section (null, management_section);
            actions_popover.set_menu_model (menu);

            var show_menu = presentation.show_menu && (installed_entry == null || menu.get_n_items () > 0);
            actions_button.set_visible (show_menu);
            actions_button.set_sensitive (show_menu && !action_request_in_progress);
            if (!show_menu)
                actions_button.popdown ();
        }

        Gtk.Widget? get_focused_widget () {
            var root = get_root () as Gtk.Root;
            return root?.get_focus ();
        }

        bool is_valid_focus_target (Gtk.Widget? widget) {
            return widget != null && ((!) widget).get_root () != null &&
                ((!) widget).get_mapped () && ((!) widget).is_visible () &&
                ((!) widget).is_sensitive () && ((!) widget).get_focusable ();
        }

        void focus_replacement () {
            var replacement = find_focusable_action (null, true);
            if (replacement != null)
                ((!) replacement).grab_focus ();
            else
                grab_focus ();
        }

        void refresh_status_text (ReleaseRowPresentation presentation) {
            var details = new Gee.ArrayList<string> ();
            var provider = job.tool as Models.Tools.ProviderTool;
            var title = installed_entry?.display_title ?? release_display_title (job);
            string? available_version = null;
            if (job.mode == Services.InstallJob.Mode.LATEST && provider != null) {
                var inventory = job.tool.group.installed_tool_inventory;
                var installed = installed_entry ?? inventory.get_installation_for_path (job.install_location);
                if (installed != null && inventory.is_latest_installation (installed, provider)) {
                    var installed_release = installed.tag == "" ? inventory.find_installed_release (job.tool, installed) : null;
                    title = latest_title (installed_release != null ? release_version (installed_release) : installed.tag);
                    available_version = find_available_latest_version (installed);
                } else if (presentation.installed) {
                    title = latest_title ("");
                }
            } else if (job.steam_tinker_launch_context != null) {
                var context = (!) job.steam_tinker_launch_context;
                if (context.local_date != "")
                    title = latest_title (context.local_date);
                if (presentation.update_available && context.latest_date != "" && context.local_date != context.latest_date)
                    available_version = context.latest_date;
            } else if (installed_entry != null && job.mode == Services.InstallJob.Mode.TINKER_GAME) {
                var catalog = job.tool.release_catalog;
                if (update_checked)
                    available_version = checked_update_version;
                else if (catalog != null && catalog.releases.size > 0 && installed_entry.release_id != "" &&
                    installed_entry.release_id != catalog.releases[0].upstream_release_id)
                    available_version = release_version (catalog.releases[0]);
            }
            if (show_tool_title && (job.mode == Services.InstallJob.Mode.LATEST || job.steam_tinker_launch_context != null))
                title = _("%s — %s").printf (job.tool.title, title);
            set_title (Markup.escape_text (title));
            show_inline_update = (show_tool_title || job.mode == Services.InstallJob.Mode.LATEST) &&
                presentation.show_update_action &&
                available_version != null && available_version != "";
            if (show_inline_update) {
                var label = _("Update to %s").printf ((!) available_version);
                primary_button.label = _("Update");
                primary_button.tooltip_text = label;
                primary_button.update_property (Gtk.AccessibleProperty.LABEL, label, -1);
            } else {
                configure_primary_action (presentation.primary_action);
            }
            primary_button.visible = show_inline_update ||
                presentation.primary_action == ReleaseRowPrimaryAction.INSTALL ||
                presentation.primary_action == ReleaseRowPrimaryAction.RETRY;

            var target_version = update_target_version ();
            target_version_label.set_visible (target_version != "");
            target_version_label.set_label (target_version != "" ? _("Target version: %s").printf (target_version) : "");

            if (presentation.busy)
                details.add (operation_step_text ());
            if (job.selected_variant_name != null &&
                (installed_entry != null || (provider != null && provider.definition.has_release_variant_sets)))
                details.add (Utils.safe_translate ((!) job.selected_variant_name));
            if (installed_entry != null && job.mode != Services.InstallJob.Mode.LATEST &&
                installed_entry.tag != "" && installed_entry.tag != installed_entry.display_title)
                details.add (installed_entry.tag);
            if (installed_entry != null && installed_entry.directory_name != installed_entry.display_title &&
                installed_entry.directory_name != installed_entry.tag)
                details.add (installed_entry.directory_name);
            if (!presentation.busy) {
                if (retry_action != ReleaseRowRetryAction.NONE)
                    details.add (_("Failed"));
                if (operation_error_message != null)
                    details.add ((!) operation_error_message);
                if (available_version != null && available_version != "")
                    details.add (_("Update available: %s").printf (available_version));
                else if (job.state == Services.InstallJob.State.UPDATE_AVAILABLE && installed_entry == null)
                    details.add (_("Update available"));
                else if (presentation.installed)
                    details.add (_("Installed"));
                if (update_status_unknown)
                    details.add (_("Update status unknown"));

                var platform_error = tinker_game_platform_error ();
                if (platform_error != null)
                    details.add ((!) platform_error);
                else if (presentation.unavailable)
                    details.add (_("Unavailable for the selected variant"));

                if (presentation.in_use) {
                    var current_usage_count = usage_count ();
                    details.add (ngettext (
                        "Selected by %i game", "Selected by %i games", current_usage_count
                    ).printf (current_usage_count));
                }
            }

            var status = string.joinv (" · ", details.to_array ());
            var date = presentation.busy ? "" : release_display_timestamp (job);
            var subtitle = date != "" && status != "" ? "%s · %s".printf (date, status)
                : date != "" ? date : status;
            if (presentation.primary_action == ReleaseRowPrimaryAction.INSTALL ||
                presentation.primary_action == ReleaseRowPrimaryAction.RETRY) {
                var explanation = install_explanation ();
                if (explanation != null)
                    subtitle = subtitle != "" ? "%s\n%s".printf (subtitle, explanation) : explanation;
            }
            set_subtitle (Markup.escape_text (subtitle));
            set_tooltip_text (operation_error_message);
            update_property (
                Gtk.AccessibleProperty.DESCRIPTION,
                !release_details_available && !actions_button.visible ? subtitle
                : subtitle != ""
                    ? (release_details_available ? _("%s. Open Release Details") : _("%s. Open Tool Actions")).printf (subtitle)
                    : (release_details_available ? _("Open Release Details") : _("Tool Actions")),
                -1
            );
        }

        string update_target_version () {
            if (job.state != Services.InstallJob.State.BUSY_UPDATING ||
                job.step == Services.InstallJob.Step.NOTHING || job.step == Services.InstallJob.Step.CHECKING_RELEASE)
                return "";
            var context = job.steam_tinker_launch_context;
            return context != null ? context.latest_date : release_version (job.release);
        }

        string operation_step_text () {
            if (job.canceled)
                return _("Cancelling");
            switch (job.step) {
            case Services.InstallJob.Step.CHECKING_RELEASE:
                return _("Checking for a release");
            case Services.InstallJob.Step.DOWNLOADING:
                return job.download_status;
            case Services.InstallJob.Step.VERIFYING_SHARED:
                return _("Verifying shared files");
            case Services.InstallJob.Step.LINKING:
                return _("Linking");
            case Services.InstallJob.Step.EXTRACTING:
                return _("Extracting");
            case Services.InstallJob.Step.MOVING:
                return _("Moving");
            case Services.InstallJob.Step.REMOVING:
                return _("Removing");
            case Services.InstallJob.Step.FINALIZING:
                return _("Finalizing the update");
            default:
                if (job.state == Services.InstallJob.State.BUSY_UPDATING)
                    return _("Preparing update");
                if (job.state == Services.InstallJob.State.BUSY_REMOVING)
                    return _("Removing");
                return _("Preparing installation");
            }
        }

        void update_progress_pulse (ReleaseRowPresentation presentation) {
            if (presentation.progress_indeterminate &&
                progress_pulse_timeout_id == 0) {
                progress_bar.reset_property (Gtk.AccessibleProperty.VALUE_NOW);
                progress_bar.pulse (0.01);
                progress_pulse_timeout_id = start_progress_pulse_timeout (this);
            } else if (!presentation.progress_indeterminate) {
                stop_progress_pulse ();
            }
        }

        static uint start_progress_pulse_timeout (ReleaseRow owner) {
            var owner_ref = WeakRef (owner);
            return Timeout.add (16, () => {
                    var row = owner_ref.get () as ReleaseRow;
                    if (row == null || ((!) row).row_disposed)
                        return Source.REMOVE;
                    ((!) row).progress_bar.pulse (0.01);
                    return Source.CONTINUE;
                });
        }

        void stop_progress_pulse () {
            if (progress_pulse_timeout_id == 0)
                return;
            Source.remove (progress_pulse_timeout_id);
            progress_pulse_timeout_id = 0;
        }

        public void release_row_job_progress_changed () {
            if (row_disposed)
                return;
            if (job.step == Services.InstallJob.Step.DOWNLOADING && update_operation_labels () && is_busy_state (job.state))
                refresh_status_text (current_presentation ());

            if (job.is_percent && job.progress != null) {
                var percentage = double.parse (job.progress.replace ("%", ""));
                progress_bar.fraction = percentage / 100.0;
                progress_bar.update_property (
                    Gtk.AccessibleProperty.VALUE_NOW, percentage,
                    Gtk.AccessibleProperty.VALUE_TEXT, job.progress,
                    -1
                );
            } else if (current_presentation ().progress_indeterminate) {
                progress_bar.reset_property (Gtk.AccessibleProperty.VALUE_NOW);
                progress_bar.update_property (
                    Gtk.AccessibleProperty.VALUE_TEXT,
                    operation_step_text (),
                    -1
                );
            }

            speed_label.set_label (_("Speed: %s/s").printf (
                format_size (
                    (int64) (job.speed_kbps * 1024)
                )
            ));
            time_label.set_label (job.seconds_remaining >= 0
                ? _("Remaining time: %s").printf (
                    format_time (job.seconds_remaining)
                )
                : _("Remaining time: --"));
        }

        string format_time (double seconds) {
            int total = (int) seconds;
            int hours = total / 3600;
            int minutes = (total % 3600) / 60;
            int remaining_seconds = total % 60;
            if (hours > 0)
                return _("%dh %dm %ds").printf (
                    hours, minutes, remaining_seconds
                );
            if (minutes > 0)
                return _("%dm %ds").printf (minutes, remaining_seconds);
            return _("%ds").printf (remaining_seconds);
        }

        void primary_button_clicked () {
            if (action_request_in_progress || row_disposed)
                return;
            if (show_inline_update) {
                request_update ();
                return;
            }
            job.refresh_state ();
            switch (current_presentation ().primary_action) {
            case ReleaseRowPrimaryAction.INSTALL:
                install_button_clicked ();
                break;
            case ReleaseRowPrimaryAction.RETRY:
                if (retry_action == ReleaseRowRetryAction.INSTALL)
                    install_button_clicked ();
                break;
            default:
                break;
            }
        }

        void request_update () {
            if (action_request_in_progress || row_disposed)
                return;
            job.refresh_state ();
            if (current_presentation ().show_update_action)
                begin_update ();
        }

        void begin_update () {
            retry_action = ReleaseRowRetryAction.NONE;
            operation_error_message = null;
            update_action_request_state (true);
            run_update (job, this);
        }

        static void run_update (
            Services.InstallJob operation_job,
            ReleaseRow owner
        ) {
            var owner_ref = WeakRef (owner);
            operation_job.update.begin ((obj, res) => {
                var code = operation_job.update.end (res);
                if (code == ReturnCode.RUNNER_UPDATED)
                    Utils.DownloadManager.instance.tool_updated (
                        operation_job, true
                    );
                else if (code == ReturnCode.NOTHING_TO_UPDATE)
                    Utils.DownloadManager.instance.tool_updated (
                        operation_job, false
                    );

                var row = owner_ref.get () as ReleaseRow;
                if (row == null || ((!) row).row_disposed)
                    return;
                ((!) row).retry_action = code != ReturnCode.RUNNER_UPDATED &&
                    code != ReturnCode.NOTHING_TO_UPDATE &&
                    !operation_job.canceled
                    ? ReleaseRowRetryAction.UPDATE
                    : ReleaseRowRetryAction.NONE;
                ((!) row).operation_error_message = ((!) row).retry_action != ReleaseRowRetryAction.NONE
                    ? ReleaseRowPresentation.failure_message (code, operation_job.error_message)
                    : null;
                ((!) row).update_action_request_state (false);
                if (code != ReturnCode.RUNNER_UPDATED &&
                    code != ReturnCode.NOTHING_TO_UPDATE &&
                    !operation_job.canceled) {
                    warning (
                        "Failed to update %s: %s",
                        operation_job.title,
                        operation_job.error_message ?? get_return_code_message (code)
                    );
                }
            });
        }

        void open_folder () {
            if (action_request_in_progress || row_disposed)
                return;
            job.refresh_state ();
            if (current_presentation ().show_open_folder)
                Utils.System.open_path (job.install_location);
        }

        protected virtual void install_button_clicked () {
            if (action_request_in_progress || row_disposed)
                return;
            retry_action = ReleaseRowRetryAction.NONE;
            operation_error_message = null;
            update_action_request_state (true);
            var owner = WeakRef (this);
            run_install.begin (job, () => owner.get () as ReleaseRow);
        }

        private delegate ReleaseRow? ResolveInstallRow ();

        static bool install_request_is_current (ReleaseRow? row, Services.InstallJob operation_job, string path) {
            return row != null && !row.row_disposed && row.get_mapped () && row.job == operation_job &&
                !operation_job.canceled && operation_job.install_location == path;
        }

        static async void run_install (Services.InstallJob operation_job, owned ResolveInstallRow resolve_row) {
            var code = yield operation_job.install ();
            var attempted = new Gee.HashSet<string> ();
            bool declined = false;
            string? grant_error = null;
            while (operation_job.flatpak_storage_grant != null) {
                var grant = (!) operation_job.flatpak_storage_grant;
                operation_job.flatpak_storage_grant = null;
                var path = operation_job.install_location;
                var row = resolve_row ();
                if (!install_request_is_current (row, operation_job, path)) {
                    declined = true;
                    break;
                }
                if (!attempted.add (grant.app_id))
                    break;
                try {
                    var accepted = yield StorageAccessDialog.request ((!) row, grant,
                        () => install_request_is_current (resolve_row (), operation_job, path));
                    if (!accepted || !install_request_is_current (resolve_row (), operation_job, path)) {
                        declined = true;
                        break;
                    }
                } catch (Error error) {
                    grant_error = error.message;
                    break;
                }
                code = yield operation_job.install ();
            }

            var row = resolve_row ();
            if (row == null || row.row_disposed || row.job != operation_job)
                return;
            bool failed = code != ReturnCode.RUNNER_INSTALLED && !declined && !operation_job.canceled;
            row.retry_action = failed ? ReleaseRowRetryAction.INSTALL : ReleaseRowRetryAction.NONE;
            var detail = grant_error ?? operation_job.error_message;
            row.operation_error_message = failed ? ReleaseRowPresentation.failure_message (code, detail) : null;
            row.update_action_request_state (false);
            if (failed) {
                var window = row.get_root () as ProtonPlus.Widgets.Window;
                if (window != null)
                    window.main_box.send_toast ("%s: %s".printf (
                        attempted.is_empty ? _("Download failed") : _("Installation failed"),
                        Markup.escape_text (operation_job.displayed_title)
                    ));
                warning ("Failed to install %s: %s", operation_job.title, detail ?? get_return_code_message (code));
            }
        }

        void request_removal () {
            if (action_request_in_progress || row_disposed)
                return;
            job.refresh_state ();
            if (!current_presentation ().show_delete)
                return;

            update_action_request_state (true);
            var dialog = new RemoveDialog (job);
            customize_remove_dialog (dialog);
            track_removal_dialog (dialog, this);
            var root = get_root () as Gtk.Window;
            if (root != null)
                ProtonPlus.Widgets.Window.present_dialog_for_controller (
                    dialog, (!) root
                );
            else
                update_action_request_state (false);
        }

        static void track_removal_dialog (RemoveDialog dialog, ReleaseRow owner) {
            var owner_ref = WeakRef (owner);
            dialog.closed.connect (() => {
                var row = owner_ref.get () as ReleaseRow;
                if (row != null && !((!) row).row_disposed)
                    ((!) row).update_action_request_state (false);
            });
        }

        protected virtual void customize_remove_dialog (RemoveDialog dialog) {}

        protected void update_action_request_state (bool in_progress) {
            action_request_in_progress = in_progress;
            if (!row_disposed)
                refresh_presentation ();
        }

        internal void refresh_installed_state () {
            job.refresh_state ();
            refresh_usage_pill ();
        }

        public void refresh_usage_pill () {
            if (!row_disposed)
                refresh_presentation ();
        }

        bool is_busy_state (Services.InstallJob.State state) {
            return state == Services.InstallJob.State.BUSY_INSTALLING ||
                state == Services.InstallJob.State.BUSY_UPDATING ||
                state == Services.InstallJob.State.BUSY_REMOVING;
        }

    }
}
