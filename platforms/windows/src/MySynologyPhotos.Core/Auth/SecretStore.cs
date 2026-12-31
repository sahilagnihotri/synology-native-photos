using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;

namespace MySynologyPhotos.Auth;

/// <summary>Named secrets. The app uses Windows Credential Manager; tests use memory.</summary>
public interface ISecretStore
{
    byte[]? Read(string name);
    void Write(string name, byte[] value);
    void Delete(string name);
}

/// <summary>
/// Windows Credential Manager, generic credentials of the current user that do
/// not roam to other machines. One entry holds at most 2560 bytes, so a longer
/// value (a certificate) is split over numbered entries.
/// </summary>
public sealed class CredentialManagerStore(string prefix = "MySynologyPhotos") : ISecretStore
{
    private const int ChunkSize = 2560;
    private const uint Generic = 1, PersistLocalMachine = 2;
    private const int NotFound = 1168;

    public byte[]? Read(string name)
    {
        var first = ReadChunk(name, 0);
        if (first is null || first.Length < 4) return null;
        var length = BitConverter.ToInt32(first);
        if (length is < 0 or > 1 << 20) return null;
        var all = new List<byte>(first.Skip(4));
        for (var i = 1; all.Count < length; i++)
        {
            if (ReadChunk(name, i) is not { Length: > 0 } next) return null; // incomplete: treat as missing
            all.AddRange(next);
        }
        return all.Count == length ? [.. all] : null;
    }

    /// <summary>
    /// Writes and reads back. When several programs use Credential Manager at
    /// the same moment, Windows can report success and still show the entry
    /// late or never (measured: about 1 in 10 runs with two programs). The same
    /// happens to a delete, which would leave a session behind after sign out.
    /// </summary>
    public void Write(string name, byte[] value)
    {
        for (var attempt = 0; attempt < 5; attempt++)
        {
            WriteOnce(name, value);
            for (var wait = 0; wait < 10; wait++)
            {
                if (Read(name) is { } kept && kept.AsSpan().SequenceEqual(value)) return;
                Thread.Sleep(20);
            }
        }
        throw new IOException("Windows Credential Manager did not keep the value.");
    }

    private void WriteOnce(string name, byte[] value)
    {
        DeleteOnce(name);
        byte[] all = [.. BitConverter.GetBytes(value.Length), .. value];
        try
        {
            // The first entry holds the length and is written last, so a write
            // that is cut short reads as missing.
            var chunks = all.Chunk(ChunkSize).ToArray();
            for (var i = chunks.Length - 1; i >= 0; i--) WriteChunk(name, i, chunks[i]);
        }
        catch { DeleteOnce(name); throw; }
    }

    public void Delete(string name) => DeleteUntilGone(() =>
        [.. Targets().Where(t => t == Target(name, 0) || t.StartsWith(Target(name, 0) + "#", StringComparison.Ordinal))]);

    /// <summary>Removes every entry of this app, for the uninstaller.</summary>
    public void DeleteAll() => DeleteUntilGone(Targets);

    /// <summary>An entry can show up again after a look that found nothing, so one such look is not enough.</summary>
    private static void DeleteUntilGone(Func<List<string>> find)
    {
        var empty = 0;
        for (var look = 0; look < 50; look++)
        {
            if (look > 0) Thread.Sleep(20);
            var targets = find();
            empty = targets.Count == 0 ? empty + 1 : 0;
            if (empty == 5) return;
            foreach (var target in targets) CredDelete(target, Generic, 0);
        }
        throw new IOException("Windows Credential Manager did not remove the value.");
    }

    private List<string> Targets()
    {
        if (!CredEnumerate($"{prefix}/*", 0, out var count, out var list))
        {
            var error = Marshal.GetLastWin32Error();
            return error == NotFound ? [] : throw new Win32Exception(error);
        }
        try
        {
            return [.. Enumerable.Range(0, (int)count)
                .Select(i => Marshal.PtrToStructure<Credential>(Marshal.ReadIntPtr(list, i * IntPtr.Size)))
                .Where(c => c.Type == Generic).Select(c => c.TargetName)];
        }
        finally { CredFree(list); }
    }

    private void DeleteOnce(string name)
    {
        for (var i = 0; i < 512; i++)
        {
            if (CredDelete(Target(name, i), Generic, 0)) continue;
            // The first entry may be missing after a cut short write.
            if (Marshal.GetLastWin32Error() == NotFound && i > 0) return;
        }
    }

