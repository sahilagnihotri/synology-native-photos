namespace MySynologyPhotos.Library;

/// <summary>Removing files that the app made on this PC.</summary>
internal static class LocalFiles
{
    private static readonly EnumerationOptions All = new() { RecurseSubdirectories = true, AttributesToSkip = FileAttributes.ReparsePoint };

    /// <summary>Removes a folder, or as much of it as possible when a file is in use. False when something is left.</summary>
    internal static bool TryDeleteFolder(string folder)
    {
        if (!Directory.Exists(folder)) return true;
        try
        {
            foreach (var file in Directory.GetFiles(folder, "*", All)) TryDelete(file);
            Directory.Delete(folder, recursive: true);
            return true;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return false; }
    }

    /// <summary>Also a read only file, which Windows would refuse.</summary>
    internal static bool TryDelete(string file)
    {
        try
        {
            if (!File.Exists(file)) return true;
            File.SetAttributes(file, FileAttributes.Normal);
            File.Delete(file);
            return true;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return false; }
    }
}
