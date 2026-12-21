namespace ProtonPlus.Services {
    /// The one archive transaction used by every ordinary compatibility-tool
    /// provider.  Provider source and hosting details remain catalog concerns.
    public class StandardArchiveWorkflow : InstallationWorkflow {
        private ArchiveWorkflowSupport archive_support = new ArchiveWorkflowSupport ();

        public override ReturnCode validate_install (InstallJob job, bool replace_existing) {
            if (job.mode == InstallJob.Mode.LATEST && job.release.is_preview)
                return ReturnCode.INVALID_DATA;
            if (FileUtils.test (job.install_location, FileTest.IS_SYMLINK))
                return ReturnCode.SYMLINKED_TOOL_DIRECTORY;
            var install_parent = Path.get_dirname (job.install_location);
            var target_error = job.tool.group.launcher.get_install_target_error (install_parent);
            if (target_error != null) {
                job.error_message = (!) target_error;
                return ReturnCode.FILESYSTEM_ERROR;
            }
            var provider = job.tool as Models.Tools.ProviderTool;
            if (provider != null && provider.definition.managed_steam_manifest) {
                if (job.mode == InstallJob.Mode.VERSIONED &&
                    !Regex.match_simple (
                        "^[A-Za-z0-9][A-Za-z0-9._+-]*$", job.release.source_tag, RegexCompileFlags.DOLLAR_ENDONLY
                    ))
                    return ReturnCode.INVALID_DATA;

                Posix.Stat info;
                if (Posix.lstat (job.install_location, out info) == 0 &&
                    (!replace_existing ||
                     !Models.InstalledToolInventory.owns_managed_installation (provider, job.install_location)))
                    return ReturnCode.RUNNER_ALREADY_INSTALLED;
            }
            if (FileUtils.test (job.install_location, FileTest.EXISTS) && !replace_existing)
                return ReturnCode.RUNNER_ALREADY_INSTALLED;
            return ReturnCode.RUNNER_INSTALLED;
        }

        public override async ReturnCode install (InstallJob job, bool replace_existing) {
            var tool = job.tool as Models.Tools.ProviderTool;
            var fresh = !replace_existing && job.state != InstallJob.State.BUSY_UPDATING;
            // Private replacements stay private. Shared replacements can
            // isolate the old default prefix under the replacement journal.
            var share = fresh || (replace_existing && job.tool.group.storage != null &&
                ToolStorageFiles.present (Path.build_filename (job.install_location, SharedToolPayload.REFERENCE)));
            var key = share && (job.mode == InstallJob.Mode.VERSIONED || job.mode == InstallJob.Mode.LATEST) &&
                tool != null && job.tool.group.storage != null
                ? SharedToolPayload.candidate_key (tool.definition, job.release.source_tag) : null;
            var archive = new ArchiveOperation (job, key);
            if (archive.extension == "")
                return ReturnCode.UNSUPPORTED_EXTENSION;

            // Explicit cache-only requests still have to prove the cache entry exists.
            archive.sha256 = ArchiveWorkflowSupport.upstream_sha256 (archive.asset);
            var early = key != null && archive.sha256 != "" && !job.require_cached_archive;
            if (early) {
                var result = yield lookup_payload (job, archive, (!) key);
                if (result != ReturnCode.RUNNER_INSTALLED)
                    return result;
            }
            if (archive.reuse == null) {
                var prepare_code = yield archive_support.prepare_archive (job, ArchiveOperation.WORKSPACE_PREFIX, archive);
                if (prepare_code != ReturnCode.RUNNER_INSTALLED)
                    return prepare_code;
                if (key != null && !early) {
                    var result = yield lookup_payload (job, archive, key);
                    if (result != ReturnCode.RUNNER_INSTALLED)
                        return yield archive_support.complete_attempt (result, archive);
                }
            }

            string? source = null;
            if (archive.reuse != null) {
                archive.unlock_cache ();
                job.verified_archive_digest = archive.sha256;
                job.shared_step (InstallJob.Step.LINKING);
            } else {
                if (!yield archive_support.materialize_archive (archive))
                    return yield archive_support.complete_attempt (ReturnCode.FILESYSTEM_ERROR, archive);
                source = yield extract_archive (job, archive);
                if (source == null || source == "") {
                    if (!job.canceled)
                        job.error_message = _ ("Extraction failed");
                    return yield archive_support.complete_attempt (ReturnCode.EXTRACTION_FAILED, archive, !job.canceled);
                }
                job.step = InstallJob.Step.MOVING;
            }

            if (job.canceled)
                return yield archive_support.complete_attempt (ReturnCode.EXTRACTION_FAILED, archive);
            if (job.install_location != archive.destination || job.selected_asset != archive.asset)
                return yield archive_support.complete_attempt (ReturnCode.SLOT_CHANGED, archive);
            var parent = Path.get_dirname (archive.destination);
            if (!yield Utils.Filesystem.create_directory_async (parent))
                return yield archive_support.complete_attempt (ReturnCode.FILESYSTEM_ERROR, archive);
            archive.staging_root = yield ArchiveOperation.create_stage (parent, ArchiveOperation.STAGE_PREFIX);
            if (archive.staging_root == "")
                return yield archive_support.complete_attempt (ReturnCode.FILESYSTEM_ERROR, archive);
            var staged_install_path = archive.staged_path;
            ReturnCode storage_code;
            if (archive.reuse != null) {
                storage_code = yield restore_template (job, archive.reuse, staged_install_path);
            } else {
                string? move_error;
                if (!yield Utils.Filesystem.move_directory ((!) source, staged_install_path, out move_error)) {
                    job.error_message = move_error ?? _ ("Moving failed");
                    return yield archive_support.complete_attempt (ReturnCode.FILESYSTEM_ERROR, archive);
                }
                storage_code = yield prepare_storage_payload (job, archive, staged_install_path, share);
            }
            if (storage_code != ReturnCode.RUNNER_INSTALLED)
                return yield archive_support.complete_attempt (storage_code, archive);
            var preparation = yield prepare_staged_installation (job, staged_install_path);
            if (preparation != ReturnCode.RUNNER_INSTALLED)
                return yield archive_support.complete_attempt (preparation, archive, true);
            var provider = job.tool as Models.Tools.ProviderTool;
            var managed_manifest = provider != null && provider.definition.managed_steam_manifest;
            if (managed_manifest) {
                var manifest_code = rewrite_compatibility_tool_vdf (job, staged_install_path, true);
                if (manifest_code != ReturnCode.RUNNER_INSTALLED)
                    return yield archive_support.complete_attempt (manifest_code, archive, true);
            }
            if (!yield archive_support.publish_archive (archive))
                return yield archive_support.complete_attempt (ReturnCode.FILESYSTEM_ERROR, archive);
            if (job.canceled)
                return yield archive_support.complete_attempt (ReturnCode.EXTRACTION_FAILED, archive);
            if ((job.mode == InstallJob.Mode.LATEST || job.recovery_steam_key != "") && !managed_manifest) {
                var manifest_code = rewrite_compatibility_tool_vdf (job, staged_install_path);
                if (manifest_code != ReturnCode.RUNNER_INSTALLED)
                    return yield archive_support.complete_attempt (manifest_code, archive);
            }
            if (job.companion_snapshot != null) {
                var staged = Utils.VDF.CompatibilityToolLoader.try_from_paths (staged_install_path, staged_install_path);
                if (staged == null || staged.internal_title != job.companion_snapshot.steam_key) {
                    var code = manifest_failure (job, staged_install_path, "the staged tool does not retain the Steam key");
                    return yield archive_support.complete_attempt (code, archive);
                }
            }
            if (!persist_runner_install_metadata (job, staged_install_path)) {
                job.error_message = _ ("Failed to save compatibility tool metadata");
                return yield archive_support.complete_attempt (ReturnCode.FILESYSTEM_ERROR, archive);
            }

            if (share && !archive.private_fallback) {
                var shared_code = yield share_staged_payload (job, archive, staged_install_path);
                if (shared_code != ReturnCode.RUNNER_INSTALLED)
                    return yield archive_support.complete_attempt (shared_code, archive);
            }

            var destination_code = yield InstallationService.instance.validate_install_destination (job);
            if (destination_code != ReturnCode.RUNNER_INSTALLED)
                return yield archive_support.complete_attempt (destination_code, archive);
            var destination_exists = FileUtils.test (job.install_location, FileTest.EXISTS) ||
                FileUtils.test (job.install_location, FileTest.IS_SYMLINK);
            string? backup_path = null;
            if (destination_exists && replace_existing) {
                backup_path = replacement_backup (job.install_location);
                if (path_exists (backup_path) || path_exists (backup_path + ".failed") ||
                    !(yield write_replacement_state (job, "prepared")))
                    return yield archive_support.complete_attempt (ReturnCode.FILESYSTEM_ERROR, archive);
                var operation_kind = job.state == InstallJob.State.BUSY_UPDATING
                    ? CompatibilityProcessOperationKind.UPDATE
                    : CompatibilityProcessOperationKind.REPLACEMENT;
                var guard_code = yield InstallationService.instance.check_final_process_state (
                    job, operation_kind, true
                );
                if (guard_code != ReturnCode.RUNNER_INSTALLED) {
                    FileUtils.unlink (replacement_receipt (job.install_location));
                    return yield archive_support.complete_attempt (guard_code, archive);
                }
            }

            // The destination may have changed during download, preparation,
            // or the asynchronous process check. Revalidate before mutation.
            var final_validation = job.canceled || job.release_lookup_cancellable?.is_cancelled () == true
                ? ReturnCode.EXTRACTION_FAILED : validate_install (job, replace_existing);
            if (job.install_location != archive.destination || job.selected_asset != archive.asset)
                final_validation = ReturnCode.SLOT_CHANGED;
            if (final_validation == ReturnCode.RUNNER_INSTALLED && job.companion_snapshot != null &&
                !job.companion_snapshot.matches (job.install_location))
                final_validation = ReturnCode.SLOT_CHANGED;
            if (final_validation != ReturnCode.RUNNER_INSTALLED) {
                if (backup_path != null)
                    FileUtils.unlink (replacement_receipt (job.install_location));
                return yield archive_support.complete_attempt (final_validation, archive);
            }
            var promotion_started = get_monotonic_time ();
            if (backup_path != null) {
                if (!(yield Utils.Filesystem.move_directory_atomic (job.install_location, backup_path)) ||
                    !yield job.promote_staged_installation (staged_install_path)) {
                    yield recover_replacement (job);
                    return yield archive_support.complete_attempt (ReturnCode.FILESYSTEM_ERROR, archive);
                }
                job.replacement_backup_path = backup_path;
            } else if (path_exists (job.install_location)) {
                return yield archive_support.complete_attempt (ReturnCode.RUNNER_ALREADY_INSTALLED, archive);
            } else if (!yield job.promote_staged_installation (staged_install_path)) {
                job.error_message = archive.reuse == null ? _ ("Moving failed") : _("Could not install the linked tool.");
                return yield archive_support.complete_attempt (ReturnCode.FILESYSTEM_ERROR, archive);
            }
            debug ("Installation promotion: %.2f ms", (get_monotonic_time () - promotion_started) / 1000.0);
            return yield archive_support.complete_attempt (ReturnCode.RUNNER_INSTALLED, archive);
        }

        private async string? extract_archive (InstallJob job, ArchiveOperation archive) {
            job.step = InstallJob.Step.EXTRACTING;
            var source = yield job.extract_archive (
                archive.operation_path, "archive", archive.extension,
                job.archive_install_requirement == Models.Providers.ArchiveInstallRequirement.FLAT_ARCHIVE
            );
            if (source != null && source != "" && requires_nested_archive (job))
                return yield extract_nested_archive (job, source, archive.operation_path);
            return source;
        }

        private static ReturnCode storage_result (InstallJob job, Error? failure) {
            if (job.canceled || failure is IOError.CANCELLED)
                return ReturnCode.EXTRACTION_FAILED;
            if (failure == null)
                return ReturnCode.RUNNER_INSTALLED;
            job.error_message = failure.message;
            if (failure is IOError.NOT_MOUNTED)
                return ReturnCode.STORAGE_UNAVAILABLE;
            return (failure is IOError.INVALID_DATA) ? ReturnCode.INVALID_DATA : ReturnCode.FILESYSTEM_ERROR;
        }

        private async ReturnCode lookup_payload (InstallJob job, ArchiveOperation archive, string key) {
            if (job.recovery_archive_digest != "" && archive.sha256 != job.recovery_archive_digest) {
                job.error_message = _("The available archive differs from the recorded build.");
                return ReturnCode.INVALID_DATA;
            }
            var storage = (!) job.tool.group.storage;
            var cancellable = job.get_cancellable ();
            var identity = SharedToolTemplate.identity (job, archive.sha256);
            ToolCollection? collection = null;
            Error? failure = null;
            SourceFunc resume = lookup_payload.callback;
            new Thread<void> ("shared-lookup", () => {
                var started = get_monotonic_time ();
                try {
                    collection = storage.collection_for_path (job.tool.group, job.install_location);
                    if (collection != null && SharedToolPayload.supports (collection))
                        archive.reuse = storage.find_payload (collection, key, archive.sha256, identity, cancellable);
                } catch (Error e) {
                    failure = e;
                }
                debug ("Shared lookup: %.2f ms", (get_monotonic_time () - started) / 1000.0);
                Idle.add ((owned) resume);
            });
            yield;
            if (archive.reuse == null || job.canceled)
                return storage_result (job, failure);
            if (job.install_location != archive.destination || job.selected_asset != archive.asset)
                return ReturnCode.SLOT_CHANGED;
            job.shared_step (InstallJob.Step.VERIFYING_SHARED);
            resume = lookup_payload.callback;
            new Thread<void> ("shared-verify", () => {
                var started = get_monotonic_time ();
                try {
                    storage.verify_payload ((!) collection, (!) archive.reuse, cancellable);
                } catch (IOError.PERMISSION_DENIED e) {
                    debug ("Shared storage inaccessible, using a private installation: %s", e.message);
                    archive.private_fallback = true;
                    archive.reuse = null;
                } catch (Error e) {
                    failure = e;
                }
                debug ("Shared verification: %.2f ms", (get_monotonic_time () - started) / 1000.0);
                Idle.add ((owned) resume);
            });
            yield;
            return storage_result (job, failure);
        }

        private async ReturnCode restore_template (InstallJob job, SharedToolPayload payload, string staged) {
            var cancellable = job.get_cancellable ();
            Error? failure = null;
            SourceFunc resume = restore_template.callback;
            new Thread<void> ("shared-template", () => {
                var started = get_monotonic_time ();
                try {
                    cancellable.set_error_if_cancelled ();
                    if (DirUtils.create (staged, 0700) != 0)
                        throw ToolStorageFiles.failure (staged);
                    payload.pristine.restore (staged, cancellable);
                } catch (Error e) {
                    failure = e;
                }
                debug ("Shared template preparation: %.2f ms", (get_monotonic_time () - started) / 1000.0);
                Idle.add ((owned) resume);
            });
            yield;
            return storage_result (job, failure);
        }

        private async ReturnCode prepare_storage_payload (InstallJob job, ArchiveOperation archive,
            string staged, bool share) {
            var storage = job.tool.group.storage;
            if (storage == null || !share)
                return ReturnCode.RUNNER_INSTALLED;
            var cancellable = job.get_cancellable ();
            SourceFunc resume = prepare_storage_payload.callback;
            new Thread<void> ("tool-storage-payload", () => {
                try {
                    var collection = storage.collection_for_path (job.tool.group, job.install_location);
                    if (collection != null && storage.is_managed (collection)) {
                        job.verified_archive_digest = archive.sha256 != "" ? archive.sha256 :
                            ToolStorageFiles.digest (archive.archive_path, cancellable);
                        if (archive.shared_key != null && SharedToolPayload.supports (collection)) {
                            var tool = (Models.Tools.ProviderTool) job.tool;
                            archive.pristine = SharedToolTemplate.capture (staged,
                                SharedToolTemplate.identity (job, archive.sha256),
                                tool.definition.shared_payload_layout == Models.Providers.SharedPayloadLayout.TRANSLATION_LIBRARIES);
                        }
                        storage.deduplicate (collection, staged, job.verified_archive_digest, cancellable);
                    }
                } catch (Error e) {
                    // A removable or concurrently removed source leaves the
                    // validated and privately extracted archive copy in place.
                    debug ("Tool storage optimization skipped: %s", e.message);
                }
                Idle.add ((owned) resume);
            });
            yield;
            if (job.canceled)
                return ReturnCode.EXTRACTION_FAILED;
            if (job.recovery_archive_digest != "" && job.verified_archive_digest != job.recovery_archive_digest) {
                job.error_message = _("The available archive differs from the recorded build.");
                return ReturnCode.INVALID_DATA;
            }
            return ReturnCode.RUNNER_INSTALLED;
        }

        private async ReturnCode share_staged_payload (InstallJob job, ArchiveOperation archive, string staged) {
            var storage = job.tool.group.storage;
            var tool = job.tool as Models.Tools.ProviderTool;
            if (storage == null || tool == null || job.verified_archive_digest == "" ||
                tool.definition.shared_payload_layout == Models.Providers.SharedPayloadLayout.PRIVATE)
                return ReturnCode.RUNNER_INSTALLED;
            var cancellable = job.get_cancellable ();
            Error? failure = null;
            SourceFunc resume = share_staged_payload.callback;
            new Thread<void> ("tool-storage-share", () => {
                try {
                    var collection = storage.collection_for_path (job.tool.group, job.install_location);
                    if (archive.reuse != null) {
                        var started = get_monotonic_time ();
                        if (collection == null || !storage.is_managed (collection))
                            throw new IOError.NOT_MOUNTED (_("Storage unavailable"));
                        archive.reuse.link_verified (staged, cancellable);
                        debug ("Shared linking: %.2f ms", (get_monotonic_time () - started) / 1000.0);
                    } else if (collection != null && SharedToolPayload.supports (collection) && storage.is_managed (collection)) {
                        if (ToolStorageFiles.present (Path.build_filename (staged, SharedToolPayload.REFERENCE)))
                            throw new IOError.INVALID_DATA (_("The shared storage record at %s is invalid.").printf (staged));
                        var payload = SharedToolPayload.inspect (staged, tool.definition, job.release.source_tag,
                            cancellable);
                        if (payload != null) {
                            archive.payload_storage = storage;
                            archive.payload_collection = collection;
                            storage.share_fresh_payload (collection, staged, payload, job.verified_archive_digest,
                                cancellable, archive.pristine);
                        }
                    }
                } catch (Error e) {
                    failure = e;
                }
                Idle.add ((owned) resume);
            });
            yield;
            return storage_result (job, failure);
        }

        public override async ReturnCode update (InstallJob job, InstallationOperationCoordinator coordinator) {
            if (job.mode != InstallJob.Mode.LATEST)
                return ReturnCode.UNSUPPORTED_OPERATION;
            if (FileUtils.test (job.install_location, FileTest.IS_SYMLINK))
                return ReturnCode.SYMLINKED_TOOL_DIRECTORY;
            var runner = job.tool as Models.Tools.ProviderTool;
            if (runner == null || runner.release_catalog == null)
                return ReturnCode.INVALID_CONFIGURATION;
            job.step = InstallJob.Step.CHECKING_RELEASE;
            var lookup = yield runner.release_catalog.fetch_latest_for_update (
                new Models.ReleaseCatalog.LatestLookupRequest (
                    job.release_lookup_cancellable ?? job.get_cancellable (), job.release_lookup_batch));
            if (job.canceled)
                return ReturnCode.EXTRACTION_FAILED;
            if (!lookup.succeeded)
                return lookup.code;
            if (!lookup.has_release)
                return ReturnCode.NOTHING_TO_UPDATE;
            job.set_release_for_update (lookup.require_release ());
            bool missing_explicit_selection;
            var compatibility = InstallationService.instance.resolve_provider_install_variant (
                job, out missing_explicit_selection
            );
            if (missing_explicit_selection)
                return ReturnCode.INVALID_DATA;
            if (compatibility != ReturnCode.RUNNER_INSTALLED)
                return compatibility;
            return yield update_latest_job (job, coordinator);
        }

        public override async ReturnCode remove (InstallJob job) {
            job.step = InstallJob.Step.REMOVING;
            if (!FileUtils.test (job.install_location, FileTest.IS_DIR))
                return ReturnCode.RUNNER_REMOVED;
            var dependencies = yield InstallationService.instance.check_final_removal_dependencies (job);
            if (dependencies != ReturnCode.RUNNER_INSTALLED)
                return dependencies;
            if (!yield InstallationService.preserves_target_ownership (job))
                return ReturnCode.UNSUPPORTED_OPERATION;
            var guard_code = yield InstallationService.instance.check_final_process_state (
                job, CompatibilityProcessOperationKind.REMOVAL, true
            );
            if (guard_code != ReturnCode.RUNNER_INSTALLED)
                return guard_code;
            if (job.canceled)
                return ReturnCode.EXTRACTION_FAILED;
            if (FileUtils.test (job.install_location, FileTest.IS_SYMLINK))
                return ReturnCode.UNSUPPORTED_OPERATION;
            var provider = job.tool as Models.Tools.ProviderTool;
            if (provider != null && provider.definition.managed_steam_manifest &&
                !Models.InstalledToolInventory.owns_managed_installation (provider, job.install_location))
                return ReturnCode.UNSUPPORTED_OPERATION;

            return (yield Utils.Filesystem.delete_directory (job.install_location))
                ? ReturnCode.RUNNER_REMOVED : ReturnCode.FILESYSTEM_ERROR;
        }

        public override void refresh_state (InstallJob job) {
            job.step = InstallJob.Step.NOTHING;
            var provider_tool = job.tool as Models.Tools.ProviderTool;
            var directory_valid = provider_tool != null && job.effective_directory_name_for_state () != "";
            var installed = job.install_location != "" && FileUtils.test (job.install_location, FileTest.IS_DIR);
            if (provider_tool != null && provider_tool.definition.managed_steam_manifest) {
                installed = installed &&
                    Models.InstalledToolInventory.owns_managed_installation (provider_tool, job.install_location);
            } else if (job.mode == InstallJob.Mode.LATEST && provider_tool != null) {
                var backup = "%s Backup".printf (job.install_location);
                installed = installed || FileUtils.test (backup, FileTest.IS_DIR);
            }
            job.state = directory_valid && installed ? InstallJob.State.UP_TO_DATE : InstallJob.State.NOT_INSTALLED;
        }

        public override void finalize_install_success (InstallJob job) {
            job.tool.group.launcher.register_compatibility_tool_from_path (job.install_location);
        }

        public override void finalize_removal_success (InstallJob job) {
            job.tool.group.launcher.unregister_compatibility_tool_by_path (job.install_location);
        }

        public async ReturnCode update_specific_runner (
            Models.Tools.ProviderTool runner,
            InstallationOperationCoordinator coordinator,
            string? installation_location = null,
            InstallJob? reserved_job = null
        ) {
            var directory = installation_location ?? Path.build_filename (
                runner.group.launcher.get_primary_managed_tool_directory (runner.group),
                "%s Latest".printf (runner.title)
            );
            var placeholder = new Models.Release (runner.title, "", "", new Models.Assets.Asset ("", ""), "");
            var job = reserved_job ?? new InstallJob (placeholder, runner, InstallJob.Mode.LATEST, directory);
            var result = yield prepare_provider_update (job);
            if (result != ReturnCode.RUNNER_INSTALLED)
                return result;
            return yield update_latest_job (job, coordinator);
        }

        internal ReturnCode check_provider_update (InstallJob job, Models.Release release, string? inspection_path = null) {
            var result = prepare_provider_update_release (job, release, inspection_path);
            if (result != ReturnCode.RUNNER_INSTALLED)
                return result;
            bool backfill_metadata;
            return compare_latest_release (job, out backfill_metadata, inspection_path);
        }

        private async ReturnCode prepare_provider_update (InstallJob job) {
            var directory = job.install_location;
            if (FileUtils.test (directory, FileTest.IS_SYMLINK))
                return ReturnCode.SYMLINKED_TOOL_DIRECTORY;
            if (!FileUtils.test (directory, FileTest.IS_DIR))
                return ReturnCode.RUNNER_NOT_INSTALLED;
            if (job.companion_release != null) {
                var code = prepare_provider_update_release (job, job.companion_release);
                if (code == ReturnCode.RUNNER_INSTALLED &&
                    (job.companion_variant != job.selected_variant_identity () ||
                     job.companion_asset_id != CompanionSlotSnapshot.asset_identity (job)))
                    return ReturnCode.SLOT_CHANGED;
                return code;
            }
            var catalog = job.tool.release_catalog;
            if (catalog == null)
                return ReturnCode.INVALID_CONFIGURATION;
            job.step = InstallJob.Step.CHECKING_RELEASE;
            var lookup = yield catalog.fetch_latest_for_update (
                new Models.ReleaseCatalog.LatestLookupRequest (
                    job.release_lookup_cancellable ?? job.get_cancellable (), job.release_lookup_batch));
            if (job.canceled)
                return ReturnCode.EXTRACTION_FAILED;
            if (!lookup.succeeded)
                return lookup.code;
            if (!lookup.has_release)
                return ReturnCode.NOTHING_TO_UPDATE;
            return prepare_provider_update_release (job, lookup.require_release ());
        }

        private ReturnCode prepare_provider_update_release (InstallJob job, Models.Release release, string? inspection_path = null) {
            var path = inspection_path ?? job.install_location;
            if (job.canceled)
                return ReturnCode.EXTRACTION_FAILED;
            if (FileUtils.test (path, FileTest.IS_SYMLINK))
                return ReturnCode.SYMLINKED_TOOL_DIRECTORY;
            if (!FileUtils.test (path, FileTest.IS_DIR))
                return ReturnCode.RUNNER_NOT_INSTALLED;
            var metadata = Utils.Metadata.load (path);
            job.set_release_for_update (release);
            var restored_variant = restore_installed_variant (
                job, metadata.variant_id != "" ? metadata.variant_id : job.selected_variant_id ?? ""
            );
            if (restored_variant != ReturnCode.RUNNER_INSTALLED)
                return restored_variant;
            bool missing_explicit_selection;
            return InstallationService.instance.resolve_provider_install_variant (
                job, out missing_explicit_selection
            );
        }

        // The older updater moved Latest to this visible backup name before
        // installing.  Restore it only when no primary exists; a coexisting
        // backup remains recovery state until another path proves it obsolete.
        internal async ReturnCode restore_legacy_latest_backup (Models.Tools.ProviderTool runner, string? installation_location = null) {
            var directory = installation_location ?? Path.build_filename (
                runner.group.launcher.get_primary_managed_tool_directory (runner.group),
                "%s Latest".printf (runner.title)
            );
            var backup = "%s Backup".printf (directory);
            var validation = check_legacy_latest_backup (directory);
            if (validation != ReturnCode.RUNNER_INSTALLED)
                return validation;
            return (yield Utils.Filesystem.move_directory_atomic (backup, directory))
                ? ReturnCode.RUNNER_INSTALLED : ReturnCode.FILESYSTEM_ERROR;
        }

        internal static ReturnCode check_legacy_latest_backup (string directory) {
            var backup = "%s Backup".printf (directory);
            if (FileUtils.test (directory, FileTest.IS_SYMLINK) || FileUtils.test (backup, FileTest.IS_SYMLINK))
                return ReturnCode.SYMLINKED_TOOL_DIRECTORY;
            if (FileUtils.test (directory, FileTest.EXISTS))
                return ReturnCode.RUNNER_ALREADY_INSTALLED;
            if (!FileUtils.test (backup, FileTest.IS_DIR))
                return ReturnCode.RUNNER_NOT_INSTALLED;
            return ReturnCode.RUNNER_INSTALLED;
        }

        private static string replacement_path (string directory, string prefix) {
            var key = Checksum.compute_for_string (ChecksumType.SHA256, Path.get_basename (directory));
            return Path.build_filename (Path.get_dirname (directory), prefix + key);
        }

        internal static string replacement_receipt (string directory) {
            return replacement_path (directory, REPLACEMENT_PREFIX);
        }

        internal static string replacement_backup (string directory) {
            return replacement_path (directory, ".protonplus-previous-");
        }

        internal const string REPLACEMENT_PREFIX = ".protonplus-replacement-";

        internal static string? journal_destination (string receipt, string journal) {
            var fields = journal.split ("\n", 2);
            if (fields.length != 2 || fields[1] == "" || fields[1] == "." || fields[1] == ".." ||
                Path.get_basename (fields[1]) != fields[1])
                return null;
            var path = Path.build_filename (Path.get_dirname (receipt), fields[1]);
            return replacement_receipt (path) == receipt ? path : null;
        }

        private static bool path_exists (string path) {
            Posix.Stat info;
            return Posix.lstat (path, out info) == 0;
        }

        private ReturnCode recovery_error (InstallJob job) {
            job.error_message = FileUtils.test (job.install_location, FileTest.IS_DIR)
                ? _("Could not recover the interrupted replacement at %s.").printf (job.install_location)
                : _("The installation at %s is unavailable. ProtonPlus could not restore the previous installation.").printf (job.install_location);
            return ReturnCode.FILESYSTEM_ERROR;
        }

        private async bool write_replacement_state (InstallJob job, string state) {
            var receipt = replacement_receipt (job.install_location);
            string? failure = null;
            SourceFunc resume = write_replacement_state.callback;
            var context = MainContext.ref_thread_default ();
            new Thread<void> ("replacement-journal", () => {
                try {
                    var journal = state + "\n" + Path.get_basename (job.install_location);
                    Utils.Filesystem.replace_text_durably (receipt, journal);
                } catch (Error error) {
                    failure = error.message;
                }
                var dispatch = new IdleSource ();
                dispatch.set_callback ((owned) resume);
                dispatch.attach (context);
            });
            yield;
            if (failure == null)
                return true;
            job.error_message = failure;
            return false;
        }

        // The caller owns the destination reservation. Keep prepared backups
        // intact until the old runner has been restored or migration commits.
        internal async ReturnCode recover_replacement (InstallJob job) {
            var directory = job.install_location;
            var receipt = replacement_receipt (directory);
            if (!path_exists (receipt))
                return ReturnCode.RUNNER_INSTALLED;
            string state;
            try {
                var journal = Utils.Filesystem.read_regular_text (receipt);
                var fields = journal.split ("\n", 2);
                state = fields.length == 2 && journal_destination (receipt, journal) == directory ? fields[0] : journal;
            } catch (Error error) {
                return recovery_error (job);
            }
            var backup = replacement_backup (directory);
            var failed = backup + ".failed";
            foreach (var path in new string[] { directory, backup, failed }) {
                if (path_exists (path) && (FileUtils.test (path, FileTest.IS_SYMLINK) ||
                    !FileUtils.test (path, FileTest.IS_DIR)))
                    return recovery_error (job);
            }

            if (state == "prepared") {
                if (path_exists (backup)) {
                    if (path_exists (directory) &&
                        (path_exists (failed) || !yield Utils.Filesystem.move_directory_atomic (directory, failed)))
                        return recovery_error (job);
                    if (!yield Utils.Filesystem.move_directory_atomic (backup, directory))
                        return recovery_error (job);
                }
                if (!path_exists (directory))
                    return recovery_error (job);
            } else if (state == "committed") {
                if (!path_exists (directory))
                    return recovery_error (job);
                InstallationService.instance.record_completed_update (job);
                if (path_exists (backup) && !yield Utils.Filesystem.delete_directory (backup))
                    return recovery_error (job);
            } else {
                return recovery_error (job);
            }

            if (path_exists (failed) && !yield Utils.Filesystem.delete_directory (failed))
                return recovery_error (job);
            // Persist the restored directory entry before retiring its journal.
            var parent_fd = Posix.open (Path.get_dirname (directory), Posix.O_RDONLY | Posix.O_DIRECTORY | Posix.O_CLOEXEC);
            if (parent_fd < 0)
                return recovery_error (job);
            var synced = Posix.fsync (parent_fd) == 0;
            Posix.close (parent_fd);
            return synced && FileUtils.unlink (receipt) == 0 ? ReturnCode.RUNNER_INSTALLED : recovery_error (job);
        }

        internal async ReturnCode commit_replacement (InstallJob job, string backup) {
            if (!yield write_replacement_state (job, "committed")) {
                yield recover_replacement (job);
                return ReturnCode.FILESYSTEM_ERROR;
            }
            InstallationService.instance.record_completed_update (job);
            if (!(yield job.delete_replacement_backup (backup)) ||
                FileUtils.unlink (replacement_receipt (job.install_location)) != 0)
                job.cleanup_warning = _("The runner was updated, but files remain in the previous installation’s backup at %s.").printf (backup);
            return ReturnCode.RUNNER_UPDATED;
        }

        private async void restore_failed_replacement (string directory, string backup, InstallJob? job) {
            if (job != null)
                yield recover_replacement (job);
            else
                yield rollback_replaced_runner (directory, backup);
        }

        private async bool migrate_shared_prefix (InstallJob job, string backup) {
            var entry = job.install_location;
            var progress = new StorageMoveProgress (null, job.get_cancellable ());
            Error? failure = null;
            SourceFunc resume = migrate_shared_prefix.callback;
            new Thread<void> ("shared-prefix", () => {
                try {
                    SharedToolPayload.migrate_prefix (backup, entry, progress);
                } catch (Error e) {
                    failure = e;
                }
                Idle.add ((owned) resume);
            });
            yield;
            if (failure != null)
                job.error_message = failure.message;
            return failure == null && !job.canceled;
        }

        public async ReturnCode finalize_replaced_runner (
            string directory, string backup, bool migrate_prefix, InstallJob? job = null
        ) {
            var backup_settings = "%s/user_settings.py".printf (backup);
            if (FileUtils.test (backup_settings, FileTest.IS_SYMLINK) ||
                FileUtils.test (backup_settings, FileTest.IS_REGULAR)) {
                var settings = "%s/user_settings.py".printf (directory);
                var copied = true;
                if (FileUtils.test (backup_settings, FileTest.IS_SYMLINK))
                    copied = Utils.Filesystem.copy_symlink (backup_settings, settings, true);
                else
                    copied = yield Utils.Filesystem.copy_file_verified (backup_settings, settings);
                if (!copied) {
                    yield restore_failed_replacement (directory, backup, job);
                    return ReturnCode.FILESYSTEM_ERROR;
                }
            }
            var backup_prefix = "%s/files/share/default_pfx".printf (backup);
            if (migrate_prefix && (FileUtils.test (backup_prefix, FileTest.IS_SYMLINK) ||
                FileUtils.test (backup_prefix, FileTest.IS_DIR))) {
                if (job != null && ToolStorageFiles.present (Path.build_filename (directory, SharedToolPayload.REFERENCE))) {
                    if (yield migrate_shared_prefix (job, backup))
                        return yield commit_replacement (job, backup);
                    yield restore_failed_replacement (directory, backup, job);
                    return job.canceled ? ReturnCode.EXTRACTION_FAILED : ReturnCode.FILESYSTEM_ERROR;
                }
                // Private archive layouts must never write through a link.
                if (FileUtils.test (Path.build_filename (directory, "files"), FileTest.IS_SYMLINK) ||
                    FileUtils.test (Path.build_filename (directory, "files", "share"), FileTest.IS_SYMLINK)) {
                    yield restore_failed_replacement (directory, backup, job);
                    return ReturnCode.FILESYSTEM_ERROR;
                }
                var prefix = "%s/files/share/default_pfx".printf (directory);
                if ((FileUtils.test (prefix, FileTest.IS_SYMLINK) || FileUtils.test (prefix, FileTest.IS_DIR)) &&
                    !yield Utils.Filesystem.delete_directory (prefix)) {
                    yield restore_failed_replacement (directory, backup, job);
                    return ReturnCode.FILESYSTEM_ERROR;
                }
                // Directory enumeration follows its root even with NOFOLLOW_SYMLINKS.
                // Preserve the link itself, including relative or missing targets.
                var copied = FileUtils.test (backup_prefix, FileTest.IS_SYMLINK)
                    ? Utils.Filesystem.copy_symlink (backup_prefix, prefix)
                    : yield Utils.Filesystem.copy_directory (backup_prefix, prefix);
                if (!copied) {
                    yield restore_failed_replacement (directory, backup, job);
                    return ReturnCode.FILESYSTEM_ERROR;
                }
            }
            if (job != null)
                return yield commit_replacement (job, backup);
            if (!yield Utils.Filesystem.delete_directory (backup))
                warning ("Could not remove the previous runner installation: %s", backup);
            return ReturnCode.RUNNER_UPDATED;
        }

        private ReturnCode compare_latest_release (InstallJob job, out bool backfill_metadata, string? inspection_path = null) {
            var path = inspection_path ?? job.install_location;
            backfill_metadata = false;
            if (FileUtils.test (path, FileTest.IS_SYMLINK))
                return ReturnCode.SYMLINKED_TOOL_DIRECTORY;
            var runner = job.tool as Models.Tools.ProviderTool;
            if (runner == null || !FileUtils.test (path, FileTest.IS_DIR)) {
                job.refresh_state ();
                return ReturnCode.RUNNER_NOT_INSTALLED;
            }
            if (runner.definition.managed_steam_manifest &&
                !Models.InstalledToolInventory.owns_managed_installation (runner, path))
                return ReturnCode.RUNNER_NOT_INSTALLED;

            var metadata = Utils.Metadata.load (path);
            var release = job.release;
            if (metadata.release_id != "" && release.upstream_release_id != "") {
                if (metadata.release_id == release.upstream_release_id)
                    return ReturnCode.NOTHING_TO_UPDATE;
            } else {
                var tag = release.source_tag != "" ? release.source_tag : release.title;
                if (metadata.tag != "" && metadata.tag == tag)
                    return ReturnCode.NOTHING_TO_UPDATE;
                backfill_metadata = release_matches_installed_version (release, path);
                if (backfill_metadata)
                    return ReturnCode.NOTHING_TO_UPDATE;
            }
            return job.selected_asset.is_archive () ? ReturnCode.UPDATE_AVAILABLE : ReturnCode.INVALID_DATA;
        }

        private async ReturnCode update_latest_job (InstallJob job, InstallationOperationCoordinator coordinator) {
            var service = coordinator as InstallationService;
            if (service != null) {
                var reservation = service.reserve_update_target (job);
                if (reservation != ReturnCode.RUNNER_INSTALLED)
                    return reservation;
            }
            bool backfill_metadata;
            var comparison = compare_latest_release (job, out backfill_metadata);
            if (backfill_metadata && job.companion_snapshot == null) {
                var validation = yield InstallationService.instance.validate_install_destination (job);
                if (validation != ReturnCode.RUNNER_INSTALLED)
                    return validation;
                var guard = yield InstallationService.instance.check_gaming_boundary (job);
                if (guard != ReturnCode.RUNNER_INSTALLED)
                    return guard;
                if (job.canceled)
                    return ReturnCode.EXTRACTION_FAILED;
                var metadata = Utils.Metadata.load (job.install_location);
                var release = job.release;
                if (!persist_runner_identity (
                    metadata, (Models.Tools.ProviderTool) job.tool, job.install_location,
                    release.source_tag != "" ? release.source_tag : release.title,
                    release.upstream_release_id, job.selected_variant_identity ()
                ))
                    return ReturnCode.FILESYSTEM_ERROR;
            }
            if (comparison != ReturnCode.UPDATE_AVAILABLE)
                return comparison;

            job.state = InstallJob.State.BUSY_UPDATING;
            var install_code = yield coordinator.install_for_update (job);
            if (install_code != ReturnCode.RUNNER_INSTALLED) {
                job.finish_operation ();
                return install_code;
            }
            job.step = InstallJob.Step.FINALIZING;
            var backup = job.replacement_backup_path;
            if (backup == null || !FileUtils.test (backup, FileTest.IS_DIR)) {
                job.finish_operation ();
                return ReturnCode.FILESYSTEM_ERROR;
            }
            var migrate_prefix = Globals.SETTINGS != null && Globals.SETTINGS.get_boolean ("migrate-default-prefix");
            var code = yield finalize_replaced_runner (job.install_location, backup, migrate_prefix, job);
            job.finish_operation ();
            if (code == ReturnCode.RUNNER_UPDATED) {
                coordinator.record_completed_update (job);
            }
            return code;
        }

        private bool requires_nested_archive (InstallJob job) {
            return job.archive_install_requirement == Models.Providers.ArchiveInstallRequirement.NESTED_ARCHIVE;
        }

        private ReturnCode restore_installed_variant (InstallJob job, string variant_id) {
            if (variant_id == "")
                return ReturnCode.RUNNER_INSTALLED;

            foreach (var variant in job.release.variants) {
                if (variant.id != variant_id)
                    continue;
                if (variant.download_url == null || variant.download_url == "") {
                    warning ("Latest release for %s has no download URL for installed variant %s", job.tool.title, variant_id);
                    return ReturnCode.INVALID_DATA;
                }
                job.set_selected_variant (variant.name, variant.resolved_asset (), variant.id);
                return ReturnCode.RUNNER_INSTALLED;
            }

            warning ("Latest release for %s does not contain installed variant %s", job.tool.title, variant_id);
            return ReturnCode.INVALID_DATA;
        }

        private async string? extract_nested_archive (InstallJob job, string source_path, string extract_path) {
            var extension = Utils.ArchiveHelper.get_archive_extension (source_path, true);
            if (extension == null)
                return "";
            var archive_name = Path.get_basename (source_path);
            archive_name = archive_name.substring (0, archive_name.length - extension.length);
            return yield job.extract_archive (extract_path, archive_name, extension, false);
        }

        private ReturnCode rewrite_compatibility_tool_vdf (
            InstallJob job, string staged_install_path, bool managed_manifest = false
        ) {
            var path = Path.build_filename (staged_install_path, "compatibilitytool.vdf");
            if (managed_manifest) {
                Posix.Stat info;
                var tool_manifest = Path.build_filename (staged_install_path, "toolmanifest.vdf");
                if (Posix.lstat (path, out info) != 0 || !Posix.S_ISREG (info.st_mode))
                    return manifest_failure (job, path, "expected a regular compatibilitytool.vdf");
                if (Posix.lstat (tool_manifest, out info) != 0 || !Posix.S_ISREG (info.st_mode))
                    return manifest_failure (job, tool_manifest, "expected a regular toolmanifest.vdf");
            }
            if (job.companion_snapshot != null) {
                Posix.Stat info;
                if (Posix.lstat (path, out info) != 0 || !Posix.S_ISREG (info.st_mode))
                    return manifest_failure (job, path, "expected a regular compatibilitytool.vdf");
            } else if (job.recovery_steam_key != "" && !FileUtils.test (path, FileTest.IS_REGULAR)) {
                return manifest_failure (job, path, "the recorded Steam key requires a regular manifest");
            } else if (!FileUtils.test (path, FileTest.IS_REGULAR)) {
                return ReturnCode.RUNNER_INSTALLED;
            }
            var content = Utils.Filesystem.get_file_content (path);
            if (content == "")
                return manifest_failure (job, path, "manifest is empty or unreadable");
            var document = Utils.VDF.VdfParser.parse_document (content);
            if (document == null)
                return manifest_failure (job, path, "manifest is not valid text VDF");
            var compat_tools = Utils.VDF.CompatibilityToolLoader.find_compat_tools (document);
            if (compat_tools == null || compat_tools.children.size != 1)
                return manifest_failure (job, path, "expected exactly one compat_tools entry");
            var tool = compat_tools.children.get (0);
            if (tool.key == "" || tool.key_start < 0 || tool.key_end < tool.key_start)
                return manifest_failure (job, path, "compatibility tool name is missing or invalid");
            // Existing Steam assignments refer to this key. A provider rename
            // changes presentation, not the identity of an installed slot.
            var internal_title = job.title;
            var display_title = job.title;
            if (managed_manifest) {
                if (job.mode == InstallJob.Mode.LATEST) {
                    internal_title = latest_steam_key (job.tool, job.selected_variant (), true);
                } else {
                    internal_title = "protonplus-%s-release-%s".printf (job.tool.provider_id, job.release.source_tag);
                    display_title = "%s %s".printf (job.tool.title, job.release.title);
                }
            }
            if (job.mode == InstallJob.Mode.LATEST) {
                var variant = job.selected_variant ();
                if (!managed_manifest && variant != null && !variant.is_default) {
                    internal_title = latest_steam_key (job.tool, variant);
                    display_title = _("%s (%s)").printf (job.title, Utils.safe_translate (variant.name));
                }
                // Steam stores this key in game assignments.
                if (job.companion_snapshot != null) {
                    internal_title = job.companion_snapshot.steam_key;
                } else {
                    var installed_tool = Utils.VDF.CompatibilityToolLoader.try_from_paths (
                        job.install_location, job.install_location
                    );
                    if (installed_tool != null)
                        internal_title = installed_tool.internal_title;
                }
            }
            if (job.recovery_steam_key != "")
                internal_title = job.recovery_steam_key;
            content = document.replace_key (tool, internal_title);
            document = Utils.VDF.VdfParser.parse_document (content);
            if (document == null)
                return manifest_failure (job, path, "renamed manifest is not valid text VDF");
            compat_tools = Utils.VDF.CompatibilityToolLoader.find_compat_tools (document);
            if (compat_tools == null || compat_tools.children.size != 1)
                return manifest_failure (job, path, "renamed manifest lost its compat_tools entry");
            tool = compat_tools.children.get (0);
            var display_name = tool.get_child ("display_name");
            if (display_name == null || display_name.value == null ||
                display_name.value_start < 0 || display_name.value_end < display_name.value_start)
                return manifest_failure (job, path, "display_name is missing or invalid");
            content = document.replace_value (display_name, display_title);
            if (!Utils.Filesystem.modify_file (path, content)) {
                warning ("Could not rewrite compatibility manifest for %s at %s: file write failed", job.title, path);
                job.error_message = _ ("Failed to update compatibilitytool.vdf");
                return ReturnCode.FILESYSTEM_ERROR;
            }
            return ReturnCode.RUNNER_INSTALLED;
        }

        internal static string latest_steam_key (Models.Tool tool, Models.Variant? variant, bool managed_manifest = false) {
            if (managed_manifest)
                return "protonplus-%s-latest".printf (tool.provider_id);
            if (variant != null && !variant.is_default)
                return "protonplus-%s-latest-%s".printf (tool.provider_id, variant.id);
            return "%s Latest".printf (tool.title);
        }

        private ReturnCode manifest_failure (InstallJob job, string path, string reason) {
            warning ("Could not rewrite compatibility manifest for %s at %s: %s", job.title, path, reason);
            job.error_message = _ ("The compatibility tool manifest is invalid or incomplete");
            return ReturnCode.INVALID_DATA;
        }

        protected virtual async ReturnCode prepare_staged_installation (InstallJob job, string path) {
            return ReturnCode.RUNNER_INSTALLED;
        }

        protected virtual bool persist_runner_install_metadata (InstallJob job, string path) {
            var runner = job.tool as Models.Tools.ProviderTool;
            if (runner == null)
                return false;
            var metadata = new Utils.Metadata ();
            metadata.runner_endpoint = runner.endpoint;
            metadata.runner_title = runner.title;
            metadata.tag = job.release.source_tag != "" ? job.release.source_tag : job.release.title;
            metadata.provider_id = runner.provider_id;
            metadata.tool_id = runner.id;
            metadata.launcher_id = runner.group.launcher.tool_target_id;
            metadata.variant_id = job.selected_variant_identity ();
            metadata.release_id = job.release.upstream_release_id;
            metadata.install_mode = job.mode == InstallJob.Mode.LATEST ? "latest" : "versioned";
            return metadata.save (path);
        }

        private async bool rollback_replaced_runner (string directory, string backup) {
            var failed = "%s.failed".printf (backup);
            if (!yield Utils.Filesystem.move_directory_atomic (directory, failed))
                return false;
            if (!yield Utils.Filesystem.move_directory_atomic (backup, directory)) {
                yield Utils.Filesystem.move_directory_atomic (failed, directory);
                return false;
            }
            return yield Utils.Filesystem.delete_directory (failed);
        }

        private bool release_matches_installed_version (Models.Release release, string directory) {
            var version_path = Path.build_filename (directory, "version");
            var proton_path = Path.build_filename (directory, "proton");
            if (!FileUtils.test (version_path, FileTest.IS_REGULAR) ||
                !FileUtils.test (proton_path, FileTest.IS_REGULAR))
                return false;
            var version_content = Utils.Filesystem.get_file_content (version_path);
            var parts = version_content.split (" ");
            if (parts.length < 2)
                return false;
            var version_title = parts[1].strip ();
            var proton_content = Utils.Filesystem.get_file_content (proton_path);
            var start_word = "CURRENT_PREFIX_VERSION=\"";
            var start = proton_content.index_of (start_word, 0);
            if (start == -1)
                return false;
            start += start_word.length;
            var end = proton_content.index_of ("\"", start);
            if (end == -1)
                return false;
            var proton_title = proton_content.substring (start, end - start);
            var title = release.source_tag != "" ? release.source_tag : release.title;
            return title == version_title || title == proton_title;
        }

        private bool persist_runner_identity (
            Utils.Metadata metadata,
            Models.Tools.ProviderTool runner,
            string directory,
            string tag,
            string release_id,
            string variant_id
        ) {
            metadata.runner_endpoint = runner.endpoint;
            metadata.runner_title = runner.title;
            metadata.provider_id = runner.provider_id;
            metadata.tool_id = runner.id;
            metadata.launcher_id = runner.group.launcher.tool_target_id;
            metadata.install_mode = "latest";
            if (variant_id != "")
                metadata.variant_id = variant_id;
            if (tag != "")
                metadata.tag = tag;
            if (release_id != "")
                metadata.release_id = release_id;
            return metadata.save (directory);
        }

    }
}
