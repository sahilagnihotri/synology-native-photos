namespace MySynologyPhotos;

/// <summary>What the parts of the system are called in texts for the user.</summary>
internal static class Words
{
#if WINDOWS
    public const string SecretStore = "Windows Credential Manager";
    public const string RemoveSecrets = "Open Credential Manager in Windows and delete the MySynologyPhotos entries.";
#else
    public const string SecretStore = "the keyring of your desktop";
    public const string RemoveSecrets = "Open the passwords app of your desktop and delete the MySynologyPhotos entries.";
#endif
}
