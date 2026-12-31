using Avalonia;
using Avalonia.Controls;
using Avalonia.Input;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia.Media.Imaging;
using Avalonia.Threading;
using MySynologyPhotos.Auth;

namespace MySynologyPhotos.Desktop;

internal sealed class SignInPage : UserControl
{
    private readonly SignInModel _model;
    private readonly TextBox _host = new TextBox { PlaceholderText = "https://192.168.1.10:5001" }.Id("Host"), _username = new TextBox().Id("Username"),
        _password = new TextBox { PasswordChar = '\u2022' }.Id("Password"), _otp = new TextBox { MaxLength = 10 }.Id("Otp");
    private readonly CheckBox _remember = new CheckBox { Content = "Keep me signed in on this PC" }.Id("Remember");
    private readonly Button _submit;
    private readonly NoticeBar _notice = new NoticeBar(canClose: false).Id("SignInMessage");
    private readonly StackPanel _form, _certificate, _otpField;
    private readonly TextBlock _question = new() { TextWrapping = TextWrapping.Wrap }, _subject = Ui.Secondary();
    private readonly SelectableTextBlock _fingerprint = new SelectableTextBlock { FontFamily = new FontFamily("monospace"), FontSize = 12 }.Id("Fingerprint");
    private readonly ProgressBar _busy = new() { IsIndeterminate = true };

    public SignInPage(SignInModel model)
    {
        _model = model;
        this.Paint(BackgroundProperty, Ui.Page);
        _submit = Ui.Button("Sign in", "SignIn", Submit, accent: true);
        (_submit.HorizontalAlignment, _submit.HorizontalContentAlignment) = (HorizontalAlignment.Stretch, HorizontalAlignment.Center);
        _otpField = Ui.Field("Two-factor code", _otp);
        _form = Ui.Column(14, Ui.Field("NAS address", _host), Ui.Field("Username", _username), Ui.Field("Password", _password), _otpField, _remember, _submit);
        if (!App.RemembersSignIn)
        {
            (_remember.IsEnabled, model.RememberMe) = (false, false);
            _form.Children.Insert(5, Ui.Secondary("This desktop has no keyring, so the app cannot keep your sign in safe. You sign in each time you start it."));
        }
        var choice = Ui.Row(8, Ui.Button("Cancel", "RejectCertificate", model.RejectCertificate), Ui.Button("Trust and sign in", "ApproveCertificate", async () => await model.ApproveCertificateAsync()));
        choice.HorizontalAlignment = HorizontalAlignment.Right;
        _certificate = Ui.Column(12, _question, Ui.Strong("SHA-256 fingerprint"), _fingerprint, _subject,
            Ui.Secondary("Compare it with the certificate in DSM: Control Panel, Security, Certificate. Your password has not been sent."), choice);

        var title = Ui.Title("MySynology Photos");
        var hint = Ui.Secondary("Sign in to your NAS");
        title.HorizontalAlignment = hint.HorizontalAlignment = HorizontalAlignment.Center;
        var column = Ui.Column(14, new Image { Source = new Bitmap(System.IO.Path.Combine(AppContext.BaseDirectory, "Assets", "AppIcon.png")), Width = 88, Height = 88 },
            title, hint, _notice, _form, _certificate, _busy);
        (column.Width, column.Margin, column.VerticalAlignment) = (380, new Thickness(24), VerticalAlignment.Center);
        Content = new ScrollViewer { Content = column };

        (_host.Text, _username.Text, _remember.IsChecked) = (model.Host, model.Username, model.RememberMe);
        model.PropertyChanged += (_, e) =>
        {
            // Only when the model drops a secret. An update while Submit copies the fields must not empty them.
            if (e.PropertyName == nameof(model.Password) && model.Password.Length == 0) _password.Text = "";
            if (e.PropertyName == nameof(model.OtpCode) && model.OtpCode.Length == 0) _otp.Text = "";
            Update();
        };
        Loaded += (_, _) => (string.IsNullOrEmpty(_host.Text) ? _host : string.IsNullOrEmpty(_username.Text) ? _username : _password).Focus();
        _form.KeyDown += (_, e) => { if (e.Key == Key.Enter && _submit.IsEnabled && e.Source is not Button) { e.Handled = true; Submit(); } };
        Update();
    }

    private void Update()
    {
        var asking = _model.Stage == SignInStage.NeedsCertificate;
        var busy = _model.Stage == SignInStage.Busy;
        (_form.IsVisible, _certificate.IsVisible, _busy.IsVisible) = (!asking, asking, busy);
        _submit.IsEnabled = _host.IsEnabled = _username.IsEnabled = _password.IsEnabled = !busy;
        if (_model.ShowOtp && !_otpField.IsVisible) Dispatcher.UIThread.Post(() => _otp.Focus());
        _otpField.IsVisible = _model.ShowOtp;
        if (_model.Message is not null || asking && _model.CertificateChanged)
            _notice.Show(asking && _model.CertificateChanged
                    ? "The certificate of your NAS is not the one you approved before. That is normal after a renewal. If you did not renew it, someone may be intercepting the connection: cancel."
                    : _model.Message ?? "",
                asking ? Severity.Error : Severity.Warning, _model.CanRetry ? "Try again" : null, async () => await _model.RestoreAsync());
        else _notice.IsVisible = false;
        if (!asking || _model.Certificate is not { } certificate) return;
        _question.Text = $"Do you trust the certificate of {_model.Host.Trim()}?";
        // 16 bytes on a line, so that no byte is split over two.
        _fingerprint.Text = string.Join("\n", certificate.sha256Hex.Replace(":", "").ToUpperInvariant().Chunk(32)
            .Select(line => string.Join(":", line.Chunk(2).Select(c => new string(c)))));
        _subject.Text = $"Issued to: {certificate.subject}";
    }

    private async void Submit()
    {
        // All fields are read before the first change, because a change updates the page.
        (_model.Host, _model.Username, _model.Password, _model.OtpCode, _model.RememberMe) =
            (_host.Text ?? "", _username.Text ?? "", _password.Text ?? "", _otp.Text ?? "", _remember.IsChecked == true);
        await _model.SubmitAsync();
    }
}
