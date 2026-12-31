using System.Text.Json;

namespace MySynologyPhotos;

/// <summary>Preferences that are not secret, in one JSON file.</summary>
public sealed class AppSettings
{
    public string Host { get; set; } = "";
    public string Username { get; set; } = "";
    public bool RememberMe { get; set; } = true;
    /// <summary>False from sign out on, so a session that could not be removed from Credential Manager is not used again.</summary>
    public bool SessionActive { get; set; }
    public double ThumbnailSize { get; set; } = 160;
    public string Theme { get; set; } = "Default";
    public int OriginalsLimitMegabytes { get; set; } = 2048;

    private string? _path;

    public static AppSettings Load(string path)
    {
        AppSettings? settings = null;
        try { settings = JsonSerializer.Deserialize<AppSettings>(File.ReadAllText(path)); }
        catch (Exception e) when (e is IOException or JsonException or UnauthorizedAccessException) { }
        settings ??= new AppSettings();
        settings._path = path;
        return settings;
    }

    /// <summary>False when it could not be written. Losing a preference must never stop the app.</summary>
    public bool Save()
    {
        if (_path is null) return true;
        try
        {
            var temp = _path + ".new";
            File.WriteAllText(temp, JsonSerializer.Serialize(this));
            File.Move(temp, _path, overwrite: true);
            return true;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return false; }
    }
}

public sealed record AppPaths(string Database, string Cache, string Settings)
{
    public static AppPaths Under(string root) =>
        new(Path.Combine(root, "db"), Path.Combine(root, "cache"), Path.Combine(root, "settings.json"));

    public static AppPaths Standard() => Under(Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "MySynologyPhotos"));

    /// <summary>Removes what the app made and nothing else, for the uninstaller. The photos are on the NAS.</summary>
    public void Remove()
    {
        foreach (var folder in new[] { Database, Cache }) if (Directory.Exists(folder)) Directory.Delete(folder, recursive: true);
        var root = Path.GetDirectoryName(Settings)!;
        if (!Directory.Exists(root)) return;
        foreach (var file in new[] { Settings, Settings + ".new", Path.Combine(root, "last-error.txt") }) File.Delete(file);
        if (!Directory.EnumerateFileSystemEntries(root).Any()) Directory.Delete(root);
    }

    public void Create()
    {
        Directory.CreateDirectory(Database);
        Directory.CreateDirectory(Cache);
    }
}
