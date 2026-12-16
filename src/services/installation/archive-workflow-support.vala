namespace ProtonPlus.Services {
    /// Per-attempt archive paths shared by the two archive-based workflows.
    internal class ArchiveOperation : Object {
        public string operation_path { get; private set; }
        public string archive_path { get; private set; }
        public string extension { get; private set; }
        public string cache_archive_path { get; private set; }
        public Models.Assets.Asset asset { get; private set; }
        public bool from_cache { get { return cached_entry_fd >= 0; } }
        internal int cached_entry_fd = -1;
        public bool cache_published { get; set; default = false; }
        public string staging_root { get; set; default = ""; }
        internal ToolStorage? payload_storage;
        internal ToolCollection? payload_collection;

        public ArchiveOperation (
            string operation_path,
            string archive_path,
            string extension,
            string cache_archive_path,
            Models.Assets.Asset asset
        ) {
            this.operation_path = operation_path;
            this.archive_path = archive_path;
            this.extension = extension;
            this.cache_archive_path = cache_archive_path;
            this.asset = asset;
        }

        ~ArchiveOperation () {
            if (cached_entry_fd >= 0)
                Posix.close (cached_entry_fd);
        }
    }

    /// Shares only cache/workspace mechanics.  Extraction and promotion stay
    /// in their respective workflows because their transaction shapes differ.
    public class ArchiveWorkflowSupport : Object {
        // Older Vala POSIX bindings omit these timestamp sentinels.
        [CCode (cname = "UTIME_OMIT", cheader_filename = "sys/stat.h")]
        private extern const long UTIME_OMIT;
        [CCode (cname = "UTIME_NOW", cheader_filename = "sys/stat.h")]
        private extern const long UTIME_NOW;

        private enum ArchiveValidation {
            INVALID,
            VALID,
            CHECKSUM_MISMATCH
        }

        public static string get_cache_archive_path (string cache_root, string provider_id,
            Models.Release release, string url, string extension) {
            // URLs may be reused when a release is replaced. A URL-only entry
            // has no revision provenance, even if its archive size still matches.
            var fallback = release.upstream_release_id == ""
                ? (release.source_tag != "" ? release.source_tag : release.title) : "";
            var identity = new Variant ("(ssss)", provider_id, release.upstream_release_id, fallback, url);
            var key = Checksum.compute_for_string (ChecksumType.SHA256, identity.print (false));
            return Path.build_filename (cache_root, Utils.CacheManager.ARCHIVES_DIRECTORY, key + extension);
        }

        internal static async bool has_cached_archive (string provider_id, Models.Release release,
            Models.Assets.Asset asset) {
            var extension = Utils.ArchiveHelper.get_archive_extension (asset.name, true);
            if (extension == null || asset.download_url == "")
                return false;
            var path = get_cache_archive_path (Globals.CACHE_PATH, provider_id, release, asset.download_url, extension);
            // The workflow checks the selected archive's digest and extracts it
            // under the cache lease. Listing choices only needs type and size.
            return (yield validate_archive (path, asset, false)) == ArchiveValidation.VALID;
        }

        internal async ReturnCode prepare_archive (
            InstallJob job,
            string operation_prefix,
            out ArchiveOperation? operation
        ) {
            operation = null;
            var extension = Utils.ArchiveHelper.get_archive_extension (job.selected_asset.name, true);
            if (extension == null)
                return ReturnCode.UNSUPPORTED_EXTENSION;

            var cache_archive_path = get_cache_archive_path (
                Globals.CACHE_PATH, job.tool.provider_id, job.release, job.selected_asset.download_url, extension);
            if (!yield Utils.Filesystem.create_directory_async (Path.get_dirname (cache_archive_path)))
                return ReturnCode.FILESYSTEM_ERROR;

            var operation_path = Utils.Filesystem.create_temporary_directory (Globals.CACHE_PATH, operation_prefix);
            if (operation_path == "")
                return ReturnCode.FILESYSTEM_ERROR;

            var operation_archive_path = Path.build_filename (operation_path, "archive%s".printf (extension));
            var created = new ArchiveOperation (
                operation_path, operation_archive_path, extension, cache_archive_path, job.selected_asset
            );

            job.step = InstallJob.Step.DOWNLOADING;
            if (!yield copy_cached_archive (created)) {
                yield cleanup (created);
                return ReturnCode.FILESYSTEM_ERROR;
            }
            if (!created.from_cache) {
                if (job.require_cached_archive) {
                    job.error_message = _("The cached archive is no longer available.");
                    yield cleanup (created);
                    return ReturnCode.DOWNLOAD_FAILED;
                }
                string? download_error;
                var downloaded = yield job.download_archive (job.selected_asset.download_url, operation_archive_path, out download_error);
                if (!downloaded) {
                    job.error_message = download_error;
                    yield cleanup (created);
                    return ReturnCode.DOWNLOAD_FAILED;
                }
                var validation = yield validate_archive (operation_archive_path, job.selected_asset);
                if (validation != ArchiveValidation.VALID) {
                    debug ("Downloaded archive failed integrity validation: %s", job.selected_asset.download_url);
                    job.error_message = validation == ArchiveValidation.CHECKSUM_MISMATCH
                        ? _("The downloaded archive “%s” does not match its checksum. Please try again.").printf (job.selected_asset.name)
                        : _("Could not verify the downloaded archive “%s”.").printf (job.selected_asset.name);
                    yield cleanup (created);
                    return ReturnCode.DOWNLOAD_FAILED;
                }
            }
            if (job.canceled) {
                yield cleanup (created);
                return ReturnCode.EXTRACTION_FAILED;
            }

            operation = created;
            return ReturnCode.RUNNER_INSTALLED;
        }

        [CCode (cname = "flock", cheader_filename = "sys/file.h")]
        private static extern int flock (int fd, int operation);
        private const int LOCK_EX = 2;
        private const int LOCK_NB = 4;

        // InstallationService holds the shared cache-clear lock for the whole
        // attempt. Cache maintenance holds the exclusive lock when removing per-key locks.
        private async int lock_archive (string path) {
            var fd = Posix.open (path + ".lock", Posix.O_CREAT | Posix.O_RDWR | Posix.O_CLOEXEC | Posix.O_NOFOLLOW, 0600);
            if (fd < 0)
                return -1;
            while (flock (fd, LOCK_EX | LOCK_NB) != 0) {
                if (Posix.errno != Posix.EWOULDBLOCK && Posix.errno != Posix.EINTR) {
                    Posix.close (fd);
                    return -1;
                }
                Timeout.add (10, () => {
                    lock_archive.callback ();
                    return Source.REMOVE;
                });
                yield;
            }
            return fd;
        }

        private async bool copy_cached_archive (ArchiveOperation operation) {
            var path = operation.cache_archive_path;
            var lock_fd = yield lock_archive (path);
            if (lock_fd < 0)
                return false;

            try {
                Posix.Stat info;
                if (Posix.lstat (path, out info) != 0)
                    return Posix.errno == Posix.ENOENT;
                if ((yield validate_archive (path, operation.asset)) != ArchiveValidation.VALID) {
                    debug ("Discarding archive cache entry that failed integrity validation: %s", path);
                    return Utils.Filesystem.delete_file (path);
                }

                // Keep the inode alive across extraction so a replacement
                // cannot reuse its identity even after the original is unlinked.
                operation.cached_entry_fd = Posix.open (
                    path, Posix.O_RDONLY | Posix.O_CLOEXEC | Posix.O_NOFOLLOW | Posix.O_NONBLOCK
                );
                if (!operation.from_cache || !yield Utils.Filesystem.copy_file (path, operation.archive_path))
                    return false;

                // Use the cached inode's modification time to track last use.
                Posix.timespec[] times = {
                    { 0, UTIME_OMIT },
                    { 0, UTIME_NOW }
                };
                Posix.futimens (operation.cached_entry_fd, times);
                return true;
            } finally {
                Posix.close (lock_fd);
            }
        }

        /// Publish only after the owning workflow has validated extraction.
        internal async bool publish_archive (ArchiveOperation operation) {
            if (operation.from_cache || operation.cache_published)
                return true;

            var path = operation.cache_archive_path;
            var lock_fd = yield lock_archive (path);
            if (lock_fd < 0)
                return false;
            try {
                var outcome = yield Utils.Filesystem.move_file_atomic_if_absent (operation.archive_path, path);
                if (outcome == Utils.Filesystem.FilePublication.DESTINATION_PRESENT) {
                    if ((yield validate_archive (path, operation.asset)) == ArchiveValidation.VALID)
                        return true;
                    if (!Utils.Filesystem.delete_file (path))
                        return false;
                    outcome = yield Utils.Filesystem.move_file_atomic_if_absent (operation.archive_path, path);
                }
                operation.cache_published = outcome == Utils.Filesystem.FilePublication.PUBLISHED;
                return operation.cache_published;
            } finally {
                Posix.close (lock_fd);
            }
        }

        private async bool discard_cached_copy (ArchiveOperation operation) {
            var path = operation.cache_archive_path;
            var lock_fd = yield lock_archive (path);
            if (lock_fd < 0)
                return false;

            try {
                Posix.Stat cached, current;
                if (Posix.fstat (operation.cached_entry_fd, out cached) != 0)
                    return false;
                if (Posix.lstat (path, out current) != 0)
                    return Posix.errno == Posix.ENOENT;
                if (current.st_dev != cached.st_dev || current.st_ino != cached.st_ino)
                    return true;
                debug ("Discarding archive cache entry after validation failure: %s", path);
                return Utils.Filesystem.delete_file (path);
            } finally {
                Posix.close (lock_fd);
            }
        }

        internal async ReturnCode complete_attempt (
            ReturnCode code,
            ArchiveOperation operation,
            bool discard_cached_archive = false
        ) {
            var result = code;
            if (discard_cached_archive && operation.from_cache && !yield discard_cached_copy (operation))
                result = ReturnCode.FILESYSTEM_ERROR;
            yield cleanup (operation);
            if (code != ReturnCode.RUNNER_INSTALLED && operation.payload_storage != null &&
                operation.payload_collection != null)
                yield operation.payload_storage.cleanup_failed_payload (operation.payload_collection);
            return result;
        }

        private static async ArchiveValidation validate_archive (string path, Models.Assets.Asset asset,
            bool check_digest = true) {
            SourceFunc callback = validate_archive.callback;
            var validation = ArchiveValidation.INVALID;

            new Thread<void> ("verify_archive", () => {
                try {
                    var file = File.new_for_path (path);
                    var info = file.query_info (
                        "standard::type,standard::size",
                        FileQueryInfoFlags.NOFOLLOW_SYMLINKS,
                        null
                    );
                    if (info.get_file_type () != FileType.REGULAR) {
                        Idle.add ((owned) callback, Priority.DEFAULT);
                        return;
                    }
                    if (asset.download_size > 0 && info.get_size () != asset.download_size) {
                        Idle.add ((owned) callback, Priority.DEFAULT);
                        return;
                    }
                    if (!check_digest || asset.digest == "") {
                        validation = ArchiveValidation.VALID;
                        Idle.add ((owned) callback, Priority.DEFAULT);
                        return;
                    }

                    ChecksumType checksum_type;
                    string expected_digest;
                    if (!parse_digest (asset.digest, out checksum_type, out expected_digest)) {
                        Idle.add ((owned) callback, Priority.DEFAULT);
                        return;
                    }

                    var checksum = new Checksum (checksum_type);
                    var stream = file.read (null);
                    uint8[] buffer = new uint8[64 * 1024];
                    ssize_t bytes_read;
                    while ((bytes_read = stream.read (buffer, null)) > 0)
                        checksum.update (buffer, bytes_read);
                    validation = checksum.get_string ().down () == expected_digest
                        ? ArchiveValidation.VALID : ArchiveValidation.CHECKSUM_MISMATCH;
                } catch (Error e) {
                    debug ("Could not validate archive %s: %s", path, e.message);
                }

                Idle.add ((owned) callback, Priority.DEFAULT);
            });

            yield;
            return validation;
        }

        private static bool parse_digest (
            string value,
            out ChecksumType checksum_type,
            out string expected_digest
        ) {
            checksum_type = ChecksumType.SHA256;
            expected_digest = "";
            var parts = value.down ().split (":", 2);
            if (parts.length != 2 || parts[1] == "")
                return false;

            switch (parts[0]) {
            case "md5":
                checksum_type = ChecksumType.MD5;
                break;
            case "sha1":
                checksum_type = ChecksumType.SHA1;
                break;
            case "sha256":
                checksum_type = ChecksumType.SHA256;
                break;
            case "sha384":
                checksum_type = ChecksumType.SHA384;
                break;
            case "sha512":
                checksum_type = ChecksumType.SHA512;
                break;
            default:
                return false;
            }

            foreach (var character in parts[1].data) {
                if (!((character >= '0' && character <= '9') ||
                      (character >= 'a' && character <= 'f')))
                    return false;
            }
            expected_digest = parts[1];
            return true;
        }

        private async void cleanup_path (string path) {
            if (path != "" && FileUtils.test (path, FileTest.IS_DIR))
                yield Utils.Filesystem.delete_directory (path);
        }

        private async void cleanup (ArchiveOperation operation) {
            yield cleanup_path (operation.operation_path);
            if (operation.staging_root != "" && FileUtils.test (operation.staging_root, FileTest.IS_DIR))
                yield Utils.Filesystem.delete_directory (operation.staging_root);
        }
    }
}
