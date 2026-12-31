using Avalonia;
using Avalonia.Automation;
using Avalonia.Controls;
using Avalonia.Controls.Documents;
using Avalonia.Controls.Shapes;
using Avalonia.Input;
using Avalonia.Layout;
using Avalonia.Markup.Xaml.MarkupExtensions;
using Avalonia.Media;
using Avalonia.Styling;

namespace MySynologyPhotos.Desktop;

public enum Severity { Info, Success, Warning, Error }

/// <summary>Short ways to make the controls that all pages use.</summary>
internal static class Ui
{
    // Colours that FluentTheme does not name. Everything else comes from the theme.
    public const string Text2 = "Msp.Text2", Text3 = "Msp.Text3", Page = "Msp.Page", Pane = "Msp.Pane", Card = "Msp.Card", Line = "Msp.Line",
        Empty = "Msp.Empty", Focus = "Msp.Focus", Accent = "SystemControlHighlightAccentBrush";

    public static void AddColours(IResourceDictionary to)
    {
        static ResourceDictionary Set(params (string Key, string Colour)[] all)
        {
            var set = new ResourceDictionary();
            foreach (var (key, colour) in all) set[key] = new SolidColorBrush(Color.Parse(colour));
            return set;
        }
        to.ThemeDictionaries[ThemeVariant.Light] = Set((Text2, "#5C5C5C"), (Text3, "#8A8A8A"), (Page, "#F9F9F9"), (Pane, "#F0F0F1"), (Card, "#FFFFFF"),
            (Line, "#DADADA"), (Empty, "#E6E6E8"), (Focus, "#1A1A1A"));
        to.ThemeDictionaries[ThemeVariant.Dark] = Set((Text2, "#C8C8C8"), (Text3, "#8F8F8F"), (Page, "#202020"), (Pane, "#1A1A1B"), (Card, "#2C2C2C"),
            (Line, "#434343"), (Empty, "#333335"), (Focus, "#FFFFFF"));
    }

    /// <summary>A colour that follows the theme.</summary>
    public static T Paint<T>(this T control, AvaloniaProperty property, string key) where T : Control
    {
        control[!property] = new DynamicResourceExtension(key);
        return control;
    }

    /// <summary>The id for tests, and the name for screen readers when the text does not say it.</summary>
    public static T Id<T>(this T control, string? id, string? name = null) where T : Control
    {
        if (id is not null) AutomationProperties.SetAutomationId(control, id);
        if (name is not null) AutomationProperties.SetName(control, name);
        return control;
    }

    public static T At<T>(this T control, int row = 0, int column = 0) where T : Control
    {
        Grid.SetRow(control, row);
        Grid.SetColumn(control, column);
        return control;
    }

    public static T Tip<T>(this T control, string tip) where T : Control { ToolTip.SetTip(control, tip); return control; }

    public static TextBlock Title(string text = "")
    {
        var title = new TextBlock { Text = text, FontSize = 20, FontWeight = FontWeight.SemiBold, TextTrimming = TextTrimming.CharacterEllipsis };
        AutomationProperties.SetHeadingLevel(title, 1);
        return title;
    }
    public static TextBlock Strong(string text = "") => new() { Text = text, FontWeight = FontWeight.SemiBold };
    public static TextBlock Caption(string text = "") => new TextBlock { Text = text, FontSize = 12 }.Paint(TextBlock.ForegroundProperty, Text2);
    public static TextBlock Secondary(string text = "") => new TextBlock { Text = text, TextWrapping = TextWrapping.Wrap }.Paint(TextBlock.ForegroundProperty, Text2);

    public static Button Button(string text, string? id, Action run, bool accent = false)
    {
        var button = new Button { Content = text }.Id(id);
        if (accent) button.Classes.Add("accent");
        button.Click += (_, _) => run();
        return button;
    }

    public static Button IconButton(string icon, string name, string? id, Action run)
    {
        var button = new Button { Content = Icon(icon, 16), Padding = new Thickness(8) }.Id(id, name).Tip(name);
        button.Click += (_, _) => run();
        return button;
    }

    public static StackPanel Column(double spacing, params Control[] children) => Stack(Orientation.Vertical, spacing, children);
    public static StackPanel Row(double spacing, params Control[] children) => Stack(Orientation.Horizontal, spacing, children);
    private static StackPanel Stack(Orientation orientation, double spacing, Control[] children)
    {
        var panel = new StackPanel { Orientation = orientation, Spacing = spacing };
        panel.Children.AddRange(children);
        return panel;
    }

    /// <summary>A control with its label above it.</summary>
    public static StackPanel Field(string label, Control control)
    {
        var text = new TextBlock { Text = label };
        AutomationProperties.SetLabeledBy(control, text);
        AutomationProperties.SetName(control, label);
        return Column(4, text, control);
    }

    /// <summary>The menu at the pointer, or at a control when it was asked for with the keyboard.</summary>
    public static void ShowMenu(Control at, bool atPointer, IEnumerable<(string Text, Action? Run)> items)
    {
        var menu = new MenuFlyout();
        foreach (var (text, run) in items)
        {
            if (run is null) { menu.Items.Add(new Separator()); continue; }
            var item = new MenuItem { Header = text }.Id($"Menu.{text}");
            item.Click += (_, _) => run();
            menu.Items.Add(item);
        }
        if (menu.Items.Count > 0) menu.ShowAt(at, atPointer);
    }

