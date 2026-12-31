using Microsoft.UI.Xaml.Media.Imaging;

namespace MySynologyPhotos.Desktop;

/// <summary>
/// Pictures for the grids. The core keeps the files on disk; this keeps the
/// most recent ones decoded and limits how many load at once. UI thread only.
/// </summary>
public sealed class ThumbnailService(PhotosClient client, Func<long> limitBytes)
{
    private long _bytes;
    private readonly SemaphoreSlim _slots = new(8);
    private readonly Dictionary<string, LinkedListNode<(string Key, BitmapImage Image)>> _cache = [];
    private readonly LinkedList<(string Key, BitmapImage Image)> _order = [];

    public BitmapImage? Cached(Space space, long unitId, string cacheKey) => Find(Key(space, unitId, cacheKey));

    /// <summary>Null when there is no picture or the cell moved on.</summary>
    public Task<BitmapImage?> LoadAsync(Space space, long unitId, string cacheKey, CancellationToken cancel) =>
        LoadAsync(Key(space, unitId, cacheKey), async () =>
        {
            try { return (await client.Remote(c => c.Thumbnail(space, unitId, cacheKey, ThumbnailSize.M))).bytes; }
            // Some items have no thumbnail of their own, only a preview.
            catch (CoreException e) when (e is not CoreException.Auth)
            {
                cancel.ThrowIfCancellationRequested();
                return (await client.Remote(c => c.Thumbnail(space, unitId, cacheKey, ThumbnailSize.Preview))).bytes;
            }
        }, cancel);

    /// <summary>A path in the recycle bin can be used again by another file, so the key has more than the path.</summary>
    public Task<BitmapImage?> LoadRecycledAsync(RecycleItem item, CancellationToken cancel) =>
        LoadAsync($"recycled:{item.deletedAt}/{item.fileSize}/{item.recyclePath}", () => client.Remote(c => c.RecycleThumbnail(item.recyclePath, "medium")), cancel);

    /// <summary>The account signed out. Pictures still on their way are not kept.</summary>
    public void Clear() { _account++; _cache.Clear(); _order.Clear(); _bytes = 0; }
    private int _account;

    private async Task<BitmapImage?> LoadAsync(string key, Func<Task<byte[]>> fetch, CancellationToken cancel)
    {
        if (Find(key) is { } known) return known;
        var account = _account;
        try
        {
            await _slots.WaitAsync(cancel);
            try
            {
                if (Find(key) is { } meanwhile) return meanwhile;
                var image = await DecodeAsync(await fetch());
                if (account != _account) return null;
                Keep(key, image);
                return cancel.IsCancellationRequested ? null : image;
            }
            finally { _slots.Release(); }
        }
        catch (Exception) { return null; } // the cell keeps its placeholder
    }

    public static async Task<BitmapImage> DecodeAsync(byte[] bytes)
    {
        using var stream = new MemoryStream(bytes).AsRandomAccessStream();
        var image = new BitmapImage();
        await image.SetSourceAsync(stream);
        return image;
    }

    private BitmapImage? Find(string key)
    {
        if (!_cache.TryGetValue(key, out var node)) return null;
        _order.Remove(node);
        _order.AddFirst(node);
        return node.Value.Image;
    }

    private void Keep(string key, BitmapImage image)
    {
        if (_cache.ContainsKey(key)) return;
        _cache[key] = _order.AddFirst((key, image));
        _bytes += Size(image);
        while (_bytes > limitBytes() && _order.Count > 1)
        {
            var (oldKey, oldImage) = _order.Last!.Value;
            _bytes -= Size(oldImage);
            _cache.Remove(oldKey);
            _order.RemoveLast();
        }
    }

    /// <summary>Four bytes per pixel once decoded.</summary>
    private static long Size(BitmapImage image) => 4L * image.PixelWidth * image.PixelHeight;

    private static string Key(Space space, long unitId, string cacheKey) => $"{space}/{unitId}/{cacheKey}";
}
