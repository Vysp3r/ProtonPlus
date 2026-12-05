using ProtonPlus.LaunchOptions;

namespace ProtonPlus.Widgets.Games.LaunchOptionsEditor {
    class LaunchOptionArgumentRow : Adw.EntryRow {
        public signal void remove_requested ();
        public signal void placement_changed ();

        enum Position { BEFORE, AFTER }

        string original_text;
        bool originally_before;
        bool originally_environment;
        Gtk.DropDown position;

        public bool before_command { get { return position.selected == Position.BEFORE; } }
        public bool is_environment {
            get {
                // Keep an untouched custom prefix word at its original slot.
                return before_command && (originally_environment || !originally_before || text != original_text);
            }
        }
        public int anchor {
            get {
                return before_command == originally_before && is_environment == originally_environment
                    ? source_index : -1;
            }
        }
        public int source_index { get; construct; }
        public Gtk.Label validation_label { get; private set; }
        public Gtk.ListBoxRow validation_row { get; private set; }

        public LaunchOptionArgumentRow (string value, int source_index, bool before, bool environment) {
            Object (title: _("Launch option"), source_index: source_index);
            originally_before = before;
            originally_environment = environment;
            original_text = value;
            text = value;
            Utils.TextInputMetadataPolicy.apply (this, Utils.TextInputFieldKind.COMMAND);

            var placements = new Gtk.StringList ({
                C_("Launch option placement", "Before"),
                C_("Launch option placement", "After")
            });
            // xgettext:no-c-format
            var placement_hint = _("Position relative to %command%");
            position = new Gtk.DropDown (placements, null) {
                selected = before ? Position.BEFORE : Position.AFTER,
                valign = Gtk.Align.CENTER,
                tooltip_text = placement_hint
            };
            position.update_property (Gtk.AccessibleProperty.LABEL, position.tooltip_text, -1);
            add_suffix (position);

            var remove_button = new Gtk.Button.from_icon_name ("user-trash-symbolic") {
                valign = Gtk.Align.CENTER,
                css_classes = { "flat" }
            };
            var remove_label = _("Remove launch option");
            remove_button.set_tooltip_text (remove_label);
            remove_button.update_property (Gtk.AccessibleProperty.LABEL, remove_label, -1);
            remove_button.clicked.connect (() => remove_requested ());
            add_suffix (remove_button);

            validation_label = LaunchOptionInputFeedback.create_label ();
            validation_row = new Gtk.ListBoxRow () {
                child = validation_label,
                activatable = false,
                selectable = false,
                focusable = false,
                visible = false
            };
            changed.connect (refresh_validation);
            position.notify["selected"].connect (() => {
                refresh_validation ();
                placement_changed ();
            });
        }

        public string? get_validation_diagnostic () {
            // Imported shell content can be left in place or removed.
            if (text == "" || (anchor >= 0 && text == original_text))
                return null;
            if (before_command) {
                string key;
                return LaunchCustomEnvironmentInput.read (text, out key);
            }
            var tokens = new LaunchOptionShellTokenizer ().tokenize (text);
            if (text.contains ("%command%") || (tokens.size == 1 && tokens[0].value.contains ("%command%")))
                // xgettext:no-c-format
                return _("Remove %command% from this argument.");
            if (tokens.size != 1 || tokens[0].raw != text || tokens[0].is_opaque
                || text.contains ("\n") || text.contains ("\r"))
                return _("Enter one complete argument. Use quotes around spaces and close all quotes.");
            return null;
        }

        void refresh_validation () {
            var diagnostic = get_validation_diagnostic ();
            LaunchOptionInputFeedback.update (this, validation_label, diagnostic);
            validation_row.visible = diagnostic != null;
        }
    }

    public class LaunchOptionArgumentList : Adw.ExpanderRow, ILaunchOption {
        public new signal void changed ();

        public const string OPTION_ID = "custom-game-arguments";

        public LaunchLineType line_type { get; set; default = LaunchLineType.ARGUMENT; }
        public bool is_advanced { get; set; default = true; }

