namespace AppTests.ToolUpdateSummaryTest {
    using GLib;
    using ProtonPlus.Services;

    private void test_canceled_summary_uses_singular_counts () {
        assert (ToolUpdateBatch.format_summary (1, 1, 1, true, null) ==
            "Update canceled after 1 update, 1 skip and 1 failure.");
    }

    private void test_canceled_summary_uses_plural_counts () {
        assert (ToolUpdateBatch.format_summary (2, 0, 3, true, null) ==
            "Update canceled after 2 updates, 0 skips and 3 failures.");
    }

    private void test_summary_with_problem () {
        assert (ToolUpdateBatch.format_summary (1, 2, 1, false, "GE-Proton — Download failed") ==
            "1 updated, 2 skipped, 1 failed. GE-Proton — Download failed");
    }

    private void test_summary_without_problem () {
        assert (ToolUpdateBatch.format_summary (3, 1, 0, false, null) == "3 updated, 1 skipped.");
        assert (ToolUpdateBatch.format_summary (0, 2, 0, false, null) == "Nothing to update");
    }

    public void register_tests () {
        Test.add_func ("/tool-update-summary/canceled-singular", test_canceled_summary_uses_singular_counts);
        Test.add_func ("/tool-update-summary/canceled-plural", test_canceled_summary_uses_plural_counts);
        Test.add_func ("/tool-update-summary/with-problem", test_summary_with_problem);
        Test.add_func ("/tool-update-summary/without-problem", test_summary_without_problem);
    }
}
