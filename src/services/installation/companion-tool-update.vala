namespace ProtonPlus.Services {
    // Local identity captured before upstream lookup and compared again under
    // the destination lock and immediately before replacing the installation.
    internal class CompanionSlotSnapshot : Object {
        private Posix.Stat directory;
        private string metadata;
        private string manifest;
        public string location { get; private set; }
        public string steam_key { get; private set; }

        private CompanionSlotSnapshot () {}

        public static CompanionSlotSnapshot? read (string path) {
            var result = new CompanionSlotSnapshot ();
            if (Posix.lstat (path, out result.directory) != 0 || !Posix.S_ISDIR (result.directory.st_mode))
                return null;
            try {
                result.metadata = Utils.Filesystem.read_regular_text (Path.build_filename (path, Utils.Metadata.FILENAME));
                result.manifest = Utils.Filesystem.read_regular_text (Path.build_filename (path, "compatibilitytool.vdf"));
            } catch (Error e) {
                return null;
            }
            var tool = Utils.VDF.CompatibilityToolLoader.try_from_paths (path, path);
            if (tool == null)
                return null;
            result.steam_key = tool.internal_title;
            result.location = path;
            return result;
        }

        public bool matches (string path) {
            var current = read (path);
            return current != null && current.directory.st_ino == directory.st_ino &&
                current.directory.st_dev == directory.st_dev && current.metadata == metadata &&
                current.manifest == manifest;
        }

        public static string asset_identity (InstallJob job) {
            var asset = job.selected_asset;
            var identity = asset.to_json (true);
            identity.set_string_member ("release_id", job.release.upstream_release_id);
            identity.set_string_member ("tag", job.release.source_tag);
            var node = new Json.Node (Json.NodeType.OBJECT);
            node.set_object (identity);
            return Json.to_string (node, false);
        }
    }

    internal class CompanionToolSlot : Object {
        public Models.Tools.ProviderTool tool;
        public Models.InstalledToolEntry entry;
        public bool legacy_backup;
        public bool recovery;
        public string path;
        public CompanionSlotSnapshot? snapshot;
        public CompanionSlotSnapshot? recovery_peer;
        public string? journal;
        public bool journal_present;
        public string? expected_variant;
        public ReturnCode code;
        public Models.Release? release;
        public string variant_id = "";
        public string? receipt_warning;
        public string? error;

        public CompanionToolSlot (Models.Tools.ProviderTool tool, Models.InstalledToolEntry entry, string path,
            bool legacy_backup = false) {
            this.tool = tool;
            this.entry = entry;
            this.path = path;
            this.legacy_backup = legacy_backup;
        }

        public bool matches_journal () {
            var receipt = StandardArchiveWorkflow.replacement_receipt (path);
            if (!journal_present)
                return !FileUtils.test (receipt, FileTest.EXISTS | FileTest.IS_SYMLINK);
            try {
                return journal != null && journal == Utils.Filesystem.read_regular_text (receipt);
            } catch (Error e) {
                return false;
            }
        }
    }
}