    // Keys

    public static bool Has(this KeyEventArgs e, KeyModifiers modifier) => e.KeyModifiers.HasFlag(modifier);
    public static bool IsPlus(this KeyEventArgs e) => e.Key is Key.Add or Key.OemPlus;
    public static bool IsMinus(this KeyEventArgs e) => e.Key is Key.Subtract or Key.OemMinus;

    /// <summary>True while a key repeats because it is held down. The window keeps this up to date.</summary>
    public static bool IsHeld { get; set; }

    // Icons, drawn as lines on 24 x 24

    public static Control Icon(string name, double size = 18)
    {
        var path = new Avalonia.Controls.Shapes.Path
        {
            Data = Geometry.Parse(Icons[name]), Width = 24, Height = 24, StrokeThickness = size > 30 ? 1 : 1.7,
            StrokeLineCap = PenLineCap.Round, StrokeJoin = PenLineJoin.Round,
        };
        path[!Shape.StrokeProperty] = path[!TextElement.ForegroundProperty];
        return new Viewbox { Width = size, Height = size, Child = path };
    }

    private static readonly Dictionary<string, string> Icons = new()
    {
        ["photo"] = "M3,5 H21 V19 H3 Z M3,16 L9,11 L13,15 L16,12.5 L21,17 M15.5,9.5 A1,1 0 1 0 15.5,7.5 A1,1 0 1 0 15.5,9.5",
        ["shared"] = "M9,11 A3,3 0 1 0 9,5 A3,3 0 1 0 9,11 M3,19 C3,15 6,13.5 9,13.5 C12,13.5 15,15 15,19 M15,5.2 A3,3 0 0 1 15,10.8 M17,13.8 C19.5,14.5 21,16.3 21,19",
        ["person"] = "M12,11 A3.5,3.5 0 1 0 12,4 A3.5,3.5 0 1 0 12,11 M5,20 C5,16 8,14 12,14 C16,14 19,16 19,20",
        ["map"] = "M3,6 L9,4 L15,6 L21,4 V18 L15,20 L9,18 L3,20 Z M9,4 V18 M15,6 V20",
        ["pin"] = "M12,21 C8,16 6,13 6,10 A6,6 0 0 1 18,10 C18,13 16,16 12,21 Z M12,12 A2,2 0 1 0 12,8 A2,2 0 1 0 12,12",
        ["album"] = "M4,8 H20 V20 H4 Z M6,5 H18 M8,2.5 H16",
        ["tag"] = "M3,12 V4 H11 L20,13 L12,21 Z M7.5,8.5 A1,1 0 1 0 7.5,6.5 A1,1 0 1 0 7.5,8.5",
        ["subject"] = "M4,4 H10 V10 H4 Z M17,10 A3,3 0 1 0 17,4 A3,3 0 1 0 17,10 M7,14 L11,20 H3 Z M14,14 H20 V20 H14 Z",
        ["heart"] = "M12,20 C5,15 3,12 3,8.5 A4.5,4.5 0 0 1 12,7 A4.5,4.5 0 0 1 21,8.5 C21,12 19,15 12,20 Z",
        ["trash"] = "M4,6 H20 M9,6 V3.5 H15 V6 M6,6 L7,20.5 H17 L18,6 M10,10 V16.5 M14,10 V16.5",
        ["settings"] = "M4,6 H20 M4,12 H20 M4,18 H20 M9,4 V8 M15,10 V14 M7,16 V20",
        ["back"] = "M15,5 L8,12 L15,19",
        ["next"] = "M9,5 L16,12 L9,19",
        ["sync"] = "M20,12 A8,8 0 1 1 17.5,6.2 M18,2.5 V6.7 H13.8",
        ["play"] = "M8,5 L19,12 L8,19 Z",
        ["pause"] = "M8,5 V19 M16,5 V19",
        ["sound"] = "M4,9.5 V14.5 H8 L13,19 V5 L8,9.5 Z M16.5,9 C18,10.5 18,13.5 16.5,15",
        ["mute"] = "M4,9.5 V14.5 H8 L13,19 V5 L8,9.5 Z M16,9.5 L21,14.5 M21,9.5 L16,14.5",
        ["menu"] = "M4,6 H20 M4,12 H20 M4,18 H20",
        ["more"] = "M4,12 A1,1 0 1 0 6,12 A1,1 0 1 0 4,12 M11,12 A1,1 0 1 0 13,12 A1,1 0 1 0 11,12 M18,12 A1,1 0 1 0 20,12 A1,1 0 1 0 18,12",
        ["check"] = "M5,12.5 L10,17.5 L19,7",
        ["close"] = "M6,6 L18,18 M18,6 L6,18",
        ["info"] = "M12,21 A9,9 0 1 0 12,3 A9,9 0 1 0 12,21 M12,11 V16.5 M12,7.5 V7.6",
        ["warning"] = "M12,3.5 L21.5,20 H2.5 Z M12,10 V14.5 M12,17 V17.1",
    };
}
