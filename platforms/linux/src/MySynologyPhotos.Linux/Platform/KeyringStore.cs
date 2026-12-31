using System.Buffers.Text;
using System.Runtime.InteropServices;

namespace MySynologyPhotos.Auth;

/// <summary>
/// The keyring of the desktop (GNOME Keyring, KWallet, KeePassXC) through
/// libsecret, in the default collection, so it is kept after a restart.
///
/// When the keyring is locked, the system asks the user for its password, and
/// the call waits for that. So call this away from the UI thread. No call waits
/// longer than <see cref="Limit"/>: then it throws, like every other failure.
/// Only a value that was never saved reads as null.
///
/// After the limit the question stays on the screen and the work goes on when it
/// is answered later. Taking the question back would be nicer, but GNOME Keyring
/// 40 crashes when a program does that, and takes the unlocked keyring with it.
/// </summary>
public sealed unsafe class KeyringStore(string prefix = "MySynologyPhotos") : ISecretStore
{
    /// <summary>Long enough to look up and type a password.</summary>
    internal static TimeSpan Limit { get; set; } = TimeSpan.FromMinutes(2);

    /// <summary>
    /// Is there a keyring service at all? It may still be locked. Asks the
    /// service, waits for a few seconds at most and never shows a question.
    /// </summary>
    public static bool IsAvailable()
    {
        try
        {
            return Call(TimeSpan.FromSeconds(5), () =>
            {
                const int openSession = 2;
                var service = secret_service_get_sync(openSession, 0, out var error);
                Check(error);
                if (service != 0) g_object_unref(service);
                return service != 0;
            });
        }
        // There, but slow or stuck. Going on without it would forget an approved
        // certificate, and a changed one would then look like a new one.
        catch (NoAnswerException) { return true; }
        catch (Exception e) when (e is IOException or DllNotFoundException) { return false; }
    }

    private sealed class NoAnswerException() : IOException("The keyring did not answer in time.");

    public byte[]? Read(string name) => Call(Limit, () =>
    {
        using var which = new Attributes(prefix, name);
        var text = secret_password_lookupv_sync(Schema.Value, which.Table, 0, out var error);
        Check(error);
        if (text == null)
        {
            // Also what a question that the user closed looks like. That must not
            // pass for "never saved": a certificate that was approved would then
            // look like one from a new server.
            if (Exists(which)) throw new IOException("The keyring is locked.");
            return null;
        }
        try
        {
            var base64 = MemoryMarshal.CreateReadOnlySpanFromNullTerminated(text);
            var bytes = new byte[Base64.GetMaxDecodedFromUtf8Length(base64.Length)];
            return Base64.DecodeFromUtf8(base64, bytes, out _, out var length) == System.Buffers.OperationStatus.Done ? bytes[..length] : null;
        }
        finally { secret_password_free(text); }
    });

    public void Write(string name, byte[] value) => Call(Limit, () =>
    {
        using var which = new Attributes(prefix, name);
        // As text, because some keyrings do not keep other bytes. One more for the end of the text.
        var base64 = new byte[Base64.GetMaxEncodedToUtf8Length(value.Length) + 1];
        try
        {
            Base64.EncodeToUtf8(value, base64, out _, out _);
            fixed (byte* text = base64)
            {
                var stored = secret_password_storev_sync(Schema.Value, which.Table, null, "MySynology Photos", text, 0, out var error);
                Check(error);
                if (stored == 0) throw new IOException("The keyring did not keep the value.");
            }
            return true;
        }
        finally { Array.Clear(base64); }
    });

    public void Delete(string name) => Clear(name);

    /// <summary>Removes every entry with this prefix, for when the app is removed.</summary>
    public void DeleteAll() => Clear(null);

    private void Clear(string? name) => Call(Limit, () =>
    {
        using var which = new Attributes(prefix, name);
        secret_password_clearv_sync(Schema.Value, which.Table, 0, out var error);
        Check(error);
        // Its result is the same for "nothing there" and "still locked".
        if (Exists(which)) throw new IOException("The keyring is locked. The value is still there.");
        return true;
    });

    /// <summary>Looks at names only, so it works on a locked keyring and asks nothing.</summary>
    private static bool Exists(Attributes which)
    {
        var list = secret_password_searchv_sync(Schema.Value, which.Table, 0, 0, out var error);
        Check(error);
        if (list == 0) return false;
        g_list_free_full(list, Unref.Value);
        return true;
    }