    private string Target(string name, int chunk) => $"{prefix}/{name}" + (chunk == 0 ? "" : $"#{chunk}");

    private byte[]? ReadChunk(string name, int chunk)
    {
        if (!CredRead(Target(name, chunk), Generic, 0, out var pointer))
        {
            // Any other failure must not pass for "never saved": a certificate
            // that was approved would then look like one from a new server.
            var error = Marshal.GetLastWin32Error();
            return error == NotFound ? null : throw new Win32Exception(error);
        }
        try
        {
            var credential = Marshal.PtrToStructure<Credential>(pointer);
            var bytes = new byte[credential.BlobSize];
            if (bytes.Length > 0) Marshal.Copy(credential.Blob, bytes, 0, bytes.Length);
            return bytes;
        }
        finally { CredFree(pointer); }
    }

    private void WriteChunk(string name, int chunk, byte[] bytes)
    {
        var blob = Marshal.AllocHGlobal(bytes.Length);
        try
        {
            Marshal.Copy(bytes, 0, blob, bytes.Length);
            var credential = new Credential
            {
                Type = Generic,
                TargetName = Target(name, chunk),
                BlobSize = (uint)bytes.Length,
                Blob = blob,
                Persist = PersistLocalMachine,
                UserName = "MySynology Photos",
            };
            if (!CredWrite(ref credential, 0)) throw new Win32Exception();
        }
        finally
        {
            Marshal.Copy(new byte[bytes.Length], 0, blob, bytes.Length);
            Marshal.FreeHGlobal(blob);
        }
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct Credential
    {
        public uint Flags, Type;
        public string TargetName;
        public string? Comment;
        public long LastWritten;
        public uint BlobSize;
        public IntPtr Blob;
        public uint Persist, AttributeCount;
        public IntPtr Attributes;
        public string? TargetAlias;
        public string? UserName;
    }

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true, EntryPoint = "CredReadW")]
    private static extern bool CredRead(string target, uint type, uint flags, out IntPtr credential);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true, EntryPoint = "CredWriteW")]
    private static extern bool CredWrite(ref Credential credential, uint flags);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true, EntryPoint = "CredDeleteW")]
    private static extern bool CredDelete(string target, uint type, uint flags);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true, EntryPoint = "CredEnumerateW")]
    private static extern bool CredEnumerate(string filter, uint flags, out uint count, out IntPtr list);
    [DllImport("advapi32.dll")]
    private static extern void CredFree(IntPtr buffer);
}

/// <summary>What the app keeps secret: the session, the trusted device token and the approved certificate.</summary>
public sealed class AccountSecrets(ISecretStore store)
{
    private sealed record StoredSession(string Sid, string? SynoToken, string Username, string? DeviceDid);

    public Session? LoadSession(string host, string username)
    {
        if (store.Read(Account("session", host, username)) is not { } bytes) return null;
        try
        {
            return JsonSerializer.Deserialize<StoredSession>(bytes) is { Sid.Length: > 0 } s
                ? new Session(s.Sid, s.SynoToken, s.Username, s.DeviceDid)
                : null;
        }
        catch (JsonException) { return null; }
    }

    public void SaveSession(string host, Session s) =>
        store.Write(Account("session", host, s.username), JsonSerializer.SerializeToUtf8Bytes(
            new StoredSession(s.sid, s.synoToken, s.username, s.deviceDid)));

    public void ClearSession(string host, string username) => store.Delete(Account("session", host, username));

    public string? LoadDeviceToken(string host, string username) =>
        store.Read(Account("device", host, username)) is { Length: > 0 } b ? Encoding.UTF8.GetString(b) : null;

    public void SaveDeviceToken(string host, string username, string token) =>
        store.Write(Account("device", host, username), Encoding.UTF8.GetBytes(token));

    public void ClearDeviceToken(string host, string username) => store.Delete(Account("device", host, username));

    public byte[]? LoadCertificate(string host) => store.Read($"certificate:{HostKey(host)}");
    public void SaveCertificate(string host, byte[] der) => store.Write($"certificate:{HostKey(host)}", der);

    private static string Account(string kind, string host, string username) =>
        $"{kind}:{username.Trim().ToLowerInvariant()}@{HostKey(host)}";

    private static string HostKey(string host) => host.Trim().TrimEnd('/').ToLowerInvariant();
}
