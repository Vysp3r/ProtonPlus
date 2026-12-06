namespace ProtonPlus {
    public static int main (string[] args) {
        if (FileUtils.test ("/.flatpak-info", FileTest.IS_REGULAR)) {
            var host_config_dir = Environment.get_variable ("HOST_XDG_CONFIG_HOME");
            if (host_config_dir == null || ((!) host_config_dir).strip () == "") {
                Environment.set_variable (
                    "HOST_XDG_CONFIG_HOME",
                    Path.build_filename (Environment.get_home_dir (), ".config"),
                    true
                );
            }
        }

        var dev_mode = args.length == 2 && args[1] == "--dev";
        if (args.length > 1 && !dev_mode)
            return CLI.Handler.run_process (args);

        var application = new Widgets.Application (dev_mode);
        int status = application.run (dev_mode ? args[0:1] : args);
        return status;
    }
}
