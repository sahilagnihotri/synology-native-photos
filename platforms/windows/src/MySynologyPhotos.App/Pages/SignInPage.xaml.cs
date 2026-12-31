using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using MySynologyPhotos.Auth;
using Windows.System;

namespace MySynologyPhotos.Desktop;

public sealed partial class SignInPage : UserControl
{
    private readonly SignInModel _model;

    public SignInPage(SignInModel model)
    {
        _model = model;
        InitializeComponent();
        (Host.Text, Username.Text, Remember.IsChecked) = (model.Host, model.Username, model.RememberMe);
        model.PropertyChanged += (_, e) =>
        {
            // Only when the model drops a secret. An update while Submit copies the fields must not empty them.
            if (e.PropertyName == nameof(model.Password) && model.Password.Length == 0) Password.Password = "";
            if (e.PropertyName == nameof(model.OtpCode) && model.OtpCode.Length == 0) Otp.Text = "";
            Update();
        };
        Loaded += (_, _) => (Host.Text.Length == 0 ? Host : Username.Text.Length == 0 ? Username : (Control)Password).Focus(FocusState.Programmatic);
        Form.KeyDown += (_, e) => { if (e.Key == VirtualKey.Enter && SubmitButton.IsEnabled) { e.Handled = true; Submit(); } };
        Update();
    }

    private void Update()
    {
        var asking = _model.Stage == SignInStage.NeedsCertificate;
        var busy = _model.Stage == SignInStage.Busy;
        Form.Visibility = Show(!asking);
        CertificatePanel.Visibility = Show(asking);
        Busy.Visibility = Show(busy);
        Retry.Visibility = Show(_model.CanRetry);
        SubmitButton.IsEnabled = Host.IsEnabled = Username.IsEnabled = Password.IsEnabled = !busy;
        if (_model.ShowOtp && Otp.Visibility == Visibility.Collapsed) DispatcherQueue.TryEnqueue(() => Otp.Focus(FocusState.Programmatic));
        Otp.Visibility = Show(_model.ShowOtp);
        Notice.IsOpen = _model.Message is not null || asking && _model.CertificateChanged;
        Notice.Severity = asking ? InfoBarSeverity.Error : InfoBarSeverity.Warning;
        Notice.Message = asking && _model.CertificateChanged
            ? "The certificate of your NAS is not the one you approved before. That is normal after a renewal. If you did not renew it, someone may be intercepting the connection: cancel."
            : _model.Message ?? "";
        if (!asking || _model.Certificate is not { } certificate) return;
        CertificateText.Text = $"Do you trust the certificate of {_model.Host.Trim()}?";
        // 16 bytes on a line, so that no byte is split over two.
        Fingerprint.Text = string.Join("\n", certificate.sha256Hex.Replace(":", "").ToUpperInvariant().Chunk(32)
            .Select(line => string.Join(":", line.Chunk(2).Select(c => new string(c)))));
        Subject.Text = $"Issued to: {certificate.subject}";
    }

    private static Visibility Show(bool value) => value ? Visibility.Visible : Visibility.Collapsed;
    private void OnSubmit(object sender, RoutedEventArgs e) => Submit();

    private async void Submit()
    {
        // All fields are read before the first change, because a change updates the page.
        (_model.Host, _model.Username, _model.Password, _model.OtpCode, _model.RememberMe) =
            (Host.Text, Username.Text, Password.Password, Otp.Text, Remember.IsChecked == true);
        await _model.SubmitAsync();
    }

    private async void OnApprove(object sender, RoutedEventArgs e) => await _model.ApproveCertificateAsync();
    private async void OnRetry(object sender, RoutedEventArgs e) => await _model.RestoreAsync();
    private void OnReject(object sender, RoutedEventArgs e) => _model.RejectCertificate();
}
