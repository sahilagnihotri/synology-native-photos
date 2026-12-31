using System.Reflection;
using Avalonia;
using Avalonia.Controls;
using Avalonia.Input;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia.Platform.Storage;
using MySynologyPhotos.Library;

namespace MySynologyPhotos.Desktop;

internal sealed class SettingsPage : UserControl
{
    /// <summary>Only the package has the texts: scripts/linux/licenses.sh.</summary>
    private static readonly string Notices = System.IO.Path.Combine(AppContext.BaseDirectory, "licenses", "ThirdPartyNotices.txt");

    public SettingsPage(Services services, MainWindow window)
    {
        var settings = services.Settings;
        static TextBlock Head(string text) { var head = Ui.Strong(text); head.Margin = new Thickness(0, 16, 0, 0); return head; }
        static SelectableTextBlock Note(string text) => new SelectableTextBlock { Text = text, TextWrapping = TextWrapping.Wrap }.Paint(TextBlock.ForegroundProperty, Ui.Text2);

        var signOut = Ui.Button("Sign out", "SignOut", () => { });
        signOut.Click += async (_, _) => { signOut.IsEnabled = false; await services.SignIn.SignOutAsync(); };

        var theme = new ComboBox
        {
            Width = 260, ItemsSource = new[] { "Use the system setting", "Light", "Dark" },
            SelectedIndex = settings.Theme switch { "Light" => 1, "Dark" => 2, _ => 0 },
        }.Id("Theme");
        theme.SelectionChanged += (_, _) =>
        {
            settings.Theme = theme.SelectedIndex switch { 1 => "Light", 2 => "Dark", _ => "Default" };
            settings.Save();
            window.ApplyTheme();
        };

        StackPanel Megabytes(string id, string label, int minimum, int maximum, int step, int value, Action<int> set)
        {
            var box = new NumericUpDown
            {
                Width = 260, Minimum = minimum, Maximum = maximum, Increment = step, Value = value, FormatString = "0", ClipValueToMinMax = true,
                HorizontalAlignment = HorizontalAlignment.Left,
            }.Id(id);
            // Not while typing: on the way to 5000 the limit would be 100 for a moment.
            void Keep()
            {
                box.Value ??= value;
                if (box.Value == value) return;
                set(value = (int)box.Value);
                settings.Save();
            }
            box.LostFocus += (_, _) => Keep();
            box.Spinned += (_, _) => Keep();
            box.KeyDown += (_, e) => { if (e.Key == Key.Enter) Keep(); };
            box.DetachedFromVisualTree += (_, _) => Keep();
            return Ui.Field(label, box);
        }
        var limit = Megabytes("Cache.Limit", "Space for downloaded originals (MB)", 100, 200_000, 100, settings.OriginalsLimitMegabytes, mb => settings.OriginalsLimitMegabytes = mb);
        var memory = Megabytes("Memory.Limit", "Memory for thumbnails (MB)", 64, 8192, 64, settings.ThumbnailMemoryMegabytes, mb => settings.ThumbnailMemoryMegabytes = mb);

        var usage = Note("Counting...").Id("Cache.Usage");
        async Task Count()
        {
            var (bytes, files) = await Task.Run(services.Originals.Usage);
            usage.Text = files == 0 ? "No originals are kept on this PC right now."
                : $"Now {AssetInfo.FileSize((ulong)bytes) ?? "0 bytes"} in {(files == 1 ? "1 file" : $"{files:N0} files")}.";
        }
        var clear = Ui.Button("Clear cache", "Cache.Clear", () => { });
        clear.Click += async (_, _) =>
        {
            clear.IsEnabled = false;
            var gone = await Task.Run(services.Originals.Clear);
            await Count();
            if (!gone) usage.Text += " Some are in use and stayed.";
            clear.IsEnabled = true;
        };
        _ = Count();

        // The versions the core asks for: documentation/synology-api-versions.md is the source of this list.
        var versions = new Expander
        {
            Header = "Synology API versions", HorizontalAlignment = HorizontalAlignment.Stretch,
            Content = Note("SYNO.API.Auth 3\nSYNO.API.Info 1\nSYNO.Foto.Browse.Item 1, 2, 4, 7\nSYNO.Foto.Thumbnail 2\nSYNO.Foto.Download 2\nSYNO.Foto.Search.Search 1\nSYNO.Foto.Search.Filter 1"),
        };

        var version = Assembly.GetExecutingAssembly().GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion ?? "unknown";
        var parts = version.Split('+');
        var commit = parts.Length > 1 ? parts[1][..Math.Min(7, parts[1].Length)] : "unknown";

        var licenses = Ui.Button("Licenses of the libraries", "Licenses", () => { });
        licenses.IsVisible = File.Exists(Notices);
        licenses.Click += async (_, _) =>
        {
            var opened = false;
            try { opened = await PrivateFiles.Outside(() => window.Launcher.LaunchFileInfoAsync(new FileInfo(Notices))); }
            catch (Exception) { } // the path is shown instead
            if (!opened) licenses.Content = Notices;
        };

        var column = Ui.Column(10, Ui.Title("Settings").Id("Title"),
            Head("Account"), Note($"{settings.Username} on {settings.Host}"), signOut,
            Note("After signing out your NAS still trusts this PC: with your password alone, without a two-factor code, you can sign in again. To end that, remove this PC from the trusted devices of your account in DSM, or sign in once without \"Keep me signed in on this PC\"."),
            Head("Appearance"), Ui.Field("Theme", theme),
            Head("Storage"), limit, Note("Originals you open are kept on this PC up to this size. The ones not used for the longest time go first. Copies for other programs come on top and go at the next start. Signing out removes them all."), usage, clear, memory,
            Head("About"), Note($"MySynology Photos {parts[0]} ({commit})\nAuthor: Sahil Agnihotri\nCopyright \u00a9 2026 Sahil Agnihotri, MIT License\nCore {PhotoscoreMethods.CoreVersion()}\nMap: Natural Earth, public domain"), licenses, versions);
        (column.Margin, column.MaxWidth, column.HorizontalAlignment) = (new Thickness(24, 14, 24, 24), 640, HorizontalAlignment.Left);
        Content = new ScrollViewer { Content = column };
    }
}
