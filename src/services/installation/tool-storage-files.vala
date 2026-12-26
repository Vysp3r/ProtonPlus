namespace ProtonPlus.Services {
    internal enum ToolStorageCopyMode { COMPLETE, PRIVATE_PREFIX, LAUNCHER_METADATA, UNPUBLISHED_SHARED_PAYLOAD }

    // Used only by the move worker. Report bounded updates to the main context.
    internal class StorageMoveProgress {
        private unowned ToolStorage.RelocationProgress? notify_progress;
        private ToolStorage.RelocationPhase phase;
        private uint64 total;
        private uint64 processed;
        private uint64 reported;
        private int64 last_update;
        private int64 started = get_monotonic_time ();
        private int64 copy_time;
        private int64 hash_time;
        private int64 sync_time;
        private uint64 copied;
        private uint64 hashed;
        private uint sync_calls;

        public Cancellable? cancellable { get; private set; }

        public StorageMoveProgress (ToolStorage.RelocationProgress? progress, Cancellable? cancellable = null) {
            this.cancellable = cancellable;
            notify_progress = progress;
        }

        public void begin (ToolStorage.RelocationPhase phase, uint64 total = 0) {
            if (reported != processed)
                publish ();
            this.phase = phase;
            this.total = total;
            processed = 0;
            publish ();
        }

        public void record_copy (uint64 count) {
            copied += count;
            if (phase == ToolStorage.RelocationPhase.COPYING || phase == ToolStorage.RelocationPhase.SHARING)
                advance (count);
        }

        public void record_hash (uint64 count) {
            hashed += count;
            if (phase == ToolStorage.RelocationPhase.VERIFYING || phase == ToolStorage.RelocationPhase.CHECKING_SOURCE ||
                phase == ToolStorage.RelocationPhase.SHARING)
                advance (count);
        }

        private void advance (uint64 count) {
            processed += count;
            if (notify_progress != null && (processed == total ||
                get_monotonic_time () - last_update >= 125 * TimeSpan.MILLISECOND))
                publish ();
        }

        private void publish () {
            reported = processed;
            last_update = get_monotonic_time ();
            if (notify_progress != null)
                notify_progress (phase, processed, total);
        }

        public void copied_for (int64 start) { copy_time += get_monotonic_time () - start; }
        public void hashed_for (int64 start) { hash_time += get_monotonic_time () - start; }
        public void synced_for (int64 start) {
            sync_time += get_monotonic_time () - start;
            sync_calls++;
        }

        public void log_profile () {
            debug ("Storage move: %.2f s total, %.2f s copying (%s), %.2f s waiting for hashes (%s), %.2f s syncing (%u calls)",
                (get_monotonic_time () - started) / 1e6, copy_time / 1e6, format_size (copied),
                hash_time / 1e6, format_size (hashed), sync_time / 1e6, sync_calls);
        }
    }

    public class ToolStorageFiles {
        internal const string OWNER = ".protonplus-collection";
        private const int HASH_BUFFER_SIZE = 128 * 1024;

        [CCode (cname = "renameat2", cheader_filename = "stdio.h")]
        private static extern int rename_at (int from_fd, string from, int to_fd, string to, uint flags);
        [CCode (cname = "syncfs", cheader_filename = "unistd.h")]
        private static extern int sync_filesystem (int fd);
        [CCode (cname = "ioctl", cheader_filename = "sys/ioctl.h")]
        private static extern int clone_file (int fd, ulong request, int source);
        [CCode (cname = "FICLONE", cheader_filename = "linux/fs.h")]
        private extern const ulong FICLONE;

        internal static bool present (string path) {
            Posix.Stat info;
            return Posix.lstat (path, out info) == 0;
        }

        public static string identity (string path) {
            Posix.Stat info;
            if (Posix.lstat (path, out info) != 0)
                return "";
            // st_dev values for Btrfs subvolumes can be reassigned after boot.
            return ((uint64) info.st_ino).to_string ();
        }

        internal static string link_revision (string path) {
            Posix.Stat info;
            if (Posix.lstat (path, out info) != 0 || !Posix.S_ISLNK (info.st_mode))
                return "";
            return "%s:%s".printf (((int64) info.st_ctim.tv_sec).to_string (), info.st_ctim.tv_nsec.to_string ());
        }

        public static string link_target (string path) {
            try {
                return FileUtils.read_link (path);
            } catch (FileError e) {
                return "";
            }
        }

        public static void mkdir (string path) throws Error {
            if (DirUtils.create_with_parents (path, 0755) != 0)
                throw failure (path);
        }

        internal static Error failure (string path, int code = Posix.errno) {
            return new IOError.FAILED (_("Could not access storage at %s (%s).").printf (
                path, Posix.strerror (code)));
        }

        internal static void sync (string path, StorageMoveProgress? progress = null) throws Error {
            var started = progress != null ? get_monotonic_time () : 0;
            var fd = Posix.open (path, Posix.O_RDONLY | Posix.O_NOFOLLOW | Posix.O_CLOEXEC | Posix.O_NONBLOCK);
            if (fd < 0)
                throw failure (path);
            try {
                if (Posix.fsync (fd) != 0)
                    throw failure (path);
            } finally {
                Posix.close (fd);
                progress?.synced_for (started);
            }
        }

        internal static void rename (string source, string destination, bool exchange = false) throws Error {
            const int CURRENT_DIRECTORY_FD = -100;
            const uint NO_REPLACE = 1;
            const uint EXCHANGE = 2;
            if (rename_at (CURRENT_DIRECTORY_FD, source, CURRENT_DIRECTORY_FD, destination, exchange ? EXCHANGE : NO_REPLACE) != 0)
                throw failure (destination);
        }

        internal static bool is_installation_lock (string root, string name) {
            if (!Regex.match_simple ("^\\.protonplus-lock-[0-9a-f]{64}$", name))
                return false;
            Posix.Stat info;
            return Posix.lstat (Path.build_filename (root, name), out info) == 0 &&
                Posix.S_ISREG (info.st_mode) && info.st_size == 0;
        }

        internal static bool owned_directory (string path, string token) {
            if (!FileUtils.test (path, FileTest.IS_DIR) || FileUtils.test (path, FileTest.IS_SYMLINK))
                return false;
            try {
                return Utils.Filesystem.read_regular_text (Path.build_filename (path, OWNER)) == token;
            } catch (Error e) {
                return false;
            }
        }

        internal static void delete_tree (string path) throws Error {
            Posix.Stat info;
            if (Posix.lstat (path, out info) == 0) {
                if (Posix.S_ISDIR (info.st_mode))
                    reject_mounts (path);
                delete_node (path, info.st_dev);
            }
        }

        private static void reject_mounts (string root) throws Error {
            string mounts;
            FileUtils.get_contents ("/proc/self/mountinfo", out mounts);
            foreach (var line in mounts.split ("\n")) {
                var fields = line.split (" ", 6);
                if (fields.length < 6)
                    continue;
                var mount = fields[4].replace ("\\040", " ").replace ("\\011", "\t")
                    .replace ("\\012", "\n").replace ("\\134", "\\");
                if (mount == root || mount.has_prefix (root + "/"))
                    throw new IOError.BUSY (_("A filesystem is mounted inside %s.").printf (root));
            }
        }

        private static void delete_node (string path, Posix.dev_t device) throws Error {
            Posix.Stat info;
            if (Posix.lstat (path, out info) != 0)
                throw failure (path);
            if (info.st_dev != device)
                throw new IOError.BUSY (_("A filesystem is mounted inside %s.").printf (path));
            if (Posix.S_ISDIR (info.st_mode)) {
                // Tool payloads may contain read-only directories.
                if (Posix.chmod (path, info.st_mode | 0700) != 0)
                    throw failure (path);
                var children = Dir.open (path);
                string? name;
                while ((name = children.read_name ()) != null)
                    delete_node (Path.build_filename (path, name), device);
                if (DirUtils.remove (path) != 0)
                    throw failure (path);
            } else if (FileUtils.unlink (path) != 0) {
                throw failure (path);
            }
        }

        public static string digest (string path, Cancellable? cancellable = null) throws Error {
            return digest_file (path, new uint8[HASH_BUFFER_SIZE], cancellable, null);
        }

        private static string digest_file (string path, uint8[] buffer, Cancellable? cancellable,
            StorageMoveProgress? progress) throws Error {
            return digest_stream (path, open_regular (path), buffer, cancellable, progress);
        }

        private static UnixInputStream open_regular (string path) throws Error {
            var fd = Posix.open (path, Posix.O_RDONLY | Posix.O_CLOEXEC | Posix.O_NOFOLLOW | Posix.O_NONBLOCK);
            if (fd < 0)
                throw failure (path);
            var input = new UnixInputStream (fd, true);
            Posix.Stat info;
            if (Posix.fstat (fd, out info) != 0 || !Posix.S_ISREG (info.st_mode))
                throw new IOError.INVALID_DATA (_("Expected a regular file at %s.").printf (path));
            return input;
        }

        private static string digest_stream (string path, UnixInputStream input, uint8[] buffer,
            Cancellable? cancellable, StorageMoveProgress? progress) throws Error {
            var started = get_monotonic_time ();
            // Keep the on-disk hash format and every verification pass identical.
            // EVP selects the CPU implementation for the expensive file reads.
#if HAVE_LIBCRYPTO
            var fast = StorageDigest.create ();
            if (fast != null && fast.init (StorageDigest.sha256 (), null) != 1)
                fast = null;
            Checksum? checksum = null;
            if (fast == null)
                checksum = new Checksum (ChecksumType.SHA256);
#else
            var checksum = new Checksum (ChecksumType.SHA256);
#endif
            ssize_t count;
            while ((count = input.read (buffer, cancellable)) > 0) {
#if HAVE_LIBCRYPTO
                if (fast != null) {
                    if (fast.update (buffer, (size_t) count) != 1)
                        throw failure (path, Posix.EIO);
                } else
#endif
                    checksum.update (buffer, count);
                progress?.record_hash ((uint64) count);
            }
            progress?.hashed_for (started);
#if HAVE_LIBCRYPTO
            if (fast != null) {
                uint8 digest[32];
                uint length;
                if (fast.finish (digest, out length) != 1 || length != digest.length)
                    throw failure (path, Posix.EIO);
                var hex = new StringBuilder.sized (64);
                foreach (var b in digest) {
                    hex.append_c ("0123456789abcdef"[b >> 4]);
                    hex.append_c ("0123456789abcdef"[b & 15]);
                }
                return hex.str;
            }
#endif
            return checksum.get_string ();
        }

        internal static uint64 estimate_tree_bytes (string path, Cancellable? cancellable = null) throws Error {
            uint64 omitted_bytes;
            return measure_tree_bytes (path, false, null, cancellable, out omitted_bytes);
        }

        internal static uint64 estimate_copy_bytes (string path, Gee.Set<string> omit, out uint64 copy_bytes, Cancellable? cancellable = null) throws Error {
            uint64 omitted_bytes;
            var total = measure_tree_bytes (path, true, omit, cancellable, out omitted_bytes);
            copy_bytes = total - omitted_bytes;
            return total;
        }

        private static uint64 measure_tree_bytes (string path, bool regular_only, Gee.Set<string>? omit,
            Cancellable? cancellable, out uint64 omitted_bytes) throws Error {
            omitted_bytes = 0;
            cancellable?.set_error_if_cancelled ();
            Posix.Stat info;
            if (Posix.lstat (path, out info) != 0 || !Posix.S_ISDIR (info.st_mode))
                throw failure (path);
            reject_mounts (path);
            return estimate_node_bytes (path, info.st_dev, regular_only, true, omit, cancellable, ref omitted_bytes);
        }

        private static uint64 estimate_node_bytes (string path, Posix.dev_t device, bool regular_only,
            bool root, Gee.Set<string>? omit, Cancellable? cancellable, ref uint64 omitted_bytes) throws Error {
            cancellable?.set_error_if_cancelled ();
            Posix.Stat info;
            if (Posix.lstat (path, out info) != 0)
                throw failure (path);
            if (info.st_dev != device)
                throw new IOError.BUSY (_("A filesystem is mounted inside %s.").printf (path));
            if (!Posix.S_ISDIR (info.st_mode))
                return !regular_only || Posix.S_ISREG (info.st_mode) ? (uint64) info.st_size : 0;
            var bytes = regular_only ? 0 : (uint64) info.st_size;
            var directory = Dir.open (path);
            string? name;
            while ((name = directory.read_name ()) != null) {
                if (root && (name == OWNER || is_installation_lock (path, name)))
                    continue;
                var child_bytes = estimate_node_bytes (Path.build_filename (path, name), device,
                    regular_only, false, null, cancellable, ref omitted_bytes);
                bytes += child_bytes;
                if (root && omit?.contains (name) == true)
                    omitted_bytes += child_bytes;
            }
            return bytes;
        }

        // File reads may finish out of order. Only the traversal thread
        // updates the ordered tree checksum, progress and source digest map.
        private class HashRead {
            public string path;
            public uint64 size;
            public UnixInputStream input;
            public Cancellable? cancellable;
            public Gee.Map<string, string>? cache;
            // Serialized tree fields between this hash and the next queued file.
            public ByteArray suffix = new ByteArray ();
            public AsyncQueue<string> result = new AsyncQueue<string> ();
            public Error? error;

            public static void run (owned HashRead read) {
                try {
                    read.result.push (digest_stream (read.path, read.input, new uint8[HASH_BUFFER_SIZE], read.cancellable, null));
                } catch (Error e) {
                    read.error = e;
                    read.result.push ("");
                }
            }
        }

        private class TreeHash {
            private Checksum sum = new Checksum (ChecksumType.SHA256);
            private Queue<HashRead> pending = new Queue<HashRead> ();
            private ThreadPool<HashRead>? workers;
            private StorageMoveProgress? progress;
            private Cancellable? cancellable;

            public TreeHash (StorageMoveProgress? progress, Cancellable? cancellable) {
                this.progress = progress;
                this.cancellable = cancellable;
            }

            ~TreeHash () {
                ThreadPool.free ((owned) workers, false, true);
            }

            public void update (uint8[] bytes) throws Error {
                if (!pending.is_empty () && pending.peek_tail ().suffix.len + bytes.length > HASH_BUFFER_SIZE)
                    drain ();
                if (pending.is_empty ())
                    sum.update (bytes, bytes.length);
                else
                    pending.peek_tail ().suffix.append (bytes);
            }

            public void file (string path, int64 size, uint8[] buffer, Gee.Map<string, string>? cache = null) throws Error {
                if (size < 64 * 1024) {
                    var hash = digest_file (path, buffer, cancellable, progress);
                    if (cache != null && cache.size < 65536)
                        cache.set (path, hash);
                    update (hash.data);
                    return;
                }
                if (workers == null)
                    workers = new ThreadPool<HashRead>.with_owned_data (HashRead.run, 3, false);
                if (pending.length == 12)
                    consume ();
                // Pin the file before traversal continues or sealing changes permissions.
                var read = new HashRead () {
                    path = path, input = open_regular (path), size = (uint64) size,
                    cache = cache, cancellable = cancellable
                };
                workers.add (read);
                pending.push_tail (read);
            }

            private void consume () throws Error {
                var read = pending.pop_head ();
                var start = get_monotonic_time ();
                var hash = read.result.pop ();
                progress?.hashed_for (start);
                if (read.error != null)
                    throw (owned) read.error;
                progress?.record_hash (read.size);
                if (read.cache != null && read.cache.size < 65536)
                    read.cache.set (read.path, hash);
                sum.update (hash.data, hash.length);
                if (read.suffix.len > 0)
                    sum.update (read.suffix.data, read.suffix.len);
            }

            private void drain () throws Error {
                while (!pending.is_empty ())
                    consume ();
            }

            public string get_string () throws Error {
                drain ();
                return sum.get_string ();
            }
        }

        // Copy and compare through a single sorted traversal. Checksums cover
        // contents and names, while lstat keeps links as literal payloads.
        internal static string fingerprint (string source, StorageMoveProgress? progress = null, string? destination = null,
            string? published_path = null, string? launcher_path = null, Gee.Set<string>? omit = null,
            ToolStorageCopyMode mode = ToolStorageCopyMode.COMPLETE,
            Gee.Map<string, string>? source_digests = null) throws Error {
            Posix.Stat info;
            if (Posix.lstat (source, out info) != 0 || !Posix.S_ISDIR (info.st_mode))
                throw failure (source);
            reject_mounts (source);
            var checksum = new TreeHash (progress, progress?.cancellable);
            var pending = destination != null && (mode == ToolStorageCopyMode.COMPLETE || mode == ToolStorageCopyMode.PRIVATE_PREFIX)
                ? new Gee.ArrayList<string> () : null;
            visit (source, destination, info.st_dev, checksum, new uint8[HASH_BUFFER_SIZE], true, source, published_path, launcher_path,
                progress, true, pending, source_digests, omit, mode);
            if (destination != null && pending != null)
                sync_tree (destination, pending, progress?.cancellable, progress);
            return checksum.get_string ();
        }

        // Payload comparison deliberately omits launcher-owned files at the
        // root. Write bits are ignored because the shared copy is sealed.
        internal static string payload_fingerprint (string source, bool seal, out uint64 bytes,
            Cancellable? cancellable = null, StorageMoveProgress? progress = null, bool require_sealed = false,
            Gee.Map<string, string>? source_digests = null) throws Error {
            var physical = Posix.realpath (source);
            Posix.Stat info = {};
            if (physical == null || Posix.lstat (source, out info) != 0 || !Posix.S_ISDIR (info.st_mode))
                throw failure (source);
            reject_mounts (physical);
            var checksum = new TreeHash (progress, cancellable);
            bytes = 0;
            var pending = seal ? new Gee.ArrayList<string> () : null;
            visit_payload (source, source, info.st_dev, checksum, new uint8[HASH_BUFFER_SIZE],
                pending, ref bytes, cancellable, progress, require_sealed, source_digests);
            if (pending != null)
                sync_tree (source, pending, cancellable, progress);
            return checksum.get_string ();
        }

        private static void visit_payload (string root, string path, Posix.dev_t device, TreeHash checksum, uint8[] buffer, Gee.List<string>? pending,
            ref uint64 bytes, Cancellable? cancellable, StorageMoveProgress? progress, bool require_sealed,
            Gee.Map<string, string>? source_digests) throws Error {
            cancellable?.set_error_if_cancelled ();
            Posix.Stat info;
            if (Posix.lstat (path, out info) != 0)
                throw failure (path);
            if (info.st_dev != device)
                throw new IOError.BUSY (_("A filesystem is mounted inside %s.").printf (path));

            if (require_sealed && !Posix.S_ISLNK (info.st_mode) && (info.st_mode & 07222) != 0)
                throw new IOError.INVALID_DATA (_("The shared payload at %s failed verification.").printf (path));
            var signature = new Variant ("(su)", path == root ? "" : Path.get_basename (path),
                path == root ? 0u : (uint) (info.st_mode & 0177555)).print (false);
            checksum.update (signature.data);
            if (Posix.S_ISDIR (info.st_mode)) {
                foreach (var name in SharedToolPayload.payload_names (path, path == root, require_sealed)) {
                    var child = Path.build_filename (path, name);
                    if (!require_sealed && SharedToolPayload.generated_python_cache (child)) {
                        if (pending != null)
                            delete_tree (child);
                    } else {
                        visit_payload (root, child, device, checksum, buffer, pending, ref bytes, cancellable, progress, require_sealed, source_digests);
                    }
                }
                checksum.update ({ 0 });
            } else if (Posix.S_ISREG (info.st_mode)) {
                string? previous = source_digests == null ? null : source_digests.get (path);
                if (previous != null)
                    checksum.update (previous.data);
                else
                    checksum.file (path, info.st_size, buffer);
                bytes += (uint64) info.st_size;
            } else if (Posix.S_ISLNK (info.st_mode)) {
                var target = FileUtils.read_link (path);
                var canonical = Filename.canonicalize (target, Path.get_dirname (path));
                if (Path.is_absolute (target) || !canonical.has_prefix (root + "/") ||
                    SharedToolPayload.is_private (canonical.substring (root.length + 1).split ("/", 2)[0]))
                    throw new IOError.NOT_SUPPORTED (_("The link at %s points outside the shared payload.").printf (path));
                var link = new Variant.string (target).print (true);
                checksum.update (link.data);
                return;
            } else {
                throw new IOError.NOT_SUPPORTED (_("Unsupported file type at %s.").printf (path));
            }

            if (pending != null) {
                if (Posix.chmod (path, info.st_mode & 0555) != 0)
                    throw failure (path);
                pending.add (path);
            }
        }

        // A Proton runtime has thousands of files. Avoid a separate disk barrier
        // for each one. The traversal rejects nested mounts, so one syncfs covers
        // the entire staged tree before its atomic publication.
        private static void sync_tree (string root, Gee.List<string> pending,
            Cancellable? cancellable, StorageMoveProgress? progress) throws Error {
            cancellable?.set_error_if_cancelled ();
            if (pending.size >= 256) {
                var started = get_monotonic_time ();
                var fd = Posix.open (root, Posix.O_RDONLY | Posix.O_DIRECTORY | Posix.O_NOFOLLOW | Posix.O_CLOEXEC);
                if (fd < 0)
                    throw failure (root);
                try {
                    if (sync_filesystem (fd) == 0) {
                        cancellable?.set_error_if_cancelled ();
                        return;
                    }
                    if (Posix.errno != Posix.ENOSYS && Posix.errno != Posix.EPERM && Posix.errno != Posix.EACCES)
                        throw failure (root);
                } finally {
                    Posix.close (fd);
                    progress?.synced_for (started);
                }
            }

            // Keep small installs local and support sandboxes that deny syncfs.
            foreach (var path in pending) {
                cancellable?.set_error_if_cancelled ();
                sync (path, progress);
            }
        }

        private static void visit (string source, string? destination, Posix.dev_t device,
            TreeHash checksum, uint8[] buffer, bool root, string source_root, string? published_path,
            string? launcher_path, StorageMoveProgress? progress, bool sync_copy, Gee.List<string>? pending,
            Gee.Map<string, string>? source_digests, Gee.Set<string>? omit = null, ToolStorageCopyMode mode = ToolStorageCopyMode.COMPLETE) throws Error {
            progress?.cancellable?.set_error_if_cancelled ();
            Posix.Stat info;
            if (Posix.lstat (source, out info) != 0)
                throw failure (source);
            if (info.st_dev != device)
                throw new IOError.BUSY (_("A filesystem is mounted inside %s.").printf (source));

            // Pool sealing removed write access. Private prefix directories
            // must allow migration, rollback and removal by their owner.
            if (mode == ToolStorageCopyMode.PRIVATE_PREFIX && destination != null && Posix.S_ISDIR (info.st_mode))
                info.st_mode |= 0200;
            var signature = new Variant ("(su)", root ? "" : Path.get_basename (source),
                (uint) (info.st_mode & 0177777)).print (false);
            checksum.update (signature.data);
            if (Posix.S_ISDIR (info.st_mode)) {
                if (destination != null && !root && DirUtils.create (destination, 0700) != 0)
                    throw failure (destination);
                var names = new Gee.ArrayList<string> ();
                var children = Dir.open (source);
                string? name;
                while ((name = children.read_name ()) != null) {
                    progress?.cancellable?.set_error_if_cancelled ();
                    if (root && mode != ToolStorageCopyMode.PRIVATE_PREFIX && (name == OWNER || is_installation_lock (source, name)))
                        continue;
                    if (root && mode != ToolStorageCopyMode.PRIVATE_PREFIX && (Utils.Filesystem.is_tool_transaction_artifact (name) ||
                        name.has_prefix (StandardArchiveWorkflow.REPLACEMENT_PREFIX) || name == SteamKeyRepair.JOURNAL))
                        throw new IOError.BUSY (_("Finish the interrupted tool operation at %s before moving it.").printf (source));
                    if (root && ((omit != null && omit.contains (name)) ||
                        (mode == ToolStorageCopyMode.LAUNCHER_METADATA && !SharedToolPayload.is_private (name))))
                        continue;
                    names.add (name);
                }
                names.sort ((a, b) => strcmp (a, b));
                foreach (var child in names) {
                    // A new pool seals and syncs these payload items before publishing.
                    // The launcher entry keeps its own durably copied private files.
                    var sync_child = mode == ToolStorageCopyMode.UNPUBLISHED_SHARED_PAYLOAD
                        ? SharedToolPayload.is_private (child) : sync_copy;
                    visit (Path.build_filename (source, child),
                        destination == null ? null : Path.build_filename (destination, child),
                        device, checksum, buffer, false, source_root, published_path, launcher_path, progress, sync_child, pending, source_digests, null,
                        mode == ToolStorageCopyMode.PRIVATE_PREFIX ? mode : ToolStorageCopyMode.COMPLETE);
                }
                checksum.update ({ 0 });
                if (destination != null) {
                    if (Posix.chmod (destination, info.st_mode & 07777) != 0)
                        throw failure (destination);
                    Posix.timespec[] times = { info.st_atim, info.st_mtim };
                    if (Posix.utimensat (-100, destination, times, 0) != 0)
                        throw failure (destination);
                    if (pending != null)
                        pending.add (destination);
                    else if (sync_copy)
                        sync (destination, progress);
                }
            } else if (Posix.S_ISREG (info.st_mode)) {
                if (destination != null) {
                    copy_file (File.new_for_path (source), destination, progress);
                    if (Posix.chmod (destination, info.st_mode & 07777) != 0)
                        throw failure (destination);
                    if (pending != null)
                        pending.add (destination);
                    else if (sync_copy)
                        sync (destination, progress);
                }
                // A copy compares against the initial source bytes. Verification
                // of the destination and the final source scan never use this map.
                string? previous = destination == null || source_digests == null ? null : source_digests.get (source);
                if (previous != null)
                    checksum.update (previous.data);
                else
                    checksum.file (source, info.st_size, buffer, destination == null ? source_digests : null);
            } else if (Posix.S_ISLNK (info.st_mode)) {
                var target = FileUtils.read_link (source);
                if (published_path != null) {
                    var original_parent = Path.get_dirname (source);
                    var original_target = Filename.canonicalize (target, original_parent);
                    var inside = original_target == source_root || original_target.has_prefix (source_root + "/");
                    if (Path.is_absolute (target)) {
                        if (inside && launcher_path != source_root)
                            throw new IOError.INVALID_DATA (_("The link at %s points into the collection’s old location.").printf (source));
                    } else if (!inside) {
                        var moved_parent = published_path + original_parent.substring (source_root.length);
                        if (Filename.canonicalize (target, moved_parent) != original_target)
                            throw new IOError.INVALID_DATA (_("The relative link at %s would change its target after moving.").printf (source));
                    }
                }
                var link = new Variant.string (target).print (true);
                checksum.update (link.data);
                if (destination != null && Posix.symlink (target, destination) != 0)
                    throw failure (destination);
            } else {
                throw new IOError.NOT_SUPPORTED (_("Unsupported file type at %s.").printf (source));
            }
        }

        private static void copy_file (File source, string destination, StorageMoveProgress? progress) throws Error {
            var target = File.new_for_path (destination);
            var flags = FileCopyFlags.NOFOLLOW_SYMLINKS | FileCopyFlags.ALL_METADATA;
            if (progress == null) {
                source.copy (target, flags);
                return;
            }
            var started = get_monotonic_time ();
            int64 previous = 0;
            source.copy (target, flags, progress.cancellable, (current, total) => {
                if (current > previous) {
                    progress.record_copy ((uint64) (current - previous));
                    previous = current;
                }
            });
            progress.copied_for (started);
        }

        public delegate bool FileClone (int destination, int source);

        public static bool reflink (int destination, int source) {
            return clone_file (destination, FICLONE, source) == 0;
        }

        public static void deduplicate (string source, string staged, Cancellable cancellable,
            FileClone clone = reflink) throws Error {
            cancellable.set_error_if_cancelled ();
            Posix.Stat from = {}, to = {};
            if (Posix.lstat (source, out from) != 0 || Posix.lstat (staged, out to) != 0)
                return;
            if (Posix.S_ISDIR (from.st_mode) && Posix.S_ISDIR (to.st_mode)) {
                var children = Dir.open (staged);
                string? name;
                while ((name = children.read_name ()) != null) {
                    if (name == Utils.Metadata.FILENAME || name == "compatibilitytool.vdf" ||
                        name == "toolmanifest.vdf")
                        continue;
                    deduplicate (Path.build_filename (source, name), Path.build_filename (staged, name),
                        cancellable, clone);
                }
                return;
            }
            if (!Posix.S_ISREG (from.st_mode) || !Posix.S_ISREG (to.st_mode) || from.st_size != to.st_size)
                return;

            // The extracted file is already a private copy. Keep it when the
            // actual source/destination pair cannot clone or differs on disk.
            var input = Posix.open (source, Posix.O_RDONLY | Posix.O_NOFOLLOW | Posix.O_CLOEXEC | Posix.O_NONBLOCK);
            if (input < 0)
                return;
            var temp = Path.build_filename (Path.get_dirname (staged), ".protonplus-clone-XXXXXX");
            int output = FileUtils.mkstemp (temp);
            try {
                Posix.Stat opened = {};
                if (output < 0 || Posix.fstat (input, out opened) != 0 || !Posix.S_ISREG (opened.st_mode) ||
                    !clone (output, input))
                    return;
                if (digest (temp, cancellable) != digest (staged, cancellable))
                    return;
                Posix.timespec[] times = { to.st_atim, to.st_mtim };
                if (Posix.fchmod (output, to.st_mode & 07777) == 0 && Posix.futimens (output, times) == 0)
                    FileUtils.rename (temp, staged);
            } finally {
                Posix.close (input);
                if (output >= 0) {
                    Posix.close (output);
                    FileUtils.unlink (temp);
                }
            }
        }
    }
}
