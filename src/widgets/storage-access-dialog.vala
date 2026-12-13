namespace ProtonPlus.Widgets {
    internal class StorageAccessDialog {
        public static async bool request (Gtk.Widget parent, Services.FlatpakStorageGrant grant,
            owned SourceFunc? is_current = null) throws Error {
            var permission = new Adw.AlertDialog (_("Allow the launcher to read tool storage?"),
                _("%s needs access to this folder to use compatibility tools. This grants the Flatpak read-only access for your user.\n\n%s")
                    .printf (grant.launcher, grant.folder));
            permission.add_response ("cancel", _("Cancel"));
            permission.add_response ("grant", _("Grant Access and Retry"));
            permission.set_response_appearance ("grant", Adw.ResponseAppearance.SUGGESTED);
            permission.close_response = "cancel";
            Window.present_dialog_for_controller (permission, parent);
            if ((yield permission.choose (parent, null)) != "grant" || !parent.get_mapped () ||
                (is_current != null && !is_current ()))
                return false;
            yield grant.apply ();
            return true;
        }
    }
}
