namespace ProtonPlus.LaunchOptions {
    using Gee;

    /* The writer is intentionally independent of GTK.  It accepts parsed source
     * plus semantic selections and either returns one complete, safe launch line
     * or refuses to make a change. */
    public enum LaunchCommandWriteStatus {
        UNCHANGED_PRISTINE_SOURCE,
        FRESH_MANAGED_OUTPUT,
        SOURCE_PRESERVING_MANAGED_MERGE,
        UNCHANGED_UNMANAGED_SOURCE,
        BLOCKED_UNSAFE_SOURCE,
        BLOCKED_INVALID_SELECTIONS,
        INCOMPLETE_ADAPTER_COVERAGE,
        CAPABILITY_CONTEXT_REQUIRED,
        BLOCKED_CUSTOM_WRAPPER_CONFLICT
    }

    public class LaunchCommandWriteResult : Object {
        public LaunchCommandWriteStatus status { get; construct; }
        public bool writing_allowed { get; construct; }
        public bool requires_persistence { get; construct; }
        public string launch_line { get; construct; }
        public LaunchCommandParseResult parsed { get; construct; }
        public ArrayList<LaunchCommandCompositionDiagnostic> composition_diagnostics { get; private set; }
        public ArrayList<string> writer_diagnostics { get; private set; }
        public ArrayList<string> modified_option_ids { get; private set; }
        public ArrayList<int> preserved_token_spans { get; private set; }
        public ArrayList<int> replaced_token_spans { get; private set; }

        public LaunchCommandWriteResult (LaunchCommandWriteStatus status,
                                         LaunchCommandParseResult parsed,
                                         bool writing_allowed = false,
                                         bool requires_persistence = false,
                                         string launch_line = "") {
            Object (status: status, parsed: parsed, writing_allowed: writing_allowed,
                    requires_persistence: requires_persistence, launch_line: launch_line);
            composition_diagnostics = new ArrayList<LaunchCommandCompositionDiagnostic> ();
            writer_diagnostics = new ArrayList<string> ();
            modified_option_ids = new ArrayList<string> ();
            preserved_token_spans = new ArrayList<int> ();
            replaced_token_spans = new ArrayList<int> ();
        }
    }

    public class LaunchCommandWriteRequest : Object {
        public LaunchCommandParseResult parsed;
        public LaunchCommandSelection[] selections;
        public string[] modified_option_ids;
        public string[] adapter_diagnostics;
        public LaunchCommandCapabilityContext? capabilities;
        public bool explicit_clear;
        public bool retain_placeholder_for_arguments_only;
        public bool preserve_unedited_custom_arguments;
        public bool preserve_unedited_custom_environment;

        public LaunchCommandWriteRequest (LaunchCommandParseResult parsed,
                                          LaunchCommandSelection[] selections,
                                          string[] modified_option_ids = {},
                                          string[] adapter_diagnostics = {},
                                          LaunchCommandCapabilityContext? capabilities = null,
                                          bool explicit_clear = false,
                                          bool retain_placeholder_for_arguments_only = false,
                                          bool preserve_unedited_custom_arguments = false,
                                          bool preserve_unedited_custom_environment = false) {
            Object ();
            this.parsed = parsed;
            this.selections = selections;
            this.modified_option_ids = modified_option_ids;
            this.adapter_diagnostics = adapter_diagnostics;
            this.capabilities = capabilities;
            this.explicit_clear = explicit_clear;
            this.retain_placeholder_for_arguments_only = retain_placeholder_for_arguments_only;
            this.preserve_unedited_custom_arguments = preserve_unedited_custom_arguments;
            this.preserve_unedited_custom_environment = preserve_unedited_custom_environment;
        }
    }

    class CustomArgumentReplacements : Object {
        public HashMap<int, string> anchored { get; private set; }
        public ArrayList<string> additions { get; private set; }
        public bool preserve_unedited;

        public CustomArgumentReplacements () {
            anchored = new HashMap<int, string> ();
            additions = new ArrayList<string> ();
        }
    }

    public class LaunchCommandWriter : Object {
        LaunchOptionCatalog catalog;
        LaunchCommandComposer composer;
        LaunchCommandParser parser;
        LaunchOptionCapabilityResolver capability_resolver;

        public LaunchCommandWriter (LaunchOptionCatalog? catalog = null,
                                    LaunchCommandComposer? composer = null,
                                    LaunchCommandParser? parser = null) {
            this.catalog = catalog ?? new LaunchOptionCatalog ();
            this.composer = composer ?? new LaunchCommandComposer (this.catalog);
            this.parser = parser ?? new LaunchCommandParser (this.catalog);
            this.capability_resolver = new LaunchOptionCapabilityResolver (this.catalog);
        }

