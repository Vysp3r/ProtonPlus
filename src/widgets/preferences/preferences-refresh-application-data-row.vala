namespace ProtonPlus.Widgets.Preferences {
    public class RefreshApplicationDataRow : Adw.ActionRow {
        construct {
            var refresh_button = new Gtk.Button.from_icon_name ("view-refresh-symbolic");
            refresh_button.add_css_class ("flat");
            refresh_button.set_valign (Gtk.Align.CENTER);
            refresh_button.set_tooltip_text (_("Refresh application data"));
            refresh_button.update_property (
                Gtk.AccessibleProperty.LABEL, _("Refresh application data"), -1
            );
            refresh_button.action_name = "app.reload";

            set_title (_ ("Refresh application data"));
            set_subtitle (_ ("Refreshes the launchers, tools and games"));
            add_suffix (refresh_button);
            set_activatable_widget (refresh_button);
        }

        public RefreshApplicationDataRow () {
        }
    }
}
