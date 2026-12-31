namespace MySynologyPhotos.Map;

/// <summary>Web Mercator on a square from 0 to 1.</summary>
public static class Projection
{
    private const double MaxLatitude = 85.0511;
    public static (double X, double Y) Project(double latitude, double longitude)
    {
        var sin = Math.Sin(Math.Clamp(latitude, -MaxLatitude, MaxLatitude) * Math.PI / 180);
        return ((longitude + 180) / 360, 0.5 - Math.Log((1 + sin) / (1 - sin)) / (4 * Math.PI));
    }
}

public sealed record MapPhoto(Asset Asset, double X, double Y);
public sealed record MapCluster(double X, double Y, IReadOnlyList<Asset> Assets);

public static class MapModel
{
    /// <summary>Photos with a usable position. 0, 0 is what cameras write without a GPS fix.</summary>
    public static IReadOnlyList<MapPhoto> Locate(IEnumerable<Asset> assets) =>
    [
        .. from a in assets
           where a.latitude is >= -90 and <= 90 && a.longitude is >= -180 and <= 180 && (a.latitude != 0 || a.longitude != 0)
           let p = Projection.Project(a.latitude!.Value, a.longitude!.Value)
           select new MapPhoto(a, p.X, p.Y),
    ];

    /// <summary>
    /// Groups photos that fall in the same square of <paramref name="cell"/>
    /// pixels at this scale (pixels for the whole world), so markers do not pile up.
    /// </summary>
    public static IReadOnlyList<MapCluster> Group(IEnumerable<MapPhoto> photos, double scale, double cell = 64) =>
    [
        .. photos.GroupBy(p => ((long)Math.Floor(p.X * scale / cell), (long)Math.Floor(p.Y * scale / cell)))
            .Select(g => new MapCluster(g.Average(p => p.X), g.Average(p => p.Y), [.. g.Select(p => p.Asset)])),
    ];
}