        public LaunchCommandWriteResult prepare (LaunchCommandWriteRequest request) {
            var changed = new HashSet<string> ();
            foreach (var id in request.modified_option_ids) changed.add (id);

            if (changed.size == 0 && !request.explicit_clear)
                return new LaunchCommandWriteResult (request.parsed.is_structurally_safe
                    ? LaunchCommandWriteStatus.UNCHANGED_PRISTINE_SOURCE
                    : LaunchCommandWriteStatus.UNCHANGED_UNMANAGED_SOURCE,
                    request.parsed, true, false, request.parsed.original_input);

            if (request.adapter_diagnostics.length > 0) {
                var blocked = new LaunchCommandWriteResult (LaunchCommandWriteStatus.INCOMPLETE_ADAPTER_COVERAGE, request.parsed);
                foreach (var diagnostic in request.adapter_diagnostics) blocked.writer_diagnostics.add (diagnostic);
                return blocked;
            }

            if (requires_context (request.selections) && request.capabilities == null) {
                var blocked = new LaunchCommandWriteResult (LaunchCommandWriteStatus.CAPABILITY_CONTEXT_REQUIRED, request.parsed);
                blocked.writer_diagnostics.add ("A runtime capability context is required before launch options can be saved.");
                return blocked;
            }

            var wrapper_id = LaunchCustomWrapperInput.OPTION_ID;
            if (!request.explicit_clear && changed.contains (wrapper_id) && request.parsed.has_unrecognized_prefix)
                return wrapper_conflict (request.parsed, _("This game's existing launch prefix cannot be merged with a custom wrapper."));

            if (!request.explicit_clear && !safe_to_merge (request.parsed, changed)) {
                var blocked = new LaunchCommandWriteResult (LaunchCommandWriteStatus.BLOCKED_UNSAFE_SOURCE, request.parsed);
                blocked.writer_diagnostics.add ("Custom shell content cannot be merged safely.");
                return blocked;
            }

            foreach (var selection in request.selections) {
                var metadata = catalog.lookup (selection.option_id);
                if (metadata == null)
                    continue;
                var eligibility = capability_resolver.evaluate_selection (metadata, selection,
                    request.capabilities, false);
                if (!eligibility.may_activate) {
                    var blocked = new LaunchCommandWriteResult (
                        LaunchCommandWriteStatus.BLOCKED_INVALID_SELECTIONS, request.parsed);
                    blocked.writer_diagnostics.add (eligibility.reason);
                    return blocked;
                }
            }

            var custom_environment_id = LaunchCustomEnvironmentInput.OPTION_ID;
            var custom_environment = collect_custom_argument_replacements (request, changed, custom_environment_id);
            var edited_environment = get_edited_custom_environment (request.parsed, custom_environment);
            var composition_selections = new ArrayList<LaunchCommandSelection> ();
            foreach (var selection in request.selections) {
                if (selection.option_id != custom_environment_id || request.explicit_clear)
                    composition_selections.add (selection);
                else if (edited_environment.length > 0)
                    composition_selections.add (new LaunchCommandSelection (custom_environment_id, edited_environment));
            }
            var composed = composer.compose (new LaunchCommandCompositionRequest (
                composition_selections.to_array (), request.capabilities ?? new LaunchCommandCapabilityContext (),
                request.retain_placeholder_for_arguments_only));
            if (!composed.is_valid) {
                var blocked = new LaunchCommandWriteResult (LaunchCommandWriteStatus.BLOCKED_INVALID_SELECTIONS, request.parsed);
                foreach (var diagnostic in composed.diagnostics) blocked.composition_diagnostics.add (diagnostic);
                return blocked;
            }

            /* Clear is a full-source replacement session, not a one-shot empty
             * return. If the user enables options after clearing, compose the
             * complete new command without merging any old raw content back. */
            if (request.explicit_clear) {
                var replacement_line = composed.launch_line;
                if (composed.plan.game_arguments.length > 0
                    && needs_game_argument_boundary (parser.parse (replacement_line)))
                    replacement_line = "%command% " + replacement_line;
                var replacement = new LaunchCommandWriteResult (
                    LaunchCommandWriteStatus.SOURCE_PRESERVING_MANAGED_MERGE,
                    request.parsed, true,
                    replacement_line != request.parsed.original_input,
                    replacement_line
                );
                foreach (var id in request.modified_option_ids)
                    replacement.modified_option_ids.add (id);
                foreach (var diagnostic in composed.diagnostics)
                    replacement.composition_diagnostics.add (diagnostic);
                return replacement;
            }

            var wrapper_index = request.parsed.custom_wrapper_index;
            var custom_wrapper = wrapper_index >= 0 ? request.parsed.tokens[wrapper_index].raw : "";
            if (changed.contains (wrapper_id)) {
                var selected_wrapper = composed.plan.custom_wrapper;
                if (request.preserve_unedited_custom_arguments && wrapper_index >= 0 && selected_wrapper != "") {
                    var selected_words = new LaunchOptionShellTokenizer ().tokenize (selected_wrapper);
                    if (selected_words.size != 1 || selected_words[0].value != request.parsed.tokens[wrapper_index].value)
                        return wrapper_conflict (request.parsed, _("This game already has a different custom wrapper. Edit the game individually to replace it."));
                    changed.remove (wrapper_id);
                    if (changed.size == 0)
                        return new LaunchCommandWriteResult (LaunchCommandWriteStatus.UNCHANGED_PRISTINE_SOURCE,
                            request.parsed, true, false, request.parsed.original_input);
                } else {
                    custom_wrapper = selected_wrapper;
                }
            }

            /* Dynamic custom arguments are merged from their source anchors.
             * Exclude them from the generated semantic skeleton so raw values
             * such as FOO=bar or an unknown wrapper cannot be reclassified and
             * hide otherwise managed game arguments during the second parse. */
            var generated_composition = composer.compose (new LaunchCommandCompositionRequest (
                managed_merge_selections (request.selections),
                request.capabilities ?? new LaunchCommandCapabilityContext (),
                request.retain_placeholder_for_arguments_only
            ));
            var generated = parser.parse (generated_composition.launch_line);
            foreach (var occurrence in request.parsed.occurrences) {
                var owner = occurrence.wrapper_id;
                if (occurrence.environment_key != "" && owner != ""
                    && wrapper_selection_changed (owner, changed)
                    && wrapper_invocation (request.parsed, owner) != null
                    && wrapper_invocation (generated, owner) == null)
                    changed.add (occurrence.option_id);
            }
            var custom_arguments = collect_custom_argument_replacements (
                request, changed, "custom-game-arguments"
            );
            var launch_line = only_dynamic_game_arguments_changed (changed)
                ? merge_custom_arguments_in_source (request.parsed, custom_arguments)
                : merge (request.parsed, generated, changed, custom_arguments, custom_environment,
                    request.selections, custom_wrapper);
            var parsed_output = parser.parse (launch_line);
            if (needs_game_argument_boundary (parsed_output)) {
                launch_line = "%command% " + launch_line;
                parsed_output = parser.parse (launch_line);
            }
            var duplicate = duplicate_custom_environment_key (parsed_output, edited_environment)
                ?? duplicate_changed_environment_key (parsed_output, changed);
            if (duplicate != null) {
                var blocked = new LaunchCommandWriteResult (
                    LaunchCommandWriteStatus.BLOCKED_INVALID_SELECTIONS, request.parsed);
                blocked.writer_diagnostics.add (_("The existing launch options already use %s. Edit that assignment before adding this option.").printf (duplicate));
                return blocked;
            }
            var result = new LaunchCommandWriteResult (
                request.parsed.original_input == "" ? LaunchCommandWriteStatus.FRESH_MANAGED_OUTPUT
                                                     : LaunchCommandWriteStatus.SOURCE_PRESERVING_MANAGED_MERGE,
                request.parsed, true, launch_line != request.parsed.original_input, launch_line);
            foreach (var id in request.modified_option_ids) {
                if (changed.contains (id)) result.modified_option_ids.add (id);
            }
            foreach (var diagnostic in composed.diagnostics) result.composition_diagnostics.add (diagnostic);
            record_spans (result, request.parsed, changed, !custom_environment.preserve_unedited);
            return result;
        }