    /// <summary>On a thread of its own, which is left behind when the keyring does not answer in time.</summary>
    private static T Call<T>(TimeSpan limit, Func<T> call)
    {
        var work = Task.Factory.StartNew(call, CancellationToken.None, TaskCreationOptions.LongRunning, TaskScheduler.Default);
        if (Task.WaitAny([work], limit) < 0) throw new NoAnswerException();
        return work.GetAwaiter().GetResult();
    }

    private static void Check(GError* error)
    {
        if (error == null) return;
        var message = Marshal.PtrToStringUTF8(error->Message);
        g_error_free(error);
        throw new IOException($"The keyring cannot be used: {message}");
    }

    /// <summary>What an entry is found by. An entry matches when it has all of these.</summary>
    private sealed class Attributes : IDisposable
    {
        public readonly IntPtr Table = NewTable();
        public Attributes(string prefix, string? name)
        {
            g_hash_table_insert(Table, g_strdup("app"), g_strdup(prefix));
            if (name is not null) g_hash_table_insert(Table, g_strdup("name"), g_strdup(name));
        }
        public void Dispose() => g_hash_table_unref(Table);
    }

    private const string Secret = "libsecret-1.so.0", GLib = "libglib-2.0.so.0", GObject = "libgobject-2.0.so.0";

    private static IntPtr NewTable()
    {
        var glib = NativeLibrary.Load(GLib);
        IntPtr free = NativeLibrary.GetExport(glib, "g_free");
        return g_hash_table_new_full(NativeLibrary.GetExport(glib, "g_str_hash"), NativeLibrary.GetExport(glib, "g_str_equal"), free, free);
    }

    private static readonly Lazy<IntPtr> Unref = new(() => NativeLibrary.GetExport(NativeLibrary.Load(GObject), "g_object_unref"));

    private static readonly Lazy<IntPtr> Schema = new(() =>
    {
        var types = NewTable();
        // 0 is the type for text.
        g_hash_table_insert(types, g_strdup("app"), 0);
        g_hash_table_insert(types, g_strdup("name"), 0);
        // A keyring that is locked since its start cannot find entries by the name
        // of the schema. With it, everything saved would look like never saved.
        const int dontMatchName = 2;
        var schema = secret_schema_newv("MySynologyPhotos", dontMatchName, types);
        g_hash_table_unref(types);
        return schema;
    });

    [StructLayout(LayoutKind.Sequential)]
    private readonly struct GError { public readonly uint Domain; public readonly int Code; public readonly IntPtr Message; }

    private const UnmanagedType Utf8 = UnmanagedType.LPUTF8Str;

    [DllImport(Secret)] private static extern IntPtr secret_service_get_sync(int flags, IntPtr cancel, out GError* error);
    [DllImport(Secret)] private static extern IntPtr secret_schema_newv([MarshalAs(Utf8)] string name, int flags, IntPtr types);
    [DllImport(Secret)] private static extern int secret_password_storev_sync(IntPtr schema, IntPtr attributes, [MarshalAs(Utf8)] string? collection, [MarshalAs(Utf8)] string label, byte* password, IntPtr cancel, out GError* error);
    [DllImport(Secret)] private static extern byte* secret_password_lookupv_sync(IntPtr schema, IntPtr attributes, IntPtr cancel, out GError* error);
    [DllImport(Secret)] private static extern int secret_password_clearv_sync(IntPtr schema, IntPtr attributes, IntPtr cancel, out GError* error);
    [DllImport(Secret)] private static extern IntPtr secret_password_searchv_sync(IntPtr schema, IntPtr attributes, int flags, IntPtr cancel, out GError* error);
    [DllImport(Secret)] private static extern void secret_password_free(byte* password); // clears the memory first
    [DllImport(GLib)] private static extern IntPtr g_hash_table_new_full(IntPtr hash, IntPtr equal, IntPtr freeKey, IntPtr freeValue);
    [DllImport(GLib)] private static extern int g_hash_table_insert(IntPtr table, IntPtr key, IntPtr value);
    [DllImport(GLib)] private static extern void g_hash_table_unref(IntPtr table);
    [DllImport(GLib)] private static extern IntPtr g_strdup([MarshalAs(Utf8)] string text);
    [DllImport(GLib)] private static extern void g_error_free(GError* error);
    [DllImport(GLib)] private static extern void g_list_free_full(IntPtr list, IntPtr free);
    [DllImport(GObject)] private static extern void g_object_unref(IntPtr item);
}
