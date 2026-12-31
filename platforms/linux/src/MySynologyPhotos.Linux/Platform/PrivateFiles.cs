using System.Runtime.InteropServices;

[assembly: System.Runtime.Versioning.SupportedOSPlatform("linux")]

namespace MySynologyPhotos.Desktop;

public static class PrivateFiles
{
    /// <summary>
    /// From here on every file and folder that this process makes, also in the
    /// core and in SQLite, is for the user only. Call it before anything is written.
    /// </summary>
    public static void Protect() => umask(Convert.ToUInt32("077", 8));

    [DllImport("libc")]
    private static extern uint umask(uint mask);
}
