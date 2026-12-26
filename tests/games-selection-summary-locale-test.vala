using ProtonPlus;
using ProtonPlus.Widgets.Games;

int main (string[] args) {
    // Gettext ignores LANGUAGE in the C locale.
    string? locale = null;
    foreach (var candidate in new string[] { "en_US.UTF-8", "en_GB.UTF-8", "de_DE.UTF-8" }) {
        locale = Intl.setlocale (LocaleCategory.MESSAGES, candidate);
        if (locale != null)
            break;
    }
    if (locale == null) {
        printerr ("Selection summary translations need a locale that supports LANGUAGE\n");
        return 77;
    }
    Intl.bindtextdomain (Config.APP_ID, args[1]);
    Intl.bind_textdomain_codeset (Config.APP_ID, "UTF-8");
    Intl.textdomain (Config.APP_ID);

    assert (Box.format_selection_summary (1, 0) == "1 selected-one");
    assert (Box.format_selection_summary (2, 1) == "2 selected-two · 1 hidden-one");
    assert (Box.format_selection_summary (3, 1) == "3 selected-many · 1 hidden-one");
    assert (Box.format_selection_summary (3, 2) == "3 selected-many · 2 hidden-two");
    assert (Box.format_selection_summary (3, 3) == "3 selected-many · 3 hidden-many");
    return 0;
}
