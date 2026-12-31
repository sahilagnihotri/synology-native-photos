using MySynologyPhotos.Auth;
using MySynologyPhotos.Library;
using MySynologyPhotos.Trash;

namespace MySynologyPhotos.Desktop;

/// <summary>Everything the pages share, made once at start.</summary>
public sealed class Services
{
    public AppSettings Settings { get; }
    public AppPaths Paths { get; }
    public PhotosClient Client { get; }
    public SignInModel SignIn { get; }
    public SyncModel Sync { get; }
    public DeleteModel Delete { get; }
    public RecentlyDeletedModel Trash { get; }
    public ThumbnailService Thumbnails { get; }
    public OriginalsStore Originals { get; }

    public Services(IPhotosCore core, ISecretStore secrets, AppPaths paths)
    {
        Paths = paths;
        Settings = AppSettings.Load(paths.Settings);
        Client = new PhotosClient(core);
        SignIn = new SignInModel(Client, new AccountSecrets(secrets), Settings);
        Sync = new SyncModel(Client);
        Delete = new DeleteModel(Client);
        Trash = new RecentlyDeletedModel(Client);
        Thumbnails = new ThumbnailService(Client);
        Originals = new OriginalsStore(Client, paths.Cache, () => Settings.OriginalsLimitMegabytes * 1024L * 1024);
        Originals.RemoveOpened();
    }
}
