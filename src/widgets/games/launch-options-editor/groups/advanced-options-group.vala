using ProtonPlus.LaunchOptions;

namespace ProtonPlus.Widgets.Games.LaunchOptionsEditor.Groups {
    using Adw;

    public class AdvancedOptionsGroup : BaseOptionsGroup {
        LaunchOptionArgumentList custom_arguments;

        public AdvancedOptionsGroup (
            LaunchOptionsList launch_option_handlers,
            LaunchOptionPresentationRegistry? presentation_registry = null
        ) {
            base (launch_option_handlers, false, presentation_registry);
            this.set_margin_bottom (15);
            this.title = _("Advanced options");
            this.description = _("Extra control over the final Steam launch command.");

            var metadata = (presentation_registry?.catalog ?? new LaunchOptionCatalog ())
                .lookup (LaunchOptionArgumentList.OPTION_ID);
            custom_arguments = new LaunchOptionArgumentList (metadata.title, metadata.description);
            custom_arguments.changed.connect (() => this.changed ());
            launch_option_handlers.add (custom_arguments);
            register_option (metadata.id, custom_arguments, custom_arguments);
            var environment_id = LaunchCustomEnvironmentInput.OPTION_ID;
            presentation_registry?.register_selection_source (environment_id,
                new LaunchCommandArgumentListSource (environment_id, custom_arguments));
            this.add (custom_arguments);

        }

        public void load_from_parse_result (LaunchCommandParseResult parsed) {
            custom_arguments.load_from_parse_result (parsed);
        }
    }
}
