using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace MySynologyPhotos.Desktop;

/// <summary>Shown when the app cannot start, instead of closing without a word.</summary>
internal sealed partial class StartErrorWindow : Window
{
    public StartErrorWindow(string message)
    {
        Title = "MySynology Photos";
        Content = new TextBlock { Text = $"MySynology Photos could not start.\n\n{message}", Margin = new Thickness(32), TextWrapping = TextWrapping.Wrap };
        AppWindow.Resize(new(700, 320));
    }
}
