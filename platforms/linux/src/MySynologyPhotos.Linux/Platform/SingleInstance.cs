using System.Net.Sockets;
using System.Runtime.InteropServices;

namespace MySynologyPhotos.Desktop;

/// <summary>
/// One running app per user: two would write to the same index, cache and
/// secrets. A locked file tells who is first; the system removes the lock when
/// the process ends, also after a crash. A second start connects to a socket next
/// to it, which brings the first window to the front. Both are in a folder that
/// only this user can enter.
/// </summary>
public sealed class SingleInstance : IDisposable
{
    private const string FolderName = "mysynologyphotos";
    private const int WouldBlock = 11; // EAGAIN: the file is locked
    private readonly FileStream _lock;
    private readonly Socket? _listener;

    private SingleInstance(FileStream held, string socket, Action bringToFront)
    {
        _lock = held;
        var listener = new Socket(AddressFamily.Unix, SocketType.Stream, ProtocolType.Unspecified);
        try
        {
            File.Delete(socket); // left by a crash
            listener.Bind(new UnixDomainSocketEndPoint(socket));
            listener.Listen(16);
        }
        catch (Exception e) when (e is SocketException or ArgumentException or IOException)
        {
            // For example a path that is too long for a socket. The lock still
            // holds; only a second start cannot bring this one to the front.
            listener.Dispose();
            return;
        }
        _listener = listener;
        _ = Task.Run(() => AcceptAsync(listener, bringToFront));
    }

    /// <summary>
    /// Null when another instance of this user runs. That one has been told to
    /// come to the front: bringToFront is called there, on any thread.
    /// </summary>
    public static SingleInstance? Claim(string name, Action bringToFront)
    {
        var path = PathOf(name);
        // The other one may be starting or closing just now, or be only a look by IsRunning.
        for (var attempt = 0; attempt < 30; attempt++)
        {
            if (attempt > 0) Thread.Sleep(100);
            if (Lock(path + ".lock", FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None) is { } held)
            {
                try { return new SingleInstance(held, path + ".socket", bringToFront); }
                catch { held.Dispose(); throw; }
            }
            if (Tell(path + ".socket")) return null;
        }
        return null; // it runs, but does not answer
    }

    public static bool IsRunning(string name)
    {
        try
        {
            using var free = Lock(PathOf(name) + ".lock", FileMode.Open, FileAccess.Read, FileShare.Read);
            return free is null;
        }
        catch (FileNotFoundException) { return false; }
    }

    public void Dispose()
    {
        _listener?.Dispose(); // removes the socket too, while the lock is still held
        _lock.Dispose();
    }

    /// <summary>.NET locks the file with flock. Null when another holds it.</summary>
    private static FileStream? Lock(string path, FileMode mode, FileAccess access, FileShare share)
    {
        try { return new FileStream(path, mode, access, share); }
        catch (IOException e) when (e.HResult == WouldBlock) { return null; }
    }

    private static bool Tell(string socket)
    {
        using var client = new Socket(AddressFamily.Unix, SocketType.Stream, ProtocolType.Unspecified);
        using var limit = new CancellationTokenSource(TimeSpan.FromSeconds(1));
        try
        {
            client.ConnectAsync(new UnixDomainSocketEndPoint(socket), limit.Token).AsTask().GetAwaiter().GetResult();
            return true;
        }
        catch (Exception e) when (e is SocketException or ArgumentException or OperationCanceledException) { return false; }
    }

    private static async Task AcceptAsync(Socket listener, Action bringToFront)
    {
        while (true)
        {
            try { (await listener.AcceptAsync()).Dispose(); }
            catch (ObjectDisposedException) { return; }
            catch (SocketException e) when (e.SocketErrorCode == SocketError.OperationAborted) { return; }
            catch (SocketException) { await Task.Delay(100); continue; }
            try { bringToFront(); } catch (Exception) { } // the next start may ask again
        }
    }

    private static string PathOf(string name)
    {
        if (name.Length == 0 || !name.All(c => char.IsAsciiLetterOrDigit(c) || c is '-' or '_'))
            throw new ArgumentException("Only letters, digits, - and _.", nameof(name));
        return Path.Combine(Folder(Environment.GetEnvironmentVariable("XDG_RUNTIME_DIR"),
            Environment.GetFolderPath(Environment.SpecialFolder.UserProfile)), name);
    }

    /// <summary>In the folder of the login session, or else in the home folder.</summary>
    internal static string Folder(string? runtime, string home)
    {
        if (Path.IsPathFullyQualified(runtime ?? "") && MakePrivate(Path.Combine(runtime!, FolderName)) is { } folder) return folder;
        var cache = Path.Combine(home, ".cache");
        Directory.CreateDirectory(cache);
        return MakePrivate(Path.Combine(cache, FolderName)) ?? throw new IOException($"{Path.Combine(cache, FolderName)} belongs to another user.");
    }

    /// <summary>Null when it cannot be made, is a link, or belongs to someone else.</summary>
    private static string? MakePrivate(string folder)
    {
        const UnixFileMode mine = UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute;
        try
        {
            if (!Directory.Exists(folder)) Directory.CreateDirectory(folder, mine);
            if (!IsMine(folder)) return null;
            File.SetUnixFileMode(folder, mine);
            return folder;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return null; }
    }

    /// <summary>A real folder, not a link to one, and owned by this user.</summary>
    internal static unsafe bool IsMine(string folder)
    {
        const int here = -100, noFollow = 0x100, basic = 0x7FF, folderType = 0x4000, typeMask = 0xF000;
        var info = stackalloc byte[256]; // struct statx, the same on every processor
        return statx(here, folder, noFollow, basic, info) == 0
            && *(uint*)(info + 20) == geteuid() && (*(ushort*)(info + 28) & typeMask) == folderType;
    }

    [DllImport("libc")]
    private static extern unsafe int statx(int folder, [MarshalAs(UnmanagedType.LPUTF8Str)] string path, int flags, uint mask, byte* result);
    [DllImport("libc")]
    private static extern uint geteuid();
}
