using System.Security.Cryptography;
using System.Text;

namespace MySynologyPhotos.Library;

/// <summary>
/// Downloaded originals. The core downloads every time it is asked, so this
/// looks on disk first. The files stay in the core's own folder, which the core
/// empties on sign out and when the account changes.
/// </summary>
public sealed class OriginalsStore(PhotosClient client, string cacheFolder, Func<long> limitBytes)
{
    /// <summary>
    /// The only extensions a local copy can get. The name comes from the NAS
    /// and Windows picks a program by it, so ".exe" must never get through.
    /// </summary>
    private static readonly HashSet<string> Extensions = new(StringComparer.OrdinalIgnoreCase)
    {
        "jpg", "jpeg", "png", "gif", "bmp", "tif", "tiff", "webp", "heic", "heif", "avif", "dng", "cr2", "cr3", "nef", "arw", "orf",
        "raf", "rw2", "pef", "srw", "mov", "mp4", "m4v", "avi", "mkv", "3gp", "3g2", "m2ts", "mts", "ts", "webm", "mpg", "mpeg", "wmv",
    };

    private readonly string _folder = Path.Combine(cacheFolder, "originals");
    private readonly string _opened = Path.Combine(cacheFolder, "opened");
    private readonly Dictionary<string, Task<string>> _running = [];
    private int _account;

    /// <summary>
    /// The account signed out. The core empties the folder, but a download on
    /// its way would still land in it, so those are thrown away when they arrive.
    /// </summary>
    public void Forget()
    {
        lock (_running) { _account++; _running.Clear(); }
        try { foreach (var file in new DirectoryInfo(_folder).GetFiles()) LocalFiles.TryDelete(file.FullName); }
        catch (IOException) { }
        RemoveOpened();
    }

    /// <summary>
    /// A copy for another program. Read only, because it is removed at the next
    /// start and at sign out: work saved into it would be lost without a word.
    /// </summary>
    public async Task<string> CopyToOpenAsync(Space space, Asset asset)
    {
        int account;
        lock (_running) account = _account;
        var source = await GetAsync(space, asset).ConfigureAwait(false);
        var target = Path.Combine(Directory.CreateDirectory(Path.Combine(_opened, Guid.NewGuid().ToString("N"))).FullName, CopyName(asset));
        await Task.Run(() => File.Copy(source, target)).ConfigureAwait(false);
        lock (_running) if (account == _account)
        {
            File.SetAttributes(target, FileAttributes.ReadOnly);
            return target;
        }
        LocalFiles.TryDeleteFolder(Path.GetDirectoryName(target)!);
        throw new OperationCanceledException("Signed out.");
    }

    public void RemoveOpened()
    {
        if (!Directory.Exists(_opened)) return;
        // One by one, so a copy that is still open keeps only itself. It goes next time.
        try { foreach (var folder in Directory.GetDirectories(_opened)) LocalFiles.TryDeleteFolder(folder); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
    }

    /// <summary>The path of the full file, from disk when it was downloaded before.</summary>
    public Task<string> GetAsync(Space space, Asset asset)
    {
        lock (_running)
        {
            var name = LocalName(space, asset);
            if (_running.TryGetValue(name, out var running)) return running;
            var task = LoadAsync(space, asset, Path.Combine(_folder, name));
            if (task.IsCompleted) return task;
            _running[name] = task;
            _ = task.ContinueWith(_ => { lock (_running) if (_running.GetValueOrDefault(name) == task) _running.Remove(name); }, TaskScheduler.Default);
            return task;
        }
    }

    private async Task<string> LoadAsync(Space space, Asset asset, string path)
    {
        var account = _account;
        if (File.Exists(path))
        {
            Touch(path);
            return path;
        }
        var downloaded = await client.Remote(c => c.DownloadOriginal(space, asset.unitId, asset.cacheKey)).ConfigureAwait(false);
        lock (_running)
        {
            if (account == _account) File.Move(downloaded, path, overwrite: true);
            else
            {
                LocalFiles.TryDelete(downloaded);
                throw new OperationCanceledException("Signed out.");
            }
        }
        Prune(path);
        return path;
    }

    /// <summary>Removes the files not used for the longest time until the rest fits.</summary>
    internal void Prune(string? keep = null)
    {
        try
        {
            var files = new DirectoryInfo(_folder).GetFiles().OrderByDescending(f => f.LastWriteTimeUtc).ToArray();
            long total = 0;
            foreach (var file in files)
            {
                total += file.Length;
                if (total <= limitBytes() || file.FullName == keep) continue;
                if (LocalFiles.TryDelete(file.FullName)) total -= file.Length; // in use: next time
            }
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
    }

    internal static string LocalName(Space space, Asset asset) =>
        Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes($"{space}/{asset.unitId}/{asset.cacheKey}")))[..32]
        + "." + Extension(asset);

    internal static string Extension(Asset asset)
    {
        var name = Path.GetExtension(asset.filename.Trim()).TrimStart('.').ToLowerInvariant();
        var isVideo = asset.mediaKind == MediaKind.Video;
        // The video part of a Live Photo carries the name of its still.
        if (Extensions.Contains(name) && !(isVideo && name is ("heic" or "heif" or "jpg" or "jpeg"))) return name;
        var container = asset.containerType.Trim().ToLowerInvariant();
        return isVideo ? (Extensions.Contains(container) ? container : "mov") : "jpg";
    }

    /// <summary>A name for a copy the user saves: only a file name, valid on Windows, with a media extension.</summary>
    public static string CopyName(Asset asset)
    {
        var last = asset.filename.Replace('\\', '/').Split('/')[^1];
        var stem = string.Concat((last.LastIndexOf('.') is >= 0 and var dot ? last[..dot] : last).Select(c => Path.GetInvalidFileNameChars().Contains(c) ? '_' : c)).Trim(' ', '.');
        return $"{(stem.Length == 0 ? "photo" : stem)}.{Extension(asset)}";
    }

    private static void Touch(string path)
    {
        try { File.SetLastWriteTimeUtc(path, DateTime.UtcNow); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
    }
}