        bool needs_game_argument_boundary (LaunchCommandParseResult parsed) {
            // Steam accepts bare arguments. Keep the boundary explicit when those
            // words would reimport as an assignment or wrapper.
            foreach (var diagnostic in parsed.diagnostics) {
                if (diagnostic.code == LaunchCommandParseDiagnosticCode.MISSING_COMMAND_BOUNDARY)
                    return true;
            }
            return false;
        }

        string[] get_edited_custom_environment (
            LaunchCommandParseResult source, CustomArgumentReplacements replacements
        ) {
            var edited = new ArrayList<string> ();
            foreach (var entry in replacements.anchored.entries) {
                if (!unrecognized_environment_at (source, entry.key) || source.tokens[entry.key].raw != entry.value)
                    edited.add (entry.value);
            }
            edited.add_all (replacements.additions);
            return edited.to_array ();
        }

        string? duplicate_custom_environment_key (LaunchCommandParseResult parsed, string[] edited_environment) {
            if (parsed.command_boundary_indexes.size != 1 || edited_environment.length == 0)
                return null;

            var edited_keys = new HashSet<string> ();
            foreach (var raw in edited_environment)
                edited_keys.add (environment_key (raw));

            var seen = new HashSet<string> ();
            for (var index = 0; index < parsed.command_boundary_indexes[0]; index++) {
                string key, value;
                if (!LaunchCommandParser.split_environment_assignment (parsed.tokens[index].raw, out key, out value))
                    break;
                if (edited_keys.contains (key) && !seen.add (key))
                    return key;
            }
            return null;
        }

        string? duplicate_changed_environment_key (LaunchCommandParseResult parsed, HashSet<string> changed) {
            var used = new HashSet<string> ();
            var duplicates = new HashSet<string> ();
            foreach (var token in parsed.unrecognized_tokens) {
                if (token.kind == LaunchCommandUnrecognizedKind.UNKNOWN_ENVIRONMENT_ASSIGNMENT)
                    used.add (environment_key (token.token.value));
            }
            foreach (var occurrence in parsed.occurrences) {
                if (occurrence.environment_key != "" && !used.add (occurrence.environment_key))
                    duplicates.add (occurrence.environment_key);
            }
            foreach (var occurrence in parsed.occurrences) {
                if (changed.contains (occurrence.option_id) && duplicates.contains (occurrence.environment_key))
                    return occurrence.environment_key;
            }
            return null;
        }

        LaunchCommandWriteResult wrapper_conflict (LaunchCommandParseResult parsed, string message) {
            var result = new LaunchCommandWriteResult (LaunchCommandWriteStatus.BLOCKED_CUSTOM_WRAPPER_CONFLICT, parsed);
            result.writer_diagnostics.add (message);
            return result;
        }

        /* Batch editing supplies one logical intent but every Steam game owns
         * its source text.  Keep parsing here so callers cannot accidentally
         * reuse a result prepared for a different game. */
        public LaunchCommandWriteResult prepare_source (string source,
                                                         LaunchCommandSelection[] selections,
                                                         string[] modified_option_ids = {},
                                                         string[] adapter_diagnostics = {},
                                                         LaunchCommandCapabilityContext? capabilities = null,
                                                         bool explicit_clear = false,
                                                         bool retain_placeholder_for_arguments_only = false,
                                                         bool preserve_unedited_custom_arguments = false,
                                                         bool preserve_unedited_custom_environment = false) {
            var parsed = parser.parse (source);
            if (!explicit_clear && parsed.command_boundary_indexes.size == 1
                && parsed.command_boundary_indexes[0] == 0)
                retain_placeholder_for_arguments_only = true;
            return prepare (new LaunchCommandWriteRequest (parsed, selections,
                modified_option_ids, adapter_diagnostics, capabilities, explicit_clear,
                retain_placeholder_for_arguments_only, preserve_unedited_custom_arguments, preserve_unedited_custom_environment));
        }

        // Rebase only when the changed options have stable semantic identities.
        // Token-indexed edits and full replacements require the original source.
        public LaunchCommandWriteResult? prepare_against_current (LaunchCommandWriteRequest request, string current) {
            if (request.parsed.original_input == current)
                return prepare (request);
            if (request.explicit_clear)
                return null;
            var fresh = parser.parse (current);
            var changed = new HashSet<string> ();
            changed.add_all_array (request.modified_option_ids);
            if (!safe_to_merge (request.parsed, changed) || !safe_to_merge (fresh, changed))
                return null;
            var selections = new ArrayList<LaunchCommandSelection> ();
            foreach (var id in request.modified_option_ids) {
                var semantics = catalog.lookup (id)?.semantics;
                if (semantics == null || semantics.wrapper_id != "" ||
                    (semantics.kind != LaunchOptionSemanticKind.ENVIRONMENT_ASSIGNMENT &&
                     !(semantics.kind == LaunchOptionSemanticKind.GAME_ARGUMENT &&
                       semantics.emission_mode == LaunchOptionEmissionMode.FIXED_TOKENS)))
                    return null;
                if (edited_tokens (request.parsed, id, semantics.environment_key) !=
                    edited_tokens (fresh, id, semantics.environment_key))
                    return null;
                foreach (var selection in request.selections)
                    if (selection.option_id == id)
                        selections.add (selection);
            }
            return prepare_source (current, selections.to_array (), request.modified_option_ids,
                request.adapter_diagnostics, request.capabilities, false,
                request.retain_placeholder_for_arguments_only, true, true);
        }

