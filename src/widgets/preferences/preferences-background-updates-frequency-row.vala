namespace ProtonPlus.Widgets.Preferences {
    public class UpdateScheduleStatusRow : Adw.ActionRow {
        Gtk.Button retry;

        public Utils.UpdateScheduleState schedule_state {
            set {
                switch (value) {
                    case Utils.UpdateScheduleState.APPLYING:
                        subtitle = _("Applying automatic update settings…");
                        break;
                    case Utils.UpdateScheduleState.ACTIVE:
                        subtitle = _("The automatic update timer is active.");
                        break;
                    case Utils.UpdateScheduleState.FAILED:
                        subtitle = _("Couldn’t apply the automatic update settings.");
                        break;
                    default:
                        subtitle = "";
                        break;
                }
                visible = value != Utils.UpdateScheduleState.DISABLED;
                retry.visible = value == Utils.UpdateScheduleState.FAILED;
                activatable_widget = retry.visible ? retry : null;
            }
        }

        public UpdateScheduleStatusRow () {
            title = _("Automatic Update Status");
            retry = new Gtk.Button.with_label (_("Retry")) { valign = Gtk.Align.CENTER };
            retry.clicked.connect (Utils.System.systemd_handler);
            add_suffix (retry);
            Utils.System.get_update_schedule_status ().bind_property (
                "state", this, "schedule-state", BindingFlags.SYNC_CREATE
            );
        }
    }

    public class BackgroundUpdatesFrequencyRow : Adw.ComboRow {
        class Frequency : Object {
            public string title { get; private set; }
            public int value { get; private set; }

            public Frequency (string title, int value) {
                this.title = title;
                this.value = value;
            }
        }

        construct {
            var model = new ListStore (typeof (Frequency));
            model.append (new Frequency (_ ("Every hour"), 0));
            model.append (new Frequency (_ ("Every 3 hours"), 1));
            model.append (new Frequency (_ ("Every 6 hours"), 2));
            model.append (new Frequency (_ ("Every 12 hours"), 3));

            var expression = new Gtk.PropertyExpression (typeof (Frequency), null, "title");

            var factory = new Gtk.SignalListItemFactory ();
            factory.setup.connect (factory_setup);
            factory.bind.connect (factory_bind);

            set_title (_ ("Update frequency"));
            set_model (model);
            set_expression (expression);
            set_list_factory (factory);

            var frequency = Globals.SETTINGS.get_enum ("background-updates-frequency");
            set_selected ((uint) frequency);

            notify["selected-item"].connect (selected_item_changed);
        }

        void selected_item_changed () {
            var frequency = get_selected_item () as Frequency;

            if (Globals.SETTINGS != null && frequency != null)
            Globals.SETTINGS.set_enum ("background-updates-frequency", frequency.value);
        }

        void factory_bind (Object object) {
            var list_item = object as Gtk.ListItem;
            var frequency = list_item.get_item () as Frequency;

            if (frequency != null)
            object.get_data<Gtk.Label> ("title").set_label (frequency.title);
        }

        void factory_setup (Object object) {
            var list_item = object as Gtk.ListItem;

            var title_label = new Gtk.Label (null);
            title_label.set_xalign (0.0f);
            title_label.set_max_width_chars (30);
            title_label.set_ellipsize (Pango.EllipsizeMode.END);
            title_label.set_hexpand (true);

            object.set_data ("title", title_label);

            list_item.set_child (title_label);
        }
    }
}
