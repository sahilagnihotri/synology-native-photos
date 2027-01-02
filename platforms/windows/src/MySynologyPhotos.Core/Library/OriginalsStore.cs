using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;

namespace MySynologyPhotos.Library;

/// <summary>
/// Downloaded originals. The core downloads every time it is asked, so this
/// looks on disk first. The files stay in the core's own folder, which the core
/// empties on sign out and when the account changes.
/// </summary>
public sealed partial class OriginalsStore(PhotosClient client, string cacheFolder, Func<long> limitBytes)
{
    /// <summary>
    /// The only extensions a local copy can get. The name comes from the NAS
    /// and Windows picks a program by it, so ".exe" must never get through.
    /// </summary>
    private static readonly HashSet<string> Extensions = new(StringComparer.OrdinalIgnoreCase)
    {
        "jpg", "jpeg", "png", "gif", "bmp", "tif", "tiff", "webp", "heic", "heif", "avif", "dng", "cr2", "cr3", "nef", "arw", "orf",
        "raf", "rw2", "pef", "srw", "mov", "mp4", "m4v", "avi", "mkv", "3gp", "3g2", "m2ts", "mts", "ts", "webm", "mpg", "mpeg", "wmv",
        // Less common ones, which would otherwise get the wrong name ".jpg". The same list as in CopyFile.swift.
        "jpe", "jfif", "hif", "heics", "jp2", "jxl", "psd", "tga", "raw", "rwl", "crw", "nrw", "sr2", "srf", "3fr", "iiq", "x3f", "erf",
        "kdc", "dcr", "mrw", "mef", "mos", "gpr", "qt", "flv", "f4v", "ogv", "asf", "vob", "m2t", "mpe", "divx",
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
        try { await Task.Run(() => File.Copy(source, target)).ConfigureAwait(false); }
        catch { LocalFiles.TryDeleteFolder(Path.GetDirectoryName(target)!); throw; }
        lock (_running) if (account == _account)
        {
            File.SetAttributes(target, FileAttributes.ReadOnly);
            return target;
        }
        LocalFiles.TryDeleteFolder(Path.GetDirectoryName(target)!);
        throw new OperationCanceledException("Signed out.");
    }

    /// <summary>
    /// Copies for a drag to another program, in one folder and with their real
    /// names. Never the files of the cache: the other program may move them.
    /// Read only for the same reason as <see cref="CopyToOpenAsync"/>.
    /// </summary>
    public async Task<IReadOnlyList<string>> CopyToDragAsync(Space space, IReadOnlyList<Asset> assets)
    {
        int account;
        lock (_running) account = _account;
        var folder = Directory.CreateDirectory(Path.Combine(_opened, Guid.NewGuid().ToString("N"))).FullName;
        var copies = new List<string>(assets.Count);
        try
        {
            foreach (var asset in assets)
            {
                var source = await GetAsync(space, asset).ConfigureAwait(false);
                copies.Add(await Task.Run(() => CopyAsNew(source, folder, CopyName(asset))).ConfigureAwait(false));
                lock (_running) if (account != _account) throw new OperationCanceledException("Signed out.");
                File.SetAttributes(copies[^1], FileAttributes.ReadOnly);
            }
            return copies;
        }
        catch { LocalFiles.TryDeleteFolder(folder); throw; }
    }

    /// <summary>Never replaces a file that is already there: the second one becomes "name (2)".</summary>
    public static string CopyAsNew(string source, string folder, string name)
    {
        for (var n = 1; ; n++)
        {
            var target = Path.Combine(folder, n == 1 ? name : $"{Path.GetFileNameWithoutExtension(name)} ({n}){Path.GetExtension(name)}");
            if (File.Exists(target)) continue;
            File.Copy(source, target);
            return target;
        }
    }

    /// <summary>True when none of them needs a download any more.</summary>
    public bool AreHere(Space space, IEnumerable<Asset> assets) => assets.All(a => File.Exists(Path.Combine(_folder, LocalName(space, a))));

    /// <summary>What the downloaded originals and the copies for other programs take on this PC.</summary>
    public (long Bytes, int Files) Usage()
    {
        try
        {
            var files = new[] { _folder, _opened }.Where(Directory.Exists)
                .SelectMany(f => new DirectoryInfo(f).GetFiles("*", SearchOption.AllDirectories)).ToArray();
            return (files.Sum(f => f.Length), files.Length);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return (0, 0); }
    }

    /// <summary>Removes the downloaded originals and those copies. False when some had to stay, because they are in use.</summary>
    public bool Clear()
    {
        lock (_running)
        {
            if (_running.Values.Any(t => !t.IsCompleted)) return false; // its file has no final name yet
            _running.Clear(); // finished ones, whose files go now
            var gone = RemoveOpened();
            if (!Directory.Exists(_folder)) return gone;
            try { foreach (var file in new DirectoryInfo(_folder).GetFiles()) gone &= LocalFiles.TryDelete(file.FullName); }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return false; }
            return gone;
        }
    }

    /// <summary>False when a copy had to stay, because it is open.</summary>
    public bool RemoveOpened()
    {
        if (!Directory.Exists(_opened)) return true;
        var gone = true;
        // One by one, so a copy that is still open keeps only itself. It goes next time.
        try { foreach (var folder in Directory.GetDirectories(_opened)) gone &= LocalFiles.TryDeleteFolder(folder); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return false; }
        return gone;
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
            // The core writes a running download under this name.
            var files = new DirectoryInfo(_folder).GetFiles().Where(f => !f.Name.StartsWith(".tmp-", StringComparison.Ordinal)).OrderByDescending(f => f.LastWriteTimeUtc).ToArray();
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
        if (Extensions.Contains(name) && !(isVideo && name is ("heic" or "heif" or "heics" or "hif" or "jpg" or "jpeg" or "jpe" or "jfif"))) return name;
        var container = asset.containerType.Trim().ToLowerInvariant();
        return isVideo ? (Extensions.Contains(container) ? container : "mov") : "jpg";
    }

    /// <summary>A name for a copy the user saves: only a file name, valid on Windows (also on Linux, where a disk may be shared with it), with a media extension.</summary>
    public static string CopyName(Asset asset)
    {
        var last = asset.filename.Replace('\\', '/').Split('/')[^1];
        var stem = string.Concat((last.LastIndexOf('.') is >= 0 and var dot ? last[..dot] : last).Select(c => c < 32 || "<>:\"/\\|?*".Contains(c) ? '_' : c)).Trim(' ', '.');
        if (DeviceName().IsMatch(stem)) stem = "_" + stem;
        return $"{(stem.Length == 0 ? "photo" : stem)}.{Extension(asset)}";
    }

    /// <summary>In older Windows versions these names mean a device also with an extension, and a copy would go nowhere.</summary>
    [GeneratedRegex(@"^(CON|PRN|AUX|NUL|(COM|LPT)[0-9¹²³]) *(\.|$)", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant)]
    private static partial Regex DeviceName();

    private static void Touch(string path)
    {
        try { File.SetLastWriteTimeUtc(path, DateTime.UtcNow); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
    }
}