        private string edited_tokens (LaunchCommandParseResult parsed, string id, string key) {
            var result = new StringBuilder ();
            for (var index = 0; index < parsed.tokens.size; index++) {
                var token = parsed.tokens[index];
                var occurrence = occurrence_at (parsed, index);
                if ((occurrence != null && (occurrence.option_id == id ||
                     (key != "" && occurrence.environment_key == key))) ||
                    (key != "" && unrecognized_environment_at (parsed, index) && environment_key (token.raw) == key))
                    result.append_printf ("%d:%s", token.raw.length, token.raw);
            }
            return result.str;
        }

        public string prepare_optiscaler_override (string source, string dll) throws Error {
            if (!Regex.match_simple ("\\A[a-z0-9]+\\z", dll))
                throw new IOError.INVALID_ARGUMENT (_("Choose a supported OptiScaler DLL name."));
            var parsed = parser.parse (source);
            validate_optiscaler_source (parsed);
            if (runner_optiscaler_enabled_in (parsed))
                throw new IOError.BUSY (_("Disable the runner's OptiScaler integration before installing standalone OptiScaler."));

            var assignment = "WINEDLLOVERRIDES=";
            var override_index = -1;
            var raw_offset = 0;
            var override_offset = 0;
            for (var i = 0; i < parsed.tokens.size; i++) {
                var token = parsed.tokens[i];
                var offset = source.index_of (token.raw, raw_offset);
                raw_offset = offset + token.raw.length;
                if (i >= (parsed.command_boundaries.size == 0 ? 0 : parsed.command_boundary_indexes[0]))
                    break;
                if (!token.value.has_prefix (assignment))
                    continue;
                if (override_index >= 0 || !token.raw.has_prefix (assignment) || offset < 0)
                    throw new IOError.INVALID_DATA (_("The game's Wine DLL overrides are ambiguous."));
                override_index = i;
                override_offset = offset;
            }
            if (override_index < 0) {
                var command = source;
                if (parsed.command_boundaries.size == 0)
                    command = source == "" ? "%command%" : "%command% " + source;
                return assignment + dll + "=n,b " + command;
            }

            var word = parsed.tokens[override_index];
            var value = word.value.substring (assignment.length);
            if (has_optiscaler_dll_override (value, dll))
                return source;
            var end = override_offset + word.raw.length;
            return source.substring (0, end) + Shell.quote ((value == "" ? "" : ";") + dll + "=n,b")
                + source.substring (end);
        }

        public static bool enables_runner_optiscaler (string source) {
            return runner_optiscaler_enabled_in (new LaunchCommandParser ().parse (source));
        }

        private static bool runner_optiscaler_enabled_in (LaunchCommandParseResult parsed) {
            const string FLAG = "PROTON_USE_OPTISCALER=";
            const string CONFIG = "PROTON_ADD_CONFIG=";
            var end = parsed.command_boundary_indexes.size == 0 ? 0 : parsed.command_boundary_indexes[0];
            for (var i = 0; i < end; i++) {
                var value = parsed.tokens[i].value;
                if (value.has_prefix (FLAG) && runner_optiscaler_enabled (value.substring (FLAG.length), null))
                    return true;
                if (value.has_prefix (CONFIG) && runner_optiscaler_enabled (null, value.substring (CONFIG.length)))
                    return true;
            }
            return false;
        }

        internal static bool runner_optiscaler_enabled (string? flag, string? configuration) {
            if (flag != null && flag != "" && flag != "0")
                return true;
            foreach (var entry in (configuration ?? "").split (",")) {
                if (entry == "optiscaler" || entry.has_prefix ("optiscaler="))
                    return true;
            }
            return false;
        }

        private static bool has_optiscaler_dll_override (string value, string dll) throws Error {
            var found = false;
            foreach (var entry in value.split (";")) {
                var parts = entry.split ("=", 2);
                foreach (var name in parts[0].split (",")) {
                    var spelling = name.strip ().ascii_down ().replace ("\\", "/");
                    var stem = Path.get_basename (spelling);
                    if (stem.has_suffix (".dll"))
                        stem = stem.substring (0, stem.length - 4);
                    if (stem != dll && stem != "*" + dll && stem != "*")
                        continue;
                    if (found || stem != dll || spelling.contains ("/") || parts.length != 2 || parts[1] != "n,b")
                        throw new IOError.BUSY (_("The selected DLL conflicts with an existing Wine override."));
                    found = true;
                }
            }
            return found;
        }

        public string remove_optiscaler_override (string current, string before, string after, string dll) throws Error {
            if (before == after || current == before)
                return current;
            if (current == after)
                return before;

            int ignored;
            var before_word = wine_override_word (parser.parse (before), out ignored);
            var after_word = wine_override_word (parser.parse (after), out ignored);
            int offset;
            var current_word = wine_override_word (parser.parse (current), out offset);
            if (current_word == null)
                return current;
            if (after_word != null && current_word == after_word) {
                var end = offset + current_word.length;
                if (before_word == null && end < current.length && current[end] == ' ')
                    end++;
                return current.substring (0, offset) + (before_word ?? "") + current.substring (end);
            }
            var current_token = new LaunchOptionShellTokenizer ().tokenize (current_word)[0];
            if (!has_optiscaler_dll_override (current_token.value.substring ("WINEDLLOVERRIDES=".length), dll))
                return current;
            throw new IOError.BUSY (_("The OptiScaler Wine override was edited. Remove it from Steam launch options before uninstalling."));
        }

        static string? wine_override_word (LaunchCommandParseResult parsed, out int offset) throws Error {
            offset = 0;
            validate_optiscaler_source (parsed);
            if (parsed.command_boundary_indexes.size == 0)
                return null;
            string? result = null;
            var next = 0;
            for (var i = 0; i < parsed.command_boundary_indexes[0]; i++) {
                var token = parsed.tokens[i];
                var start = parsed.original_input.index_of (token.raw, next);
                next = start + token.raw.length;
                if (!token.value.has_prefix ("WINEDLLOVERRIDES="))
                    continue;
                if (start < 0 || result != null)
                    throw new IOError.INVALID_DATA (_("The game's Wine DLL overrides are ambiguous."));
                result = token.raw;
                offset = start;
            }
            return result;
        }

