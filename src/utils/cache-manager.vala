namespace ProtonPlus.Utils {
    public class CacheManager {
        [CCode (cname = "flock", cheader_filename = "sys/file.h")]
        private static extern int flock (int fd, int operation);
        private const int LOCK_SH = 1;
        private const int LOCK_EX = 2;
        private const int LOCK_NB = 4;

        internal const string ARCHIVES_DIRECTORY = "archives";
        private const int64 MAX_ARCHIVE_BYTES = 8L * 1024 * 1024 * 1024;
        private const int MAX_ARCHIVES = 32;

        // Outside the disposable tree: never unlink a lock inode another process holds.
        internal static int lock_cache (string root, bool exclusive) throws Error {
            var parent = Path.get_dirname (root);
            if (DirUtils.create_with_parents (parent, 0700) != 0)
                throw new IOError.FAILED (_("Could not create cache parent"));
            var fd = Posix.open (root + ".downloads.lock", Posix.O_CREAT | Posix.O_RDWR | Posix.O_CLOEXEC | Posix.O_NOFOLLOW, 0600);
            if (fd < 0)
                throw new IOError.FAILED (_("Could not open download cache lock"));
            var flags = (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB;
            var result = flock (fd, flags);
            while (result != 0 && Posix.errno == Posix.EINTR)
                result = flock (fd, flags);
            if (result != 0) {
                var error_number = Posix.errno;
                Posix.close (fd);
                if (error_number == Posix.EWOULDBLOCK)
                    return -1;
                throw new IOError.FAILED ("%s", Posix.strerror (error_number));
            }
            return fd;
        }

        // Install attempts keep both their temporary workspace and their
        // downloaded archives below CACHE_PATH.  Clearing the cache must not
        // remove either while an attempt is still using it.
        private static uint active_cache_operations = 0;
        private static bool clearing_cache = false;

        private static async void wait_for_cache_state_change () {
            Timeout.add (10, () => {
                wait_for_cache_state_change.callback ();
                return Source.REMOVE;
            });
            yield;
        }

        public class Operation : Object {
            private int fd;

            internal Operation (int fd) { this.fd = fd; }

            public void release () {
                if (fd < 0)
                    return;
                Posix.close (fd);
                fd = -1;
                assert (active_cache_operations > 0);
                active_cache_operations--;
            }

            ~Operation () { release (); }
        }

        public static async Operation begin_cache_operation (Cancellable? cancellable = null) throws Error {
            while (clearing_cache) {
                if (cancellable != null)
                    cancellable.set_error_if_cancelled ();
                yield wait_for_cache_state_change ();
            }
            // Reserve before yielding so a local clear waits for this operation.
            active_cache_operations++;
            try {
                while (true) {
                    if (cancellable != null)
                        cancellable.set_error_if_cancelled ();
                    var fd = lock_cache (Globals.CACHE_PATH, false);
                    if (fd >= 0)
                        return new Operation (fd);
                    yield wait_for_cache_state_change ();
                }
            } catch (Error e) {
                active_cache_operations--;
                throw e;
            }
        }

        public static async void prune (string root, bool include_archives = false) {
            SourceFunc resume = prune.callback;
            var context = MainContext.ref_thread_default ();
            new Thread<void> ("cache-prune", () => {
                int fd = -1;
                try {
                    fd = lock_cache (root, true);
                    if (fd >= 0 && !FileUtils.test (root, FileTest.IS_SYMLINK)) {
                        try {
                            PartialDownloadCache.prune_entries (root);
                        } catch (Error e) {
                            debug ("Partial cache cleanup: %s", e.message);
                        }
                        if (include_archives)
                            prune_archives (root);
                        if (FileUtils.test (root, FileTest.IS_DIR))
                            Services.ArchiveOperation.clean_stages (root, Services.ArchiveOperation.WORKSPACE_PREFIX);
                    }
                } catch (Error e) {
                    debug ("Cache cleanup: %s", e.message);
                } finally {
                    if (fd >= 0)
                        Posix.close (fd);
                }
                var dispatch = new IdleSource ();
                dispatch.set_callback ((owned) resume);
                dispatch.attach (context);
            });
            yield;
        }

        private static void prune_archives (string root) throws Error {
            var directory = File.new_for_path (Path.build_filename (root, ARCHIVES_DIRECTORY));
            var flags = FileQueryInfoFlags.NOFOLLOW_SYMLINKS;
            if (directory.query_file_type (flags) != FileType.DIRECTORY)
                return;

            var archives = new Gee.ArrayList<FileInfo> ();
            var enumerator = directory.enumerate_children (
                "standard::name,standard::type,standard::size,time::modified,time::modified-usec", flags
            );
            var key_pattern = new Regex ("^[0-9a-f]{64}$");
            FileInfo? info;
            while ((info = enumerator.next_file ()) != null) {
                if (info.get_file_type () == FileType.REGULAR &&
                    is_cache_archive (info.get_name (), key_pattern))
                    archives.add (info);
            }
            archives.sort ((a, b) => {
                var first = b.get_attribute_uint64 (FileAttribute.TIME_MODIFIED);
                var second = a.get_attribute_uint64 (FileAttribute.TIME_MODIFIED);
                if (first != second)
                    return first > second ? 1 : -1;
                return (int) b.get_attribute_uint32 (FileAttribute.TIME_MODIFIED_USEC) -
                    (int) a.get_attribute_uint32 (FileAttribute.TIME_MODIFIED_USEC);
            });

            int count = 0;
            int64 bytes = 0;
            foreach (var archive in archives) {
                var size = archive.get_size ();
                if (count < MAX_ARCHIVES && size <= MAX_ARCHIVE_BYTES - bytes) {
                    count++;
                    bytes += size;
                    continue;
                }
                var path = directory.get_child (archive.get_name ()).get_path ();
                if (FileUtils.unlink (path) == 0)
                    FileUtils.unlink (path + ".lock");
                else
                    debug ("Could not prune cached archive %s", path);
            }
        }

        private static bool is_cache_archive (string name, Regex key_pattern) {
            var extension = ArchiveHelper.get_archive_extension (name, true);
            return extension != null && name.length == 64 + extension.length &&
                key_pattern.match (name.substring (0, 64));
        }

        public static async bool clear_cache () {
            // Serialize clear requests as well as install attempts.  Existing
            // operations are allowed to finish (or be cancelled) so their
            // cleanup never races deletion of CACHE_PATH.
            while (clearing_cache)
                yield wait_for_cache_state_change ();

            clearing_cache = true;
            while (active_cache_operations > 0)
                yield wait_for_cache_state_change ();

            int cache_lock = -1;
            try {
                while (cache_lock < 0) {
                    cache_lock = lock_cache (Globals.CACHE_PATH, true);
                    if (cache_lock < 0)
                        yield wait_for_cache_state_change ();
                }
            } catch (Error e) {
                clearing_cache = false;
                return false;
            }
            bool success = true;
            if (FileUtils.test (Globals.CACHE_PATH, FileTest.IS_DIR | FileTest.IS_SYMLINK)) {
                if (!yield Utils.Filesystem.delete_directory (Globals.CACHE_PATH))
                    success = false;
            }

            if (success)
                success = Utils.Filesystem.create_directory (Globals.CACHE_PATH);

            Posix.close (cache_lock);
            clearing_cache = false;
            return success;
        }
    }
}
