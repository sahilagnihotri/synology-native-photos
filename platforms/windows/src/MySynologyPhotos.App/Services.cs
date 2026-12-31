using MySynologyPhotos.Auth;
using MySynologyPhotos.Library;
using MySynologyPhotos.Trash;

namespace MySynologyPhotos.Desktop;

/// <summary>Everything the pages share, made once at start. The Linux app compiles this file too.</summary>
public sealed class Services
{
    public AppSettings Settings { get; }
    public AppPaths Paths { get; }
    public PhotosClient Client { get; }
    public SignInModel SignIn { get; }
    /// <summary>The user's own photos.</summary>
    public SyncModel Sync { get; }
    public SyncModel SharedSync { get; }
    public SyncModel SyncOf(Space space) => space == Space.Shared ? SharedSync : Sync;
    public DeleteModel Delete { get; }
    public RecentlyDeletedModel Trash { get; }
    /// <summary>Albums and favorites.</summary>
    public Collections Collections { get; }
    public ThumbnailService Thumbnails { get; }
    public OriginalsStore Originals { get; }

    public Services(IPhotosCore core, ISecretStore secrets, AppPaths paths)
    {
        Paths = paths;
        Settings = AppSettings.Load(paths.Settings);
        Client = new PhotosClient(core);
        SignIn = new SignInModel(Client, new AccountSecrets(secrets), Settings);
        var turn = new SemaphoreSlim(1);
        Sync = new SyncModel(Client, Space.Personal, turn);
        SharedSync = new SyncModel(Client, Space.Shared, turn);
        Delete = new DeleteModel(Client);
        Trash = new RecentlyDeletedModel(Client);
        Collections = new Collections(Client, () => Delete.Account);
        Thumbnails = new ThumbnailService(Client, () => Settings.ThumbnailMemoryMegabytes * 1024L * 1024);
        Originals = new OriginalsStore(Client, paths.Cache, () => Settings.OriginalsLimitMegabytes * 1024L * 1024);
        Originals.RemoveOpened();
    }
}