        static void validate_optiscaler_source (LaunchCommandParseResult parsed) throws Error {
            if (parsed.diagnostics.size > 0 || parsed.original_input.contains ("\n") || parsed.original_input.contains ("\r"))
                throw new IOError.INVALID_DATA (_("The game's launch options cannot be changed safely."));
        }

        bool requires_context (LaunchCommandSelection[] selections) {
            foreach (var selection in selections) {
                var metadata = catalog.lookup (selection.option_id);
                if (metadata == null || metadata.semantics == null) continue;
                if (metadata.semantics.get_required_capabilities ().length > 0
                    || (metadata.semantics.kind == LaunchOptionSemanticKind.WRAPPER_SELECTOR
                        && selection.wrapper_id != "")) return true;
            }
            return false;
        }

        LaunchCommandSelection[] managed_merge_selections (
            LaunchCommandSelection[] selections
        ) {
            var filtered = new ArrayList<LaunchCommandSelection> ();
            foreach (var selection in selections) {
                var metadata = catalog.lookup (selection.option_id);
                var mode = metadata?.semantics?.emission_mode;
                if (mode == LaunchOptionEmissionMode.DYNAMIC_GAME_ARGUMENTS
                    || mode == LaunchOptionEmissionMode.DYNAMIC_ENVIRONMENT_ASSIGNMENTS
                    || mode == LaunchOptionEmissionMode.DYNAMIC_WRAPPER_EXECUTABLE)
                    continue;
                filtered.add (selection);
            }
            return filtered.to_array ();
        }

        bool safe_to_merge (LaunchCommandParseResult parsed, HashSet<string> changed) {
            if (parsed.command_boundary_indexes.size > 1 || needs_game_argument_boundary (parsed)
                || parsed.original_input.contains ("\n") || parsed.original_input.contains ("\r"))
                return false;
            if (trailing_shell_comment (parsed) != "" && parsed.opaque_tokens.size != 1)
                return false;
            foreach (var token in parsed.opaque_tokens) {
                if (token.has_shell_separator)
                    return false;
            }
            foreach (var diagnostic in parsed.diagnostics) {
                if (diagnostic.code == LaunchCommandParseDiagnosticCode.EMBEDDED_COMMAND_BOUNDARY)
                    return false;
            }
            var only_custom_arguments_changed = only_dynamic_game_arguments_changed (changed);
            if (only_custom_arguments_changed && has_custom_argument_source (parsed))
                return true;

            if (parsed.has_unrecognized_prefix && has_changed_wrapper (changed) && parsed.wrappers.size > 0) {
                var first_wrapper = parsed.wrappers[0].executable_indexes[0];
                foreach (var token in parsed.unrecognized_tokens) {
                    if (token.kind == LaunchCommandUnrecognizedKind.UNKNOWN_TOKEN && token.token_index > first_wrapper)
                        return false;
                }
            }
            for (var index = 0; index < parsed.tokens.size; index++) {
                if (parsed.tokens[index].is_opaque
                    && !parsed.is_preserved_game_argument_index (index))
                    return false;
            }
            foreach (var diagnostic in parsed.diagnostics) {
                if (diagnostic.code == LaunchCommandParseDiagnosticCode.UNSAFE_SHELL_TOKEN
                    && parsed.is_preserved_game_argument_index (diagnostic.token_index))
                    continue;
                return false;
            }
            var environment_keys = new HashSet<string> ();
            foreach (var occurrence in parsed.occurrences) {
                if (!is_environment (occurrence)) continue;
                if (environment_keys.contains (occurrence.environment_key)) return false;
                environment_keys.add (occurrence.environment_key);
            }
            foreach (var token in parsed.unrecognized_tokens) {
                if (token.kind != LaunchCommandUnrecognizedKind.PRESERVED_GAME_COMMAND_CONTENT
                    && token.kind != LaunchCommandUnrecognizedKind.UNKNOWN_ENVIRONMENT_ASSIGNMENT
                    && !parsed.is_custom_game_argument_index (token.token_index))
                    return false;
            }
            foreach (var occurrence in parsed.occurrences) {
                foreach (var index in occurrence.token_indexes) {
                    if (changed.contains (occurrence.option_id)) continue;
                    if (index < 0 || index >= parsed.tokens.size) return false;
                }
            }
            return true;
        }

        bool only_dynamic_game_arguments_changed (HashSet<string> changed) {
            if (changed.size == 0)
                return false;
            foreach (var id in changed) {
                var metadata = catalog.lookup (id);
                if (metadata == null || metadata.semantics == null
                    || metadata.semantics.kind != LaunchOptionSemanticKind.GAME_ARGUMENT
                    || metadata.semantics.emission_mode != LaunchOptionEmissionMode.DYNAMIC_GAME_ARGUMENTS)
                    return false;
            }
            return true;
        }

        bool has_custom_argument_source (LaunchCommandParseResult parsed) {
            for (var index = 0; index < parsed.tokens.size; index++)
                if (parsed.is_custom_game_argument_index (index)) return true;
            return false;
        }

        string trailing_shell_comment (LaunchCommandParseResult parsed) {
            if (parsed.tokens.size == 0)
                return "";
            var last = parsed.tokens[parsed.tokens.size - 1];
            return last.is_opaque && last.raw.has_prefix ("#") ? last.raw : "";
        }

        string take_preserved_comment (ArrayList<string> output, LaunchCommandParseResult source) {
            var comment = trailing_shell_comment (source);
            if (comment != "" && output.size > 0 && output[output.size - 1] == comment)
                return output.remove_at (output.size - 1);
            return "";
        }

        string environment_key (string value) {
            var separator = value.index_of_char ('=');
            return separator > 0 ? value.substring (0, separator) : "";
        }

        CustomArgumentReplacements collect_custom_argument_replacements (
            LaunchCommandWriteRequest request, HashSet<string> changed, string option_id
        ) {
            var replacements = new CustomArgumentReplacements () {
                preserve_unedited = option_id == LaunchCustomEnvironmentInput.OPTION_ID
                    ? request.preserve_unedited_custom_environment : request.preserve_unedited_custom_arguments
            };
            if (!changed.contains (option_id))
                return replacements;
            foreach (var selection in request.selections) {
                if (selection.option_id != option_id)
                    continue;
                var anchors_match_source = selection.value_source_identity == ""
                    || selection.value_source_identity == request.parsed.original_input;
                var values = selection.get_values ();
                for (var position = 0; position < values.length; position++) {
                    var raw = selection.values_are_serialized || option_id == LaunchCustomEnvironmentInput.OPTION_ID
                        ? values[position] : LaunchCommandComposer.shell_word (values[position]);
                    var source_index = anchors_match_source
                        ? selection.get_value_source_index (position) : -1;
                    if (source_index >= 0)
                        replacements.anchored.set (source_index, raw);
                    else
                        replacements.additions.add (raw);
                }
            }
            return replacements;
        }

