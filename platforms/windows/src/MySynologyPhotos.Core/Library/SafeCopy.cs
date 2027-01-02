namespace MySynologyPhotos.Library;

/// <summary>
/// Copies that the user keeps. A copy gets its real name only when it is complete:
/// half a photo with the right name would pass for a good backup. Until then it is
/// a ".part" file in the same folder, which stays there only when the app is killed.
/// </summary>
public static class SafeCopy
{
    /// <summary>To the file the user chose. Replaces it only when they were asked about that, else the copy may get another name. Returns its path.</summary>
    public static string To(string source, string target, bool replace)
    {
        if (!replace) return AsNew(source, Path.GetDirectoryName(target)!, Path.GetFileName(target));
        using var from = File.OpenRead(source);
        Over(from, target);
        return target;
    }

    /// <summary>Never replaces a file that is already there: the second one becomes "name (2)". Returns its path.</summary>
    public static string AsNew(string source, string folder, string name)
    {
        using var from = File.OpenRead(source);
        return AsNew(from, folder, name);
    }

    internal static string AsNew(Stream from, string folder, string name) => Write(from, folder, part =>
    {
        for (var n = 1; ; n++)
        {
            var target = Path.Combine(folder, n == 1 ? name : $"{Path.GetFileNameWithoutExtension(name)} ({n}){Path.GetExtension(name)}");
            // An empty file takes the name first. Only the system can do that without a gap between the look and
            // the deed, and a move that replaces nothing has such a gap on Linux.
            try { new FileStream(target, FileMode.CreateNew).Dispose(); }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException && Path.Exists(target)) { continue; }
            try { File.Move(part, target, overwrite: true); }
            catch
            {
                if (new FileInfo(target) is { Exists: true, Length: 0 }) LocalFiles.TryDelete(target);
                throw;
            }
            return target;
        }
    });

    /// <summary>The old file stays as it is until the new one is complete.</summary>
    internal static void Over(Stream from, string target)
    {
        // The file behind a link is replaced, not the link.
        var file = File.Exists(target) ? File.ResolveLinkTarget(target, returnFinalTarget: true)?.FullName ?? target : target;
        Write(from, Path.GetDirectoryName(file)!, part => { File.Move(part, file, overwrite: true); return file; });
    }

    private static string Write(Stream from, string folder, Func<string, string> finish)
    {
        var part = Path.Combine(folder, $".{Guid.NewGuid():N}.part");
        using (var file = new FileStream(part, FileMode.CreateNew)) // from here on the file is ours
        {
            try
            {
                from.CopyTo(file);
                file.Flush(flushToDisk: true); // a full disk can show only here
            }
            catch
            {
                file.Dispose();
                LocalFiles.TryDelete(part);
                throw;
            }
        }
        try { return finish(part); }
        catch { LocalFiles.TryDelete(part); throw; }
    }
}
