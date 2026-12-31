using System.Text;
using System.Text.Json;

namespace MySynologyPhotos.Auth;

/// <summary>Named secrets. Windows Credential Manager, or the keyring of a Linux desktop; tests use memory.</summary>
public interface ISecretStore
{
    byte[]? Read(string name);
    void Write(string name, byte[] value);
    void Delete(string name);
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
