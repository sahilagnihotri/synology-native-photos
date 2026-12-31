using System.Numerics;
using System.Text;

namespace MySynologyPhotos.Map;

/// <summary>The file made by scripts/windows/build-map-data.mjs, which describes the format.</summary>
public sealed record World(IReadOnlyList<(int Kind, Vector2[] Points)> Lines, IReadOnlyList<(string Name, double X, double Y, int Rank)> Cities)
{
    public static World Load(string path)
    {
        using var r = new BinaryReader(File.OpenRead(path));
        var lines = new (int, Vector2[])[r.ReadInt32()];
        for (var i = 0; i < lines.Length; i++)
        {
            var kind = r.ReadByte();
            var points = new Vector2[r.ReadInt32()];
            for (var j = 0; j < points.Length; j++) points[j] = new Vector2(r.ReadUInt16(), r.ReadUInt16());
            lines[i] = (kind, points);
        }
        var cities = new (string Name, double X, double Y, int Rank)[r.ReadInt32()];
        for (var i = 0; i < cities.Length; i++)
        {
            var (x, y, rank) = (r.ReadUInt16(), r.ReadUInt16(), r.ReadByte());
            cities[i] = (Encoding.UTF8.GetString(r.ReadBytes(r.ReadByte())), x, y, rank);
        }
        return new World(lines, cities.OrderBy(c => c.Rank).ToArray());
    }
}
