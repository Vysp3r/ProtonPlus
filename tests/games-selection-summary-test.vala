namespace AppTests.GamesSelectionSummaryTest {
    using GLib;
    using ProtonPlus.Widgets.Games;

    private void test_summary_without_hidden_games () {
        assert (Box.format_selection_summary (1, 0) == "1 game selected");
        assert (Box.format_selection_summary (3, 0) == "3 games selected");
    }

    private void test_summary_with_hidden_games () {
        assert (Box.format_selection_summary (2, 1) ==
            "2 games selected · 1 hidden by search or filters");
        assert (Box.format_selection_summary (5, 4) ==
            "5 games selected · 4 hidden by search or filters");
    }

    public void register_tests () {
        Test.add_func ("/games-selection-summary/without-hidden", test_summary_without_hidden_games);
        Test.add_func ("/games-selection-summary/with-hidden", test_summary_with_hidden_games);
    }
}