        string merge_custom_arguments_in_source (
            LaunchCommandParseResult source, CustomArgumentReplacements replacements
        ) {
            var output = new ArrayList<string> ();
            for (var index = 0; index < source.tokens.size; index++) {
                if (replacements.preserve_unedited || !source.is_custom_game_argument_index (index)) {
                    output.add (source.tokens[index].raw);
                    continue;
                }
                if (replacements.anchored.has_key (index))
                    output.add (replacements.anchored.get (index));
            }
            var comment = take_preserved_comment (output, source);
            foreach (var addition in replacements.additions)
                output.add (addition);
            if (comment != "")
                output.add (comment);
            return string.joinv (" ", output.to_array ());
        }

        string merge (LaunchCommandParseResult source, LaunchCommandParseResult generated,
                      HashSet<string> changed, CustomArgumentReplacements custom_arguments,
                      CustomArgumentReplacements custom_environment,
                      LaunchCommandSelection[] selections, string custom_wrapper) {
            var source_boundary = source.command_boundary_indexes.size == 1
                ? source.command_boundary_indexes[0] : -1;
            var generated_boundary = generated.command_boundary_indexes.size == 1
                ? generated.command_boundary_indexes[0] : -1;
            var output = new ArrayList<string> ();
            var emitted = new HashSet<string> ();
            var custom_arguments_changed = has_changed_dynamic_game_arguments (changed);
            var replace_unrecognized_arguments = custom_arguments_changed && !custom_arguments.preserve_unedited;

            var replace_custom_environment = changed.contains (LaunchCustomEnvironmentInput.OPTION_ID)
                && !custom_environment.preserve_unedited;
            /* Keep source assignments in order and replace custom entries at their original slots. */
            for (var index = 0; index < source_boundary; index++) {
                var occurrence = occurrence_at (source, index);
                if (occurrence != null && output_role_at (source, index) == Region.ENVIRONMENT
                    && !changed.contains (occurrence.option_id))
                    output.add (source.tokens[index].raw);
                else if (unrecognized_environment_at (source, index))
                    append_source_custom_argument (
                        output, source, index, custom_environment, replace_custom_environment
                    );
            }
            append_generated_region (output, generated, 0, generated_boundary, changed, emitted, Region.ENVIRONMENT);
            foreach (var assignment in custom_environment.additions)
                output.add (assignment);

            bool rebuild_wrappers = has_changed_wrapper (changed);
            // Keep source words on the same side of each wrapper and its delimiter.
            for (var index = 0; index < source_boundary; index++) {
                if (index == source.custom_wrapper_index || unrecognized_environment_at (source, index))
                    continue;
                var is_wrapper_token = is_wrapper_token_at (source, index);
                if (is_wrapper_token && rebuild_wrappers)
                    continue;
                if (source.is_custom_game_argument_index (index))
                    append_source_custom_argument (output, source, index, custom_arguments, replace_unrecognized_arguments);
                else if (is_wrapper_token)
                    output.add (source.tokens[index].raw);
            }

            if (rebuild_wrappers) {
                append_merged_wrappers (
                    output, source, generated, changed, emitted,
                    custom_arguments, replace_unrecognized_arguments, selections
                );
            }

            if (custom_wrapper != "")
                output.add (custom_wrapper);
            bool needs_boundary = output.size > 0 || generated_boundary >= 0
                || (source_boundary == 0 && !has_changed_game_arguments (changed));
            if (needs_boundary) output.add ("%command%");

            for (var index = source_boundary >= 0 ? source_boundary + 1 : 0;
                 index < source.tokens.size; index++) {
                var occurrence = occurrence_at (source, index);
                if (replace_unrecognized_arguments && source.is_custom_game_argument_index (index)) {
                    append_source_custom_argument (
                        output, source, index, custom_arguments, true
                    );
                    continue;
                }
                if ((occurrence == null || occurrence.semantic_kind == LaunchOptionSemanticKind.GAME_ARGUMENT)
                    && (occurrence == null || !changed.contains (occurrence.option_id)))
                    output.add (source.tokens[index].raw);
            }
            var comment = take_preserved_comment (output, source);
            append_generated_region (output, generated, generated_boundary + 1, generated.tokens.size,
                changed, emitted, Region.GAME_ARGUMENT);
            if (custom_arguments_changed) {
                foreach (var addition in custom_arguments.additions)
                    output.add (addition);
            }
            if (comment != "")
                output.add (comment);
            return string.joinv (" ", output.to_array ());
        }

        void append_source_custom_argument (
            ArrayList<string> output, LaunchCommandParseResult source, int index,
            CustomArgumentReplacements replacements, bool replace
        ) {
            if (!replace)
                output.add (source.tokens[index].raw);
            else if (replacements.anchored.has_key (index))
                output.add (replacements.anchored.get (index));
        }

        enum Region { ENVIRONMENT, WRAPPER, GAME_ARGUMENT }

        void append_generated_region (ArrayList<string> output, LaunchCommandParseResult generated,
                                      int start, int end, HashSet<string> changed,
                                      HashSet<string> emitted, Region region, bool include_all = false) {
            if (start < 0) start = 0;
            for (var index = start; index < end; index++) {
                var occurrence = occurrence_at (generated, index);
                if (output_role_at (generated, index) != region)
                    continue;
                if (include_all && region == Region.WRAPPER) {
                    /* Ownership is structural, not option-kind based.  A
                     * composite option may produce both an environment token
                     * and a wrapper argument, but each source index has one
                     * role and therefore one output region. */
                    output.add (generated.tokens[index].raw);
                    emitted.add ("token:%d".printf (index));
                    continue;
                }
                if (occurrence == null) continue;
                if (!include_all && !changed.contains (occurrence.option_id)) continue;
                var key = "token:%d".printf (index);
                if (emitted.contains (key)) continue;
                output.add (generated.tokens[index].raw);
                emitted.add (key);
            }
        }

