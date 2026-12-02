namespace ProtonPlus.Services {
    public class OptiScalerRelease : Object {
        const string API = "https://api.github.com/repos/optiscaler/OptiScaler/releases/latest";
        const string DOWNLOAD = "https://github.com/optiscaler/OptiScaler/releases/download/";
        const string VERSION = "\\Av?[0-9]{1,5}(\\.[0-9]{1,5}){0,2}\\z";

        public string tag { get; private set; }
        public Models.Assets.Asset asset { get; private set; }

        OptiScalerRelease (string tag, Models.Assets.Asset asset) {
            this.tag = tag;
            this.asset = asset;
        }

        internal static async OptiScalerRelease? check (string installed, Cancellable cancellable) throws Error {
            var response = yield Utils.Web.get_request (API, Utils.Web.GetRequestType.GITHUB, cancellable);
            cancellable.set_error_if_cancelled ();
            if (!response.is_successful || response.body == null)
                throw new IOError.FAILED (_("Could not check for OptiScaler updates."));
            return parse (response.body, installed);
        }

        public static bool is_newer (string candidate, string installed) {
            if (!Regex.match_simple (VERSION, candidate) || !Regex.match_simple (VERSION, installed))
                return false;
            var next = candidate.substring (candidate.has_prefix ("v") ? 1 : 0).split (".");
            var current = installed.substring (installed.has_prefix ("v") ? 1 : 0).split (".");
            for (var i = 0; i < 3; i++) {
                int a = i < next.length ? int.parse (next[i]) : 0;
                int b = i < current.length ? int.parse (current[i]) : 0;
                if (a != b)
                    return a > b;
            }
            return false;
        }

        public static OptiScalerRelease? parse (string body, string installed) throws Error {
            var parser = new Json.Parser ();
            parser.load_from_data (body);
            var root = parser.get_root ();
            if (root == null || root.get_node_type () != Json.NodeType.OBJECT)
                throw new IOError.INVALID_DATA (_("The OptiScaler release information is invalid."));
            var release = root.get_object ();
            var tag = release.get_string_member_with_default ("tag_name", "");
            if (!release.has_member ("draft") || !release.has_member ("prerelease"))
                throw new IOError.INVALID_DATA (_("The OptiScaler release information is invalid."));
            if (release.get_boolean_member_with_default ("draft", true)
                || release.get_boolean_member_with_default ("prerelease", true))
                return null;
            if (!Regex.match_simple (VERSION, tag) || !Regex.match_simple (VERSION, installed))
                throw new IOError.INVALID_DATA (_("The OptiScaler release information is invalid."));
            if (!is_newer (tag, installed))
                return null;

            OptiScalerRelease? selected = null;
            var assets = release.get_member ("assets");
            if (assets != null && assets.get_node_type () == Json.NodeType.ARRAY) {
                foreach (var entry in assets.get_array ().get_elements ()) {
                    if (entry.get_node_type () != Json.NodeType.OBJECT)
                        continue;
                    var object = entry.get_object ();
                    var name = object.get_string_member_with_default ("name", "");
                    if (!Regex.match_simple ("\\AOptiScaler_[a-z0-9._-]+\\.7z\\z", name, RegexCompileFlags.CASELESS))
                        continue;
                    var sha = object.get_string_member_with_default ("digest", "");
                    var url = DOWNLOAD + tag + "/" + name;
                    var size = object.get_int_member_with_default ("size", 0);
                    if (selected != null || size <= 0 || object.get_string_member_with_default ("browser_download_url", "") != url
                        || !Regex.match_simple ("\\Asha256:[a-f0-9]{64}\\z", sha))
                        throw new IOError.INVALID_DATA (_("No verifiable OptiScaler update archive was found."));
                    selected = new OptiScalerRelease (tag, new Models.Assets.Asset (name, url, size, sha));
                }
            }
            if (selected == null)
                throw new IOError.INVALID_DATA (_("No verifiable OptiScaler update archive was found."));
            return selected;
        }
    }
}