        Gee.ArrayList<LaunchOptionArgumentRow> rows;
        bool refreshing;
        string loaded_source = "";

        public LaunchOptionArgumentList (string title, string subtitle) {
            Object (title: title, subtitle: subtitle, expanded: false, use_markup: false);
            set_tooltip_text (subtitle);
            rows = new Gee.ArrayList<LaunchOptionArgumentRow> ();

            var add_button = new Gtk.Button.from_icon_name ("list-add-symbolic") {
                valign = Gtk.Align.CENTER,
                css_classes = { "flat" }
            };
            var add_label = _("Add custom launch option");
            add_button.set_tooltip_text (add_label);
            add_button.update_property (Gtk.AccessibleProperty.LABEL, add_label, -1);
            add_button.clicked.connect (add_empty_argument);
            bind_property ("enable-expansion", add_button, "sensitive", BindingFlags.SYNC_CREATE);
            add_suffix (add_button);
        }

        public void load_from_parse_result (LaunchCommandParseResult parsed) {
            refreshing = true;
            loaded_source = parsed.original_input;
            remove_all_rows ();
            var environment_indexes = parsed.get_custom_environment_indexes ();
            var boundary = parsed.command_boundary_indexes.size > 0 ? parsed.command_boundary_indexes[0] : -1;
            for (var index = 0; index < parsed.tokens.size; index++) {
                var environment = index in environment_indexes;
                if (environment || parsed.is_custom_game_argument_index (index))
                    append_argument (parsed.tokens[index].raw, index, environment || index < boundary, environment);
            }
            expanded = false;
            refreshing = false;
        }

        public string[] get_raw_arguments (bool environment = false) {
            var values = new Gee.ArrayList<string> ();
            foreach (var row in rows) {
                var value = row.text;
                if (value != "" && row.is_environment == environment)
                    values.add (value);
            }
            return values.to_array ();
        }

        public int[] get_source_indexes (bool environment) {
            var indexes = new Gee.ArrayList<int> ();
            foreach (var row in rows) {
                if (row.text != "" && row.is_environment == environment)
                    indexes.add (row.anchor);
            }
            return indexes.to_array ();
        }

        public string get_loaded_source () {
            return loaded_source;
        }

        public string? get_validation_diagnostic (bool environment) {
            foreach (var row in rows) {
                if (row.is_environment != environment)
                    continue;
                var diagnostic = row.get_validation_diagnostic ();
                if (diagnostic != null)
                    return diagnostic;
            }
            return null;
        }

        void add_empty_argument () {
            var row = append_argument ("", -1, false, false);
            expanded = true;
            row.grab_focus ();
        }

        LaunchOptionArgumentRow append_argument (string value, int source_index, bool before, bool environment) {
            var row = new LaunchOptionArgumentRow (value, source_index, before, environment);
            row.changed.connect (row_changed);
            row.placement_changed.connect (row_changed);
            row.remove_requested.connect (() => remove_argument (row));
            rows.add (row);
            add_row (row);
            add_row (row.validation_row);
            return row;
        }

        void row_changed () {
            if (!refreshing)
                changed ();
        }

        void remove_argument (LaunchOptionArgumentRow row) {
            var had_value = row.text != "";
            remove (row.validation_row);
            remove (row);
            rows.remove (row);
            if (had_value && !refreshing)
                changed ();
        }

        void remove_all_rows () {
            foreach (var row in rows) {
                remove (row.validation_row);
                remove (row);
            }
            rows.clear ();
        }

        public void add_child (ILaunchOption child) {}
        public void parse_tokens (string[] tokens, bool[] consumed) {}

        public void clear () {
            var had_arguments = is_active ();
            refreshing = true;
            remove_all_rows ();
            refreshing = false;
            if (had_arguments)
                changed ();
        }

        public void append_command_segments (Gee.LinkedList<string> segments) {
            foreach (var row in rows) {
                if (row.text != "")
                    segments.add (row.text);
            }
        }

        public bool is_active () {
            return rows.any_match ((row) => row.text != "");
        }
    }
}