        Region output_role_at (LaunchCommandParseResult parsed, int index) {
            if (index == parsed.custom_wrapper_index)
                return Region.WRAPPER;
            var occurrence = occurrence_at (parsed, index);
            if (occurrence != null) {
                if (occurrence.semantic_kind == LaunchOptionSemanticKind.GAME_ARGUMENT)
                    return Region.GAME_ARGUMENT;
                if (occurrence.semantic_kind == LaunchOptionSemanticKind.ENVIRONMENT_ASSIGNMENT)
                    return Region.ENVIRONMENT;
            }
            var boundary = parsed.command_boundary_indexes.size == 1
                ? parsed.command_boundary_indexes[0] : -1;
            if (boundary >= 0 && index > boundary)
                return Region.GAME_ARGUMENT;
            if (is_wrapper_token_at (parsed, index))
                return Region.WRAPPER;
            return Region.ENVIRONMENT;
        }

        void append_merged_wrappers (ArrayList<string> output, LaunchCommandParseResult source,
                                     LaunchCommandParseResult generated, HashSet<string> changed,
                                     HashSet<string> emitted,
                                     CustomArgumentReplacements custom_arguments,
                                     bool replace_custom_arguments,
                                     LaunchCommandSelection[] selections) {
            var invocations = new ArrayList<LaunchCommandWrapperInvocation> ();
            foreach (var invocation in source.wrappers) {
                if (!wrapper_selection_changed (invocation.wrapper_id, changed) ||
                    wrapper_invocation (generated, invocation.wrapper_id) != null) {
                    invocations.add (invocation);
                    continue;
                }

                var group = catalog.lookup_wrapper (invocation.wrapper_id).mutual_exclusion_group;
                foreach (var candidate in generated.wrappers) {
                    if (group != "" && group == catalog.lookup_wrapper (candidate.wrapper_id).mutual_exclusion_group
                        && wrapper_invocation (source, candidate.wrapper_id) == null && !invocations.contains (candidate)) {
                        invocations.add (candidate);
                        break;
                    }
                }
            }

            // Give new wrappers a catalog position without reordering source wrappers.
            foreach (var invocation in generated.wrappers) {
                if (wrapper_invocation (source, invocation.wrapper_id) != null || invocations.contains (invocation))
                    continue;
                var priority = catalog.lookup_wrapper (invocation.wrapper_id).nesting_priority;
                var insert_at = 0;
                while (insert_at < invocations.size &&
                    catalog.lookup_wrapper (invocations[insert_at].wrapper_id).nesting_priority <= priority)
                    insert_at++;
                invocations.insert (insert_at, invocation);
            }

            var edited = new HashSet<string> ();
            foreach (var invocation in invocations) {
                if (generated.wrappers.contains (invocation)) {
                    append_wrapper_tokens (output, generated, invocation, emitted, custom_arguments, false);
                    continue;
                }

                var id = invocation.wrapper_id;
                var replacement = wrapper_invocation (generated, id);
                // A replacement uses the first invocation loaded by the editor.
                // A removal without a replacement can affect every occurrence.
                if (wrapper_changed (id, changed) && (replacement == null || edited.add (id))) {
                    append_edited_wrapper (
                        output, source, invocation, generated, replacement,
                        changed, custom_arguments, replace_custom_arguments, selections
                    );
                } else {
                    append_wrapper_tokens (
                        output, source, invocation, emitted,
                        custom_arguments, replace_custom_arguments
                    );
                }
            }
        }

        void append_edited_wrapper (
            ArrayList<string> output, LaunchCommandParseResult source, LaunchCommandWrapperInvocation invocation,
            LaunchCommandParseResult generated, LaunchCommandWrapperInvocation? replacement, HashSet<string> changed,
            CustomArgumentReplacements custom_arguments, bool replace_custom_arguments, LaunchCommandSelection[] selections
        ) {
            var edited_arguments = new HashMap<string, ArrayList<string>> ();
            var edited_order = new ArrayList<string> ();
            foreach (var index in replacement?.argument_indexes ?? new ArrayList<int> ()) {
                var occurrence = occurrence_at (generated, index);
                if (occurrence == null || !changed.contains (occurrence.option_id))
                    continue;
                var id = occurrence.option_id;
                if (!edited_arguments.has_key (id)) {
                    edited_arguments.set (id, new ArrayList<string> ());
                    edited_order.add (id);
                }
                edited_arguments.get (id).add (generated.tokens[index].raw);
            }

            var extra_id = changed_extra_wrapper_arguments (invocation.wrapper_id, changed);
            if (extra_id != "") {
                var extra_arguments = new ArrayList<string> ();
                foreach (var selection in selections) {
                    if (selection.option_id == extra_id)
                        foreach (var value in selection.get_values ())
                            extra_arguments.add (value);
                }
                edited_arguments.set (extra_id, extra_arguments);
                edited_order.add (extra_id);
            }

            foreach (var index in invocation.executable_indexes)
                output.add (source.tokens[index].raw);
            foreach (var index in invocation.argument_indexes) {
                var occurrence = occurrence_at (source, index);
                var id = occurrence != null ? occurrence.option_id : extra_id;
                if (changed.contains (id))
                    append_edited_arguments (output, edited_arguments, id);
                else if (invocation.unknown_argument_indexes.contains (index))
                    append_source_custom_argument (output, source, index, custom_arguments, replace_custom_arguments);
                else
                    output.add (source.tokens[index].raw);
            }
            foreach (var id in edited_order)
                append_edited_arguments (output, edited_arguments, id);
            if (invocation.delimiter_index >= 0)
                output.add (source.tokens[invocation.delimiter_index].raw);
        }

        void append_edited_arguments (
            ArrayList<string> output, HashMap<string, ArrayList<string>> arguments, string id
        ) {
            var values = arguments.get (id);
            if (values == null)
                return;
            output.add_all (values);
            arguments.unset (id);
        }

