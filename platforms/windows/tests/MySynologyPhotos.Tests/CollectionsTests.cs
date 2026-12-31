using MySynologyPhotos.Library;

namespace MySynologyPhotos.Tests;

public class CollectionsTests
{
    private readonly FakeCore _fake;
    private readonly Collections _model;
    private int _account = 3;
    private static readonly Tile Trip = new("Trip", 0, new DiscoveryCollection.Album(9));
    private static readonly Asset[] Two = [Make.Asset(1), Make.Asset(2)];

    public CollectionsTests()
    {
        (var core, _fake) = FakeCore.Create();
        _model = new(Make.Client(core), () => _account);
        _fake.On("CreateAlbum", a => Album(9, (string)a[0]!)).On("AddToAlbum", _ => null).On("RemoveFromAlbum", _ => null)
             .On("DeleteAlbum", _ => null).On("SetFavorite", _ => null);
    }

    private static Album Album(long id, string name, bool shared = false, bool smart = false) => new(id, name, 0, null, null, shared, smart, Space.Personal);
    private object?[] Sent(string method) => _fake.Calls.Single(c => c.Name == method).Args;

    [Fact]
    public async Task Each_change_sends_exactly_these_photos()
    {
        Assert.True((await _model.AddAsync(3, Trip, Two))!.Done);
        Assert.Equal([9L, new long[] { 1, 2 }], Sent("AddToAlbum"));
        Assert.True((await _model.RemoveAsync(3, 9, [Two[1]]))!.Done);
        Assert.Equal([9L, new long[] { 2 }], Sent("RemoveFromAlbum"));
        Assert.True((await _model.DeleteAsync(3, Trip))!.Done);
        Assert.Equal([9L], Sent("DeleteAlbum"));
        var change = await _model.SetFavoriteAsync(3, Two, false);
        Assert.Equal(new("2 items removed from Favorites", true), change);
        Assert.Equal([new long[] { 1, 2 }, false], Sent("SetFavorite"));
    }

    [Fact]
    public async Task A_new_album_gets_the_photos()
    {
        Assert.Equal(new("Album \"Trip\" created with 2 items", true), await _model.CreateAsync(3, "Trip", Two));
        Assert.Equal(["Trip"], Sent("CreateAlbum"));
        Assert.Equal([9L, new long[] { 1, 2 }], Sent("AddToAlbum"));
    }

    [Fact]
    public async Task A_new_empty_album_adds_nothing()
    {
        Assert.True((await _model.CreateAsync(3, "Trip", []))!.Done);
        Assert.Equal(0, _fake.Count("AddToAlbum"));
    }

    [Fact]
    public async Task An_album_that_was_made_but_not_filled_is_reported_as_that()
    {
        _fake.On("AddToAlbum", _ => throw new CoreException.Network("down"));
        var change = await _model.CreateAsync(3, "Trip", Two);
        Assert.False(change!.Done);
        Assert.Contains("\"Trip\" was created, but not all photos", change.Text);
        Assert.Contains("down", change.Text);
    }

    [Fact]
    public async Task An_album_that_was_not_made_gets_no_photos()
    {
        _fake.On("CreateAlbum", _ => throw new CoreException.Network("down"));
        Assert.False((await _model.CreateAsync(3, "Trip", Two))!.Done);
        Assert.Equal(0, _fake.Count("AddToAlbum"));
    }

    [Fact]
    public async Task After_a_sign_out_nothing_is_sent()
    {
        var started = _model.Account;
        _account++;
        Assert.Null(await _model.AddAsync(started, Trip, Two));
        Assert.Null(await _model.CreateAsync(started, "Trip", Two));
        Assert.Null(await _model.SetFavoriteAsync(started, Two, true));
        Assert.Empty(_fake.Calls);
    }

    /// <summary>The ids are of the old account, so they must not go into an album of the next one.</summary>
    [Fact]
    public async Task A_sign_out_between_the_two_steps_of_a_new_album_stops_it()
    {
        _fake.On("CreateAlbum", a => { _account++; return Album(9, (string)a[0]!); });
        Assert.Null(await _model.CreateAsync(3, "Trip", Two));
        Assert.Equal(0, _fake.Count("AddToAlbum"));
    }

    [Fact]
    public async Task Shared_photos_and_albums_that_are_smart_or_shared_are_never_sent()
    {
        Asset[] shared = [Two[0], Two[1] with { space = Space.Shared }];
        Assert.False((await _model.AddAsync(3, Trip, shared))!.Done);
        Assert.False((await _model.SetFavoriteAsync(3, shared, true))!.Done);
        Assert.False((await _model.DeleteAsync(3, Trip with { IsSmart = true }))!.Done);
        Assert.False((await _model.DeleteAsync(3, Trip with { IsShared = true }))!.Done);
        Assert.False((await _model.DeleteAsync(3, new("Ann", 1, new DiscoveryCollection.Person(9))))!.Done);
        Assert.Empty(_fake.Calls);
    }

    [Fact]
    public async Task Only_albums_that_can_change_are_offered_by_name()
    {
        _fake.On("FetchAlbums", _ => new[] { Album(1, "zoo"), Album(2, "Shared", shared: true), Album(3, "Smart", smart: true), Album(4, "Ant") });
        Assert.Equal(["Ant", "zoo"], (await _model.AlbumsAsync()).Select(t => t.Name));
    }

    [Theory, InlineData(null, null), InlineData("  ", null), InlineData(" Trip ", "Trip")]
    public void Names(string? typed, string? expected) => Assert.Equal(expected, Collections.AlbumName(typed));

    [Fact]
    public void Photos_can_only_be_taken_out_of_an_album_that_can_change()
    {
        Assert.Equal(9, Trip.Query.Album);
        Assert.Null((Trip with { IsSmart = true }).Query.Album);
        Assert.Null(new PhotoQuery.Collection(new DiscoveryCollection.Favorites(), true).Album);
        Assert.True(new PhotoQuery.Collection(new DiscoveryCollection.Favorites()).IsFavorites);
    }
}
