namespace AppTests.ApplicationActionTest {
    public void register_tests () {
        Test.add_func (
            "/application/actions-and-accelerators",
            test_actions_and_accelerators
        );
        Test.add_func (
            "/application/shortcut-reference-actions",
            test_shortcut_reference_actions
        );
        Test.add_func ("/application/steam-window-mode", test_steam_window_mode);
    }

    private void test_steam_window_mode () {
        const string shortcut_game_id = "13880463985712562176";
        assert (ProtonPlus.Widgets.Application.get_window_launch_mode (null, "gamescope", null, null)
            == ProtonPlus.Widgets.WindowLaunchMode.SAVED);
        assert (ProtonPlus.Widgets.Application.get_window_launch_mode ("0", "KDE", null, null)
            == ProtonPlus.Widgets.WindowLaunchMode.SAVED);
        assert (ProtonPlus.Widgets.Application.get_window_launch_mode ("invalid", "KDE", null, null)
            == ProtonPlus.Widgets.WindowLaunchMode.SAVED);
        assert (ProtonPlus.Widgets.Application.get_window_launch_mode (shortcut_game_id, "KDE", "plasma", null)
            == ProtonPlus.Widgets.WindowLaunchMode.MAXIMIZED);
        assert (ProtonPlus.Widgets.Application.get_window_launch_mode (shortcut_game_id, null, "Gamescope", null)
            == ProtonPlus.Widgets.WindowLaunchMode.FULLSCREEN);
    }

    private void test_actions_and_accelerators () {
        var application = new ProtonPlus.Widgets.Application ();

        assert (application.lookup_action ("preferences") != null);
        assert (application.lookup_action ("help") != null);
        assert (application.lookup_action ("quit") != null);

        var actions = new string[] {
            "app.preferences",
            "app.help",
            "app.quit",
            "win.search",
            "win.show-help-overlay",
            "win.navigate-back"
        };
        var expected = new string[] {
            "<Control>comma",
            "F1",
            "<Control>q",
            "<Control>f",
            "<Control>question",
            "<Alt>Left"
        };
        var accelerators = new Gee.HashSet<string> ();

        for (var i = 0; i < actions.length; i++) {
            var assigned = application.get_accels_for_action (actions[i]);
            assert_cmpuint (assigned.length, CompareOperator.EQ, 1);
            assert_cmpstr (assigned[0], CompareOperator.EQ, expected[i]);
            assert (!accelerators.contains (assigned[0]));
            accelerators.add (assigned[0]);
        }
    }

    private void test_shortcut_reference_actions () {
        try {
            var data = resources_lookup_data (
                "/com/vysp3r/ProtonPlus/gtk/help-overlay.ui",
                ResourceLookupFlags.NONE
            );
            var contents = ProtonPlus.Utils.bytes_to_string (
                data.get_data ()
            );
            foreach (var action in new string[] {
                "app.preferences",
                "app.help",
                "app.quit",
                "win.search",
                "win.show-help-overlay",
                "win.navigate-back"
            }) {
                assert (contents.contains (action));
            }
        } catch (Error e) {
            assert_not_reached ();
        }
    }
}
