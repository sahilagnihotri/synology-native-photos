using System.Runtime.InteropServices;
using MySynologyPhotos.Library;

[assembly: System.Runtime.Versioning.SupportedOSPlatform("linux")]

namespace MySynologyPhotos.Desktop;

public static class PrivateFiles
{
    /// <summary>
    /// From here on every file and folder that this process makes, also in the
    /// core and in SQLite, is for the user only. Call it before anything is written.
    /// </summary>
    public static void Protect() => _before = umask(Private);

    private const uint Private = 0b000_111_111;
    /// <summary>What the user has set for new files, the usual value until <see cref="Protect"/> asks.</summary>
    private static uint _before = 0b000_010_010;

    /// <summary>
    /// Copies a photo to where the user wants it. A new file gets the rights that
    /// files of the user normally have, and one that is replaced keeps its own.
    /// </summary>
    /// <param name="replace">The user was asked about replacing. Else the copy gets another name when this one is taken.</param>
    /// <returns>Where the copy is.</returns>
    public static string CopyOut(string source, string target, bool replace)
    {
        UnixFileMode? mode = replace && File.Exists(target) ? File.GetUnixFileMode(target) : null;
        var copy = SafeCopy.To(source, target, replace);
        Share(copy, mode);
        return copy;
    }

    public static void Share(string file, UnixFileMode? mode = null)
    {
        try { File.SetUnixFileMode(file, mode ?? (UnixFileMode)(0b110_110_110 & ~_before)); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { } // a disk without such rights
    }

    /// <summary>Starts another program, which makes its files as the user is used to.</summary>
    public static T Outside<T>(Func<T> start)
    {
        umask(_before);
        try { return start(); }
        finally { umask(Private); }
    }

    [DllImport("libc")]
    private static extern uint umask(uint mask);
}
