using System.Diagnostics;
using System.Reflection;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using MySynologyPhotos.Library;

namespace MySynologyPhotos.Desktop;

internal sealed partial class SettingsPage : UserControl
{
    public SettingsPage(Services services, MainWindow window)
    {
        var settings = services.Settings;
        TextBlock Head(string text) => new() { Text = text, Style = (Style)Application.Current.Resources["BodyStrongTextBlockStyle"], Margin = new Thickness(0, 16, 0, 0) };
        TextBlock Note(string text) => new()
        { Text = text, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true, Style = (Style)Application.Current.Resources["SecondaryTextStyle"] };

        var signOut = new Button { Content = "Sign out" };
        AutomationProperties.SetAutomationId(signOut, "SignOut");
        signOut.Click += async (_, _) => { signOut.IsEnabled = false; await services.SignIn.SignOutAsync(); };

        var theme = new ComboBox { Header = "Theme", Width = 260, ItemsSource = new[] { "Use the Windows setting", "Light", "Dark" } };
        theme.SelectedIndex = settings.Theme switch { "Light" => 1, "Dark" => 2, _ => 0 };
        theme.SelectionChanged += (_, _) =>
        {
            settings.Theme = theme.SelectedIndex switch { 1 => "Light", 2 => "Dark", _ => "Default" };
            settings.Save();
            window.ApplyTheme();
        };

        NumberBox Megabytes(string header, int minimum, int maximum, int step, int value, Action<int> set)
        {
            var box = new NumberBox
            {
                Header = header, Width = 260, Minimum = minimum, Maximum = maximum, SmallChange = step, Value = value,
                SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Compact, HorizontalAlignment = HorizontalAlignment.Left,
            };
            box.ValueChanged += (_, e) =>
            {
                if (double.IsNaN(e.NewValue)) { box.Value = e.OldValue; return; }
                set((int)e.NewValue);
                settings.Save();
            };
            return box;
        }
        var limit = Megabytes("Space for downloaded originals (MB)", 100, 200_000, 100, settings.OriginalsLimitMegabytes, mb => settings.OriginalsLimitMegabytes = mb);
        var memory = Megabytes("Memory for thumbnails (MB)", 64, 8192, 64, settings.ThumbnailMemoryMegabytes, mb => settings.ThumbnailMemoryMegabytes = mb);

        var usage = Note("Counting...");
        AutomationProperties.SetAutomationId(usage, "Cache.Usage");
        async Task Count()
        {
            var (bytes, files) = await Task.Run(services.Originals.Usage);
            usage.Text = files == 0 ? "No originals are kept on this PC right now."
                : $"Now {AssetInfo.FileSize((ulong)bytes) ?? "0 bytes"} in {(files == 1 ? "1 file" : $"{files:N0} files")}.";
        }
        var clear = new Button { Content = "Clear cache" };
        AutomationProperties.SetAutomationId(clear, "Cache.Clear");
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
            Header = "Synology API versions", HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Left,
            Content = Note("SYNO.API.Auth 3\nSYNO.API.Info 1\nSYNO.Foto.Browse.Item 1, 2, 4, 7\nSYNO.Foto.Thumbnail 2\nSYNO.Foto.Download 2\nSYNO.Foto.Search.Search 1\nSYNO.Foto.Search.Filter 1"),
        };

        var version = Assembly.GetExecutingAssembly().GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion ?? "unknown";
        var parts = version.Split('+');
        var commit = parts.Length > 1 ? parts[1][..Math.Min(7, parts[1].Length)] : "unknown";

        // Only a Release build has the texts: scripts/windows/licenses.ps1.
        var notices = Path.Combine(AppContext.BaseDirectory, "licenses", "ThirdPartyNotices.txt");
        var licenses = new HyperlinkButton { Content = "Licenses of the libraries", Visibility = File.Exists(notices) ? Visibility.Visible : Visibility.Collapsed };
        AutomationProperties.SetAutomationId(licenses, "Licenses");
        licenses.Click += (_, _) =>
        {
            try { Process.Start(new ProcessStartInfo(notices) { UseShellExecute = true })?.Dispose(); }
            catch (Exception e) when (e is System.ComponentModel.Win32Exception or FileNotFoundException) { licenses.Content = notices; }
        };

        Content = new ScrollViewer
        {
            Content = new StackPanel
            {
                Margin = new Thickness(24, 14, 24, 24), Spacing = 10, MaxWidth = 640, HorizontalAlignment = HorizontalAlignment.Left,
                Children =
                {
                    new TextBlock { Text = "Settings", Style = (Style)Application.Current.Resources["SubtitleTextBlockStyle"] },
                    Head("Account"), Note($"{settings.Username} on {settings.Host}"), signOut,
                    Note("After signing out your NAS still trusts this PC: with your password alone, without a two-factor code, you can sign in again. To end that, remove this PC from the trusted devices of your account in DSM, or sign in once without \"Keep me signed in on this PC\"."),
                    Head("Appearance"), theme,
                    Head("Storage"), limit, Note("Originals you open are kept on this PC up to this size. The ones not used for the longest time go first. Copies for other programs come on top and go at the next start. Signing out removes them all."), usage, clear, memory,
                    Head("About"), Note($"MySynology Photos {parts[0]} ({commit})\nAuthor: Sahil Agnihotri\nCopyright \u00a9 2026 Sahil Agnihotri, MIT License\nCore {PhotoscoreMethods.CoreVersion()}\nMap: Natural Earth, public domain"), licenses, versions,
                },
            },
        };
    }
}
