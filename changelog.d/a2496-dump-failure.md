Fixed
A weekly server backup whose database dump fails now ends as a failed run instead of a warning, so a broken dump is caught the same day rather than days later when the old copy ages out. The rest of the backup still runs and uploads first.
