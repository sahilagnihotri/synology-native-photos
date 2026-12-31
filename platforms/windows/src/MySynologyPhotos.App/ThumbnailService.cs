using MySynologyPhotos.Trash;
#if WINDOWS
using Picture = Microsoft.UI.Xaml.Media.Imaging.BitmapImage;
#else
using Picture = Avalonia.Media.Imaging.Bitmap;
#endif

namespace MySynologyPhotos.Desktop;

/// <summary>
/// Pictures for the grids. The core keeps the files on disk; this keeps the
/// most recent ones decoded and limits how many load at once. UI thread only.
/// The Linux app compiles this file too.
/// </summary>
public sealed class ThumbnailService(PhotosClient client, Func<long> limitBytes)
{
    private long _bytes;
    private readonly SemaphoreSlim _slots = new(8);
    private readonly Dictionary<string, LinkedListNode<(string Key, Picture Image)>> _cache = [];
    private readonly LinkedList<(string Key, Picture Image)> _order = [];

    public Picture? Cached(Space space, long unitId, string cacheKey) => Find(Key(space, unitId, cacheKey));

    /// <summary>Null when there is no picture or the cell moved on.</summary>
    public Task<Picture?> LoadAsync(Space space, long unitId, string cacheKey, CancellationToken cancel) =>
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

    public Task<Picture?> LoadRecycledAsync(RecycleItem item, CancellationToken cancel) =>
        LoadAsync(item.PictureKey(), () => client.Remote(c => c.RecycleThumbnail(item.recyclePath, "medium")), cancel);

    /// <summary>The account signed out. Pictures still on their way are not kept.</summary>
    public void Clear() { _account++; _cache.Clear(); _order.Clear(); _bytes = 0; }
    private int _account;

    private async Task<Picture?> LoadAsync(string key, Func<Task<byte[]>> fetch, CancellationToken cancel)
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

    public static async Task<Picture> DecodeAsync(byte[] bytes)
    {
#if WINDOWS
        using var stream = new MemoryStream(bytes).AsRandomAccessStream();
        var image = new Picture();
        await image.SetSourceAsync(stream);
        return image;
#else
        return await Task.Run(() => Pictures.Show(bytes));
#endif
    }

    private Picture? Find(string key)
    {
        if (!_cache.TryGetValue(key, out var node)) return null;
        _order.Remove(node);
        _order.AddFirst(node);
        return node.Value.Image;
    }

    private void Keep(string key, Picture image)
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
#if WINDOWS
    private static long Size(Picture image) => 4L * image.PixelWidth * image.PixelHeight;
#else
    private static long Size(Picture image) => 4L * image.PixelSize.Width * image.PixelSize.Height;
#endif

    private static string Key(Space space, long unitId, string cacheKey) => $"{space}/{unitId}/{cacheKey}";
}
