using System.Collections.Concurrent;
using System.Reflection;
using MySynologyPhotos.Auth;
using MySynologyPhotos.Desktop.Demo;

namespace MySynologyPhotos.ScreenTests;

/// <summary>
/// The made up library, where a test can hold back the answer to one page of the
/// photo list. It also writes down which previews and originals were asked for.
/// </summary>
public class SlowCore : DispatchProxy
{
    private IPhotosCore _library = null!;
    private readonly ConcurrentDictionary<uint, ManualResetEventSlim> _held = [];
    /// <summary>The first photo of each page that waits right now.</summary>
    public ConcurrentDictionary<uint, bool> Waiting { get; } = [];
    /// <summary>The unit ids of the photos whose preview or original was asked for.</summary>
    public ConcurrentQueue<long> Loaded { get; } = [];
    /// <summary>What every original is instead of a made up picture.</summary>
    public byte[]? Original { get; set; }

    internal static (IPhotosCore Core, SlowCore Slow) Around(IPhotosCore library)
    {
        var core = Create<IPhotosCore, SlowCore>();
        var slow = (SlowCore)(object)core;
        slow._library = library;
        return (core, slow);
    }

    public void Hold(uint offset) => _held[offset] = new();
    public void Release(uint offset) => _held[offset].Set();

    protected override object? Invoke(MethodInfo? method, object?[]? args)
    {
        if (method!.Name == nameof(IPhotosCore.FetchAssets) && _held.TryGetValue((uint)args![1]!, out var gate))
        {
            Waiting[(uint)args[1]!] = true;
            if (!gate.Wait(TimeSpan.FromSeconds(30))) throw new TimeoutException("The test never released this page.");
        }
        if (method.Name == nameof(IPhotosCore.DownloadOriginal) || (method.Name == nameof(IPhotosCore.Thumbnail) && (ThumbnailSize)args![3]! == ThumbnailSize.Xl))
            Loaded.Enqueue((long)args![1]!);
        if (method.Name == nameof(IPhotosCore.DownloadOriginal) && Original is not null) return OtherAsync((Task<string>)method.Invoke(_library, args)!);
        return method.Invoke(_library, BindingFlags.DoNotWrapExceptions, null, args, null);
    }

    private async Task<string> OtherAsync(Task<string> download)
    {
        var path = await download;
        await File.WriteAllBytesAsync(path, Original!);
        return path;
    }

    internal sealed class Secrets : ISecretStore
    {
        private readonly ConcurrentDictionary<string, byte[]> _items = [];
        public byte[]? Read(string name) => _items.GetValueOrDefault(name);
        public void Write(string name, byte[] value) => _items[name] = value;
        public void Delete(string name) => _items.TryRemove(name, out _);
    }
}
