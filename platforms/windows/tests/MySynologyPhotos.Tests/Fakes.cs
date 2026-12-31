using System.Collections.Concurrent;
using System.Reflection;
using MySynologyPhotos.Auth;

namespace MySynologyPhotos.Tests;

/// <summary>
/// A core that does only what a test sets up, and fails on any other call, so
/// no test can reach a NAS.
/// </summary>
public class FakeCore : DispatchProxy
{
    private readonly Dictionary<string, Func<object?[], object?>> _handlers = [];
    public ConcurrentQueue<(string Name, object?[] Args)> Calls { get; } = [];

    public static (IPhotosCore Core, FakeCore Fake) Create()
    {
        var core = Create<IPhotosCore, FakeCore>();
        return (core, (FakeCore)(object)core);
    }

    /// <summary>Sets the answer. For an async method give the result itself; it is wrapped in a task.</summary>
    public FakeCore On(string method, Func<object?[], object?> answer)
    {
        Assert.NotNull(typeof(IPhotosCore).GetMethod(method));
        _handlers[method] = answer;
        return this;
    }

    public int Count(string method) => Calls.Count(c => c.Name == method);

    protected override object? Invoke(MethodInfo? method, object?[]? args)
    {
        Calls.Enqueue((method!.Name, args!));
        if (!_handlers.TryGetValue(method.Name, out var handler)) throw new NotSupportedException($"{method.Name} is not set up");
        var result = handler(args!);
        var type = method.ReturnType;
        if (type == typeof(void) || type.IsInstanceOfType(result)) return result;
        if (type == typeof(Task)) return Task.CompletedTask;
        return typeof(Task).GetMethod(nameof(Task.FromResult))!.MakeGenericMethod(type.GenericTypeArguments).Invoke(null, [result]);
    }
}

public sealed class MemorySecrets : ISecretStore
{
    public Dictionary<string, byte[]> Items { get; } = [];
    public bool FailRead { get; set; }
    public bool FailWrite { get; set; }
    public bool FailDelete { get; set; }
    /// <summary>Closed while the system asks for the password of a locked store.</summary>
    public ManualResetEventSlim Open { get; } = new(true);
    public byte[]? Read(string name) { Wait(FailRead); return Items.GetValueOrDefault(name); }
    public void Write(string name, byte[] value) { Wait(FailWrite); Items[name] = value; }
    public void Delete(string name) { Wait(FailDelete); Items.Remove(name); }
    private void Wait(bool fail) { if (!Open.Wait(TimeSpan.FromSeconds(20)) || fail) throw new IOException(); }
}

public static class Make
{
    public static Asset Asset(long id, string? name = null, ulong? size = 100, MediaKind kind = MediaKind.Photo,
        double? latitude = null, double? longitude = null, string duration = "") => new(
        id, id + 1000, $"key{id}", name ?? $"IMG_{id}.jpg", kind, 1_700_000_000, null, 4000, 3000, size, Space.Personal,
        null, 0, "", "", "", "", "", "", "", duration, "", "", "", latitude, longitude);

    public static RecycleItem Recycled(string name, ulong size = 100, string folder = "a") =>
        new($"/home/#recycle/Photos/{folder}/{name}", name, 1_700_000_000, size, MediaKind.Photo);

    public static PhotosClient Client(IPhotosCore core) => new(core) { BusyDelay = TimeSpan.FromMilliseconds(1) };
}
