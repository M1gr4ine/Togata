package app.togata.next;

import java.util.regex.Pattern;

/** Shared import and playback constraints for app-private video copies. */
final class ImportedMedia {
    static final String DIRECTORY = "profile/imports";
    static final long MAX_BYTES = 16L << 30;
    private static final String EXTENSIONS = "mp4|m4v|mkv|webm|mov|avi|flv|mpeg|mpg|m2ts|ts|wmv|ogv|vob";
    private static final Pattern EXTENSION = Pattern.compile(EXTENSIONS);
    private static final Pattern NAME = Pattern.compile("[a-f0-9]{32}\\.(?:" + EXTENSIONS + ")");

    private ImportedMedia() {}

    static boolean validExtension(String extension) {
        return EXTENSION.matcher(extension).matches();
    }

    static boolean validName(String name) {
        return NAME.matcher(name).matches();
    }
}
