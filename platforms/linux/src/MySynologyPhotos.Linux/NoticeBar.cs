using Avalonia;
using Avalonia.Automation;
using Avalonia.Controls;
using Avalonia.Layout;
using Avalonia.Media;

namespace MySynologyPhotos.Desktop;

/// <summary>A message with an icon and at most one button.</summary>
internal sealed class NoticeBar : Border
{
    private readonly ContentControl _icon = new() { VerticalAlignment = VerticalAlignment.Center };
    private readonly TextBlock _text = new() { TextWrapping = TextWrapping.Wrap, VerticalAlignment = VerticalAlignment.Center };
    private readonly Button _action = new() { IsVisible = false, VerticalAlignment = VerticalAlignment.Center };
    private readonly Button _close;
    private Action? _run;

    public NoticeBar(bool canClose = true)
    {
        (CornerRadius, BorderThickness, Padding, IsVisible) = (new CornerRadius(6), new Thickness(1), new Thickness(12, 8), false);
        this.Paint(BackgroundProperty, Ui.Card).Paint(BorderBrushProperty, Ui.Line);
        AutomationProperties.SetLiveSetting(_text, AutomationLiveSetting.Polite);
        _close = Ui.IconButton("close", "Close this message", null, () => IsVisible = false);
        _close.Classes.Add("quiet");
        _close.IsVisible = canClose;
        _action.Click += (_, _) => _run?.Invoke();
        Child = new Grid
        {
            ColumnDefinitions = new ColumnDefinitions("Auto,*,Auto,Auto"), ColumnSpacing = 12,
            Children = { _icon, _text.At(column: 1), _action.At(column: 2), _close.At(column: 3) },
        };
    }

    public string Message => _text.Text ?? "";
    public Severity Severity { get; private set; }
    public bool HasAction => _action.IsVisible;
    public Button Action => _action;

    public void Show(string message, Severity severity, string? action = null, Action? run = null)
    {
        (_text.Text, Severity, _run) = (message, severity, run);
        _icon.Content = Ui.Icon(severity switch { Severity.Success => "check", Severity.Info => "info", _ => "warning" });
        _icon.Foreground = new SolidColorBrush(Color.Parse(severity switch
        { Severity.Success => "#2E9E4F", Severity.Warning => "#C98A00", Severity.Error => "#D9413A", _ => "#3B82D6" }));
        (_action.Content, _action.IsVisible) = (action, action is not null);
        IsVisible = true;
    }
}
