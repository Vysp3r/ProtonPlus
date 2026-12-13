namespace ProtonPlus {
    public enum ReturnCode {
        REQUEST_FAILED,
        INVALID_DATA,
        DOWNLOAD_FAILED,
        FILESYSTEM_ERROR,
        OPERATION_IN_PROGRESS,
        RUNNER_ALREADY_INSTALLED,
        RUNNER_NOT_INSTALLED,
        INVALID_CONFIGURATION,
        UNSUPPORTED_OPERATION,
        RELEASES_LOADED,
        NOTHING_TO_UPDATE,
        RUNNERS_IN_USE,
        PROCESS_INSPECTION_FAILED,
        RUNNERS_UPDATED,
        RUNNER_UPDATED,
        RUNNER_INSTALLED,
        RUNNER_REMOVED,
        VALID_REQUEST,
        CONNECTION_ISSUE,
        CONNECTION_REFUSED,
        CONNECTION_UNKNOWN,
        API_LIMIT_REACHED,
        INVALID_ACCESS_TOKEN,
        TLS_HANDSHAKE_ERROR,
        UNSUPPORTED_EXTENSION,
        EXTRACTION_FAILED,
        INCOMPATIBLE_VARIANT,
        SYMLINKED_TOOL_DIRECTORY,
        UPDATE_AVAILABLE,
        LUTRIS_RUNNER_REQUIRED,
        LIBRARY_INSPECTION_FAILED,
        RELEASE_LOOKUP_CANCELLED,
        RELEASE_LOOKUP_TIMED_OUT,
        GAMING_ACTIVE,
        GAMING_STATE_UNKNOWN,
        DECKY_SCHEDULE_OWNER,
        SLOT_CHANGED,
        STORAGE_UNAVAILABLE
    }

    public string get_return_code_message (ReturnCode code) {
        switch (code) {
        case ReturnCode.STORAGE_UNAVAILABLE:
            return _("Storage unavailable");
        case ReturnCode.GAMING_ACTIVE:
            return _("A game is running in Gaming Mode.");
        case ReturnCode.GAMING_STATE_UNKNOWN:
            return _("Gaming Mode game activity could not be confirmed.");
        case ReturnCode.DECKY_SCHEDULE_OWNER:
            return _("Decky is responsible for native Steam updates in Gaming Mode.");
        case ReturnCode.SLOT_CHANGED:
            return _("The installed slot changed during the update check.");
        case ReturnCode.RELEASE_LOOKUP_CANCELLED:
            return _("The release lookup was canceled.");
        case ReturnCode.RELEASE_LOOKUP_TIMED_OUT:
            return _("The release lookup timed out.");
        case ReturnCode.REQUEST_FAILED:
            return _ ("The request could not be completed.");
        case ReturnCode.INVALID_DATA:
            return _ ("The required data is invalid or incomplete.");
        case ReturnCode.DOWNLOAD_FAILED:
            return _ ("The download failed.");
        case ReturnCode.FILESYSTEM_ERROR:
            return _ ("A filesystem operation failed.");
        case ReturnCode.OPERATION_IN_PROGRESS:
            return _ ("This compatibility tool is already being processed.");
        case ReturnCode.RUNNER_ALREADY_INSTALLED:
            return _ ("This compatibility tool is already installed.");
        case ReturnCode.RUNNER_NOT_INSTALLED:
            return _ ("This compatibility tool is not installed.");
        case ReturnCode.INVALID_CONFIGURATION:
            return _ ("This compatibility tool is not configured correctly.");
        case ReturnCode.UNSUPPORTED_OPERATION:
            return _ ("This operation is not supported for this compatibility tool.");
        case ReturnCode.CONNECTION_ISSUE:
        case ReturnCode.CONNECTION_REFUSED:
        case ReturnCode.CONNECTION_UNKNOWN:
            return _ ("Unable to reach the API.");
        case ReturnCode.API_LIMIT_REACHED:
            return _ ("API limit reached.");
        case ReturnCode.INVALID_ACCESS_TOKEN:
            return _ ("Invalid access token.");
        case ReturnCode.TLS_HANDSHAKE_ERROR:
            return _ ("A secure connection could not be established.");
        case ReturnCode.UNSUPPORTED_EXTENSION:
            return _ ("This archive format is not supported.");
        case ReturnCode.EXTRACTION_FAILED:
            return _ ("The archive could not be extracted.");
        case ReturnCode.INCOMPATIBLE_VARIANT:
            return _ ("The selected variant is not compatible with this system.");
        case ReturnCode.SYMLINKED_TOOL_DIRECTORY:
            return _ ("ProtonPlus cannot replace a compatibility tool directory that is a symbolic link.");
        case ReturnCode.LUTRIS_RUNNER_REQUIRED:
            return _("A Lutris game uses this runner.");
        case ReturnCode.LIBRARY_INSPECTION_FAILED:
            return _("Could not check the Lutris library.");
        case ReturnCode.RUNNERS_IN_USE:
            return _ ("A compatibility tool is currently in use. Close the running game and try again.");
        case ReturnCode.PROCESS_INSPECTION_FAILED:
            return _ ("Running compatibility tools could not be checked. Try again before changing an installed tool.");
        default:
            return _ ("The operation could not be completed.");
        }
    }
}
