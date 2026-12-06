namespace ProtonPlus.Widgets.Introduction {
    using Adw;
    using Gtk;

    class Updates : Base {
        public Updates () {
            base (
                  _("Keep Everything Updated"),
                  _("ProtonPlus can automatically check for and install updates to keep your gaming experience smooth."),
                  "view-refresh-symbolic"
            );

            var updates_group = new Adw.PreferencesGroup ();
            updates_group.margin_top = 12;

            var background_updates_row = new Adw.SwitchRow () {
                title = _("Scheduled updates"),
                subtitle = _("Check for and install updates on a schedule, even when ProtonPlus is closed"),
            };
            Globals.SETTINGS.bind ("background-updates", background_updates_row, "active", SettingsBindFlags.DEFAULT);
            updates_group.add (background_updates_row);

            var background_updates_frequency_row = new Preferences.BackgroundUpdatesFrequencyRow () {
                subtitle = _("Time between scheduled update checks"),
            };
            background_updates_row.bind_property ("active", background_updates_frequency_row, "sensitive", BindingFlags.SYNC_CREATE);
            updates_group.add (background_updates_frequency_row);

            var check_updates_on_boot_row = new Adw.SwitchRow () {
                title = _("Update tools at system startup"),
                subtitle = _("Automatically check for and install updates when the system starts"),
            };
            Globals.SETTINGS.bind ("check-updates-on-boot", check_updates_on_boot_row, "active", SettingsBindFlags.DEFAULT);
            updates_group.add (check_updates_on_boot_row);
            updates_group.add (new Preferences.UpdateScheduleStatusRow ());

            var check_updates_on_launch_row = new Adw.SwitchRow () {
                title = _("Update tools when ProtonPlus starts"),
                subtitle = _("Automatically check for and install updates when ProtonPlus starts"),
            };
            Globals.SETTINGS.bind ("check-updates-on-launch", check_updates_on_launch_row, "active", SettingsBindFlags.DEFAULT);
            updates_group.add (check_updates_on_launch_row);

            this.append (updates_group);
        }
    }
}
