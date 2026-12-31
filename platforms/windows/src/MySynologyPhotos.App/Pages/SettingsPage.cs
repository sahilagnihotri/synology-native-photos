using System.Reflection;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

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

        var limit = new NumberBox
        {
            Header = "Space for downloaded originals (MB)", Width = 260, Minimum = 100, Maximum = 200_000, SmallChange = 100,
            Value = settings.OriginalsLimitMegabytes, SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Compact,
            HorizontalAlignment = HorizontalAlignment.Left,
        };
        limit.ValueChanged += (_, e) =>
        {
            if (double.IsNaN(e.NewValue)) { limit.Value = settings.OriginalsLimitMegabytes; return; }
            settings.OriginalsLimitMegabytes = (int)e.NewValue;
            settings.Save();
        };

        var version = Assembly.GetExecutingAssembly().GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion ?? "unknown";
        var parts = version.Split('+');
        var commit = parts.Length > 1 ? parts[1][..Math.Min(7, parts[1].Length)] : "unknown";

        Content = new ScrollViewer
        {
            Content = new StackPanel
            {
                Margin = new Thickness(24, 14, 24, 24), Spacing = 10, MaxWidth = 640, HorizontalAlignment = HorizontalAlignment.Left,
                Children =
                {
                    new TextBlock { Text = "Settings", Style = (Style)Application.Current.Resources["SubtitleTextBlockStyle"] },
                    Head("Account"), Note($"{settings.Username} on {settings.Host}"), signOut,
                    Head("Appearance"), theme,
                    Head("Storage"), limit, Note("Originals you open are kept on this PC up to this size. The ones not used for the longest time go first. Signing out removes them all."),
                    Head("About"), Note($"MySynology Photos {parts[0]} ({commit})\nCore {PhotoscoreMethods.CoreVersion()}\nMap: Natural Earth, public domain"),
                },
            },
        };
    }
}
