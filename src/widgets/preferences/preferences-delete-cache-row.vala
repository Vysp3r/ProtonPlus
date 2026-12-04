namespace ProtonPlus.Widgets.Preferences {
    using ProtonPlus.Utils;
    public class DeleteCacheRow : Adw.ActionRow {
        Gtk.Button delete_button;
        Gtk.Spinner spinner;
        bool clearing = false;

        public signal void clear_finished (bool success);

        construct {
            delete_button = new Gtk.Button.from_icon_name ("user-trash-symbolic");
            delete_button.add_css_class ("flat");
            delete_button.add_css_class ("destructive-action");
            delete_button.set_valign (Gtk.Align.CENTER);
            delete_button.set_tooltip_text (_("Clear cache"));
            delete_button.update_property (
                Gtk.AccessibleProperty.LABEL, _("Clear cache"), -1
            );
            delete_button.clicked.connect (confirm_clear);

            spinner = new Gtk.Spinner ();

            set_title (_("Clear cache"));
            set_subtitle (_("Remove cached releases, archives, and unfinished downloads"));
            add_suffix (delete_button);
            set_activatable_widget (delete_button);
        }

        void confirm_clear () {
            if (clearing)
                return;

            var dialog = new Adw.AlertDialog (
                _("Clear cached files?"),
                _("ProtonPlus will remove cached releases, archives, and unfinished downloads after active operations finish.")
            );
            dialog.add_response ("cancel", _("Cancel"));
            dialog.add_response ("clear", _("Clear cache"));
            dialog.set_default_response ("cancel");
            dialog.set_close_response ("cancel");
            dialog.set_response_appearance ("clear", Adw.ResponseAppearance.DESTRUCTIVE);
            dialog.response["clear"].connect (() => clear_cache.begin ());
            Window.present_dialog_for_controller (dialog, this);
        }

        async void clear_cache () {
            clearing = true;
            delete_button.set_sensitive (false);
            delete_button.set_child (spinner);
            spinner.start ();

            var success = yield CacheManager.clear_cache ();
            if (!success)
                warning ("Could not clear and recreate the cache directory.");

            spinner.stop ();
            delete_button.set_icon_name ("user-trash-symbolic");
            delete_button.set_sensitive (true);
            clearing = false;
            clear_finished (success);
        }
    }
}