        string changed_extra_wrapper_arguments (string wrapper_id, HashSet<string> changed) {
            foreach (var id in changed) {
                var semantics = catalog.lookup (id)?.semantics;
                if (semantics != null && semantics.wrapper_id == wrapper_id
                    && semantics.emission_mode == LaunchOptionEmissionMode.DYNAMIC_WRAPPER_ARGUMENT
                    && semantics.parse_shape == null)
                    return id;
            }
            return "";
        }

        LaunchCommandWrapperInvocation? wrapper_invocation (LaunchCommandParseResult parsed, string id) {
            foreach (var invocation in parsed.wrappers)
                if (invocation.wrapper_id == id)
                    return invocation;
            return null;
        }

        void append_wrapper_tokens (ArrayList<string> output, LaunchCommandParseResult parsed,
                                    LaunchCommandWrapperInvocation invocation, HashSet<string> emitted,
                                    CustomArgumentReplacements custom_arguments,
                                    bool replace_custom_arguments) {
            var indexes = new ArrayList<int> ();
            foreach (var index in invocation.executable_indexes) indexes.add (index);
            foreach (var index in invocation.argument_indexes) indexes.add (index);
            if (invocation.delimiter_index >= 0) indexes.add (invocation.delimiter_index);
            indexes.sort ((first, second) => first - second);
            foreach (var index in indexes) {
                var key = "wrapper:%s:%d".printf (parsed.original_input, index);
                if (!emitted.contains (key)) {
                    if (parsed.is_custom_game_argument_index (index))
                        append_source_custom_argument (
                            output, parsed, index, custom_arguments, replace_custom_arguments
                        );
                    else
                        output.add (parsed.tokens[index].raw);
                    emitted.add (key);
                }
            }
        }

        bool wrapper_selection_changed (string wrapper_id, HashSet<string> changed) {
            foreach (var id in changed) {
                var semantics = catalog.lookup (id)?.semantics;
                if (semantics == null)
                    continue;
                if (semantics.kind == LaunchOptionSemanticKind.WRAPPER_SELECTOR
                    && wrapper_id in semantics.selectable_wrapper_ids)
                    return true;
                if ((semantics.kind == LaunchOptionSemanticKind.PREFIX_WRAPPER
                        || semantics.kind == LaunchOptionSemanticKind.DELIMITED_WRAPPER)
                    && semantics.wrapper_id == wrapper_id)
                    return true;
            }
            return false;
        }

        bool wrapper_changed (string wrapper_id, HashSet<string> changed) {
            foreach (var id in changed) {
                var metadata = catalog.lookup (id);
                if (metadata == null || metadata.semantics == null)
                    continue;
                var semantics = metadata.semantics;
                if (semantics.wrapper_id == wrapper_id)
                    return true;
                if (semantics.kind == LaunchOptionSemanticKind.WRAPPER_SELECTOR
                    && wrapper_id in semantics.selectable_wrapper_ids)
                    return true;
            }
            return false;
        }

        bool is_environment (LaunchCommandOptionOccurrence occurrence) {
            return occurrence.semantic_kind == LaunchOptionSemanticKind.ENVIRONMENT_ASSIGNMENT;
        }

        bool has_changed_wrapper (HashSet<string> changed) {
            foreach (var id in changed) {
                var metadata = catalog.lookup (id);
                if (metadata == null || metadata.semantics == null) continue;
                var kind = metadata.semantics.kind;
                if (kind == LaunchOptionSemanticKind.PREFIX_WRAPPER || kind == LaunchOptionSemanticKind.DELIMITED_WRAPPER
                    || kind == LaunchOptionSemanticKind.WRAPPER_SELECTOR || kind == LaunchOptionSemanticKind.WRAPPER_ARGUMENT
                    || metadata.semantics.wrapper_id != "") return true;
            }
            return false;
        }

        bool has_changed_game_arguments (HashSet<string> changed) {
            foreach (var id in changed) {
                var metadata = catalog.lookup (id);
                if (metadata != null && metadata.semantics != null
                    && metadata.semantics.kind == LaunchOptionSemanticKind.GAME_ARGUMENT) return true;
            }
            return false;
        }

        bool has_changed_dynamic_game_arguments (HashSet<string> changed) {
            foreach (var id in changed) {
                var metadata = catalog.lookup (id);
                if (metadata != null && metadata.semantics != null
                    && metadata.semantics.kind == LaunchOptionSemanticKind.GAME_ARGUMENT
                    && metadata.semantics.emission_mode == LaunchOptionEmissionMode.DYNAMIC_GAME_ARGUMENTS)
                    return true;
            }
            return false;
        }

        LaunchCommandOptionOccurrence? occurrence_at (LaunchCommandParseResult parsed, int index) {
            foreach (var occurrence in parsed.occurrences)
                foreach (var owned in occurrence.token_indexes)
                    if (owned == index) return occurrence;
            return null;
        }

        bool unrecognized_environment_at (LaunchCommandParseResult parsed, int index) {
            foreach (var token in parsed.unrecognized_tokens)
                if (token.token_index == index
                    && token.kind == LaunchCommandUnrecognizedKind.UNKNOWN_ENVIRONMENT_ASSIGNMENT) return true;
            return false;
        }

        bool is_wrapper_token_at (LaunchCommandParseResult parsed, int index) {
            foreach (var wrapper in parsed.wrappers) {
                foreach (var executable in wrapper.executable_indexes)
                    if (executable == index) return true;
                if (wrapper.delimiter_index == index) return true;
                foreach (var argument in wrapper.argument_indexes)
                    if (argument == index) return true;
            }
            return false;
        }

        void record_spans (LaunchCommandWriteResult result, LaunchCommandParseResult parsed,
                           HashSet<string> changed, bool replace_custom_environment) {
            for (var index = 0; index < parsed.tokens.size; index++) {
                var occurrence = occurrence_at (parsed, index);
                if ((occurrence != null && changed.contains (occurrence.option_id))
                    || (replace_custom_environment && changed.contains (LaunchCustomEnvironmentInput.OPTION_ID)
                        && unrecognized_environment_at (parsed, index)))
                    result.replaced_token_spans.add (index);
                else result.preserved_token_spans.add (index);
            }
        }
    }
}
