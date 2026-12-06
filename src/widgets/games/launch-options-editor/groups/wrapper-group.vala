using ProtonPlus.LaunchOptions;

namespace ProtonPlus.Widgets.Games.LaunchOptionsEditor.Groups {
    using Adw;

    public class WrapperGroup : BaseOptionsGroup {
        public Gtk.Stack stack { get; set; }
        Gtk.StackSwitcher switcher { get; set; }
        Wrappers.Gamescope gamescope { get; set; }
        Wrappers.Scopebuddy scopebuddy { get; set; }
        Wrappers.None none { get; set; }

        bool refreshing_controls;
        bool gamescope_available;
        bool scopebuddy_available;

        public WrapperGroup (LaunchOptionsList launch_option_handlers, LaunchOptionPresentationRegistry? presentation_registry = null) {
            base (launch_option_handlers, false, presentation_registry);
            refreshing_controls = true;
            gamescope_available = Globals.DEV_MODE || Globals.GAMESCOPE_INSTALLED;
            scopebuddy_available = Globals.DEV_MODE || Globals.SCOPEBUDDY_INSTALLED;

            this.title = _("Launch backend");
            this.description = _("Choose System default, Gamescope, or ScopeBuddy for display and launch options.");
            if (presentation_registry != null)
                presentation_registry.register ("launch-backend", this, null);

            none = new Wrappers.None (launch_option_handlers, presentation_registry);
            gamescope = new Wrappers.Gamescope (launch_option_handlers, presentation_registry);
            scopebuddy = new Wrappers.Scopebuddy (launch_option_handlers, presentation_registry);

            none.changed.connect (wrapper_control_changed);
            gamescope.changed.connect (wrapper_control_changed);
            scopebuddy.changed.connect (wrapper_control_changed);

            var gamescope_page = gamescope.create_page ();
            var scopebuddy_page = scopebuddy.create_page ();
            var none_page = none.create_page ();

            stack = new Gtk.Stack ();
            stack.set_hhomogeneous (false);
            stack.set_vhomogeneous (false);
            stack.set_transition_type (Gtk.StackTransitionType.CROSSFADE);
            stack.notify["visible-child-name"].connect (() => {
                selection_changed ();
            });

            stack.add_titled (none_page, "none", _("System default"));

            if (gamescope_available)
                stack.add_titled (gamescope_page, "gamescope", _("Gamescope"));
            else
                stack.add_named (gamescope_page, "gamescope");

            if (scopebuddy_available)
                stack.add_titled (scopebuddy_page, "scopebuddy", _("ScopeBuddy"));
            else
                stack.add_named (scopebuddy_page, "scopebuddy");

            switcher = new Gtk.StackSwitcher ();
            switcher.set_stack (stack);
            switcher.set_halign (Gtk.Align.START);
            switcher.set_tooltip_text (this.description);

            if (!gamescope_available && !scopebuddy_available)
                switcher.visible = false;

            this.add (switcher);
            this.add (stack);

            gamescope.notify["active"].connect (() => {
                if (gamescope.active && !refreshing_controls) {
                    refreshing_controls = true;
                    stack.set_visible_child_name ("gamescope");
                    refreshing_controls = false;
                }
            });

            scopebuddy.notify["active"].connect (() => {
                if (scopebuddy.active && !refreshing_controls) {
                    refreshing_controls = true;
                    stack.set_visible_child_name ("scopebuddy");
                    refreshing_controls = false;
                }
            });

            refreshing_controls = true;
            stack.set_visible_child_name ("none");
            refreshing_controls = false;
            selection_changed ();
        }

        void wrapper_control_changed () {
            if (!refreshing_controls)
                changed ();
        }

        public void load_raw_arguments (LaunchCommandParseResult parsed) {
            foreach (var wrapper in parsed.wrappers) {
                if (wrapper.wrapper_id != "gamescope" && wrapper.wrapper_id != "scopebuddy")
                    continue;
                var arguments = new StringBuilder ();
                foreach (var index in wrapper.unknown_argument_indexes) {
                    if (arguments.len > 0)
                        arguments.append_c (' ');
                    arguments.append (parsed.tokens[index].raw);
                }
                if (wrapper.wrapper_id == "gamescope")
                    gamescope.set_raw_arguments (arguments.str);
                else
                    scopebuddy.set_raw_arguments (arguments.str);
            }
        }

        void selection_changed () {
            if (refreshing_controls)
                return;

            refreshing_controls = true;

            var current_wrapper = stack.get_visible_child_name ();

            if (current_wrapper == "none") {
                none.active = true;
                gamescope.active = false;
                scopebuddy.active = false;
                gamescope.clear ();
                scopebuddy.clear ();
            } else if (current_wrapper == "gamescope") {
                gamescope.active = true;
                none.active = false;
                scopebuddy.active = false;
                scopebuddy.clear ();
            } else if (current_wrapper == "scopebuddy") {
                scopebuddy.active = true;
                none.active = false;
                gamescope.active = false;
                gamescope.clear ();
            }

            refreshing_controls = false;
            this.changed ();
        }

        public bool has_active_non_default_backend () {
            return gamescope.active || scopebuddy.active;
        }

        public string get_selected_backend_id () {
            if (gamescope.active) return "gamescope";
            if (scopebuddy.active) return "scopebuddy";
            return "";
        }

        internal void reset_controls () {
            refreshing_controls = true;
            none.active = true;
            gamescope.active = false;
            scopebuddy.active = false;
            gamescope.clear ();
            scopebuddy.clear ();
            stack.set_visible_child_name ("none");
            refreshing_controls = false;
        }

        internal void normalize_selection () {
            refreshing_controls = true;
            var selected = gamescope.active ? "gamescope"
                : (scopebuddy.active ? "scopebuddy" : "none");
            none.active = selected == "none";
            stack.set_visible_child_name (selected);
            refreshing_controls = false;
        }
    }
}
