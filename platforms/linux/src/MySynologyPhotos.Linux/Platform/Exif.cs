using System.Buffers.Binary;
using System.Globalization;
using System.Text;

namespace MySynologyPhotos.Editing;

/// <summary>
/// The few EXIF values that an edited copy keeps. Reads files of unknown origin:
/// a broken block gives fewer values, never an exception.
/// </summary>
internal sealed record Exif(string? Make, string? Model, DateTime? Taken)
{
    private const ushort MakeTag = 0x010F, ModelTag = 0x0110, ChangedTag = 0x0132, DetailsTag = 0x8769,
        VersionTag = 0x9000, OriginalTag = 0x9003, DigitizedTag = 0x9004, ColorSpaceTag = 0xA001;
    private const ushort Ascii = 2, Short = 3, Long = 4, Undefined = 7;
    private const string DateFormat = "yyyy:MM:dd HH:mm:ss";
    private static readonly Exif None = new(null, null, null);
    private static ReadOnlySpan<byte> Marker => "Exif\0\0"u8;

    public static Exif FromJpeg(ReadOnlySpan<byte> file)
    {
        if (file is not [0xFF, 0xD8, ..]) return None;
        for (var at = 2; at + 4 <= file.Length && file[at] == 0xFF;)
        {
            if (file[at + 1] == 0xFF) { at++; continue; } // fill byte
            if (file[at + 1] is 0xDA or 0xD9) break; // the picture itself
            var length = BinaryPrimitives.ReadUInt16BigEndian(file[(at + 2)..]);
            if (length < 2 || at + 2 + length > file.Length) break;
            var data = file.Slice(at + 4, length - 2);
            if (file[at + 1] == 0xE1 && data.StartsWith(Marker)) return FromTiff(data[Marker.Length..]);
            at += 2 + length;
        }
        return None;
    }

    /// <summary>In a HEIC the block starts with the distance to the TIFF header.</summary>
    public static Exif FromHeif(ReadOnlySpan<byte> block) =>
        block.Length > 4 && BinaryPrimitives.ReadUInt32BigEndian(block) is var skip && skip < block.Length - 4
            ? FromTiff(block[(4 + (int)skip)..]) : None;

    public static Exif FromTiff(ReadOnlySpan<byte> tiff)
    {
        if (tiff.Length < 8 || !(tiff.StartsWith("II*\0"u8) || tiff.StartsWith("MM\0*"u8))) return None;
        var little = tiff[0] == 'I';
        var main = U32(tiff[4..], little);
        var details = Find(tiff, little, main, DetailsTag) is { Length: >= 4 } p ? U32(p, little) : 0;
        return new(Text(Find(tiff, little, main, MakeTag)), Text(Find(tiff, little, main, ModelTag)),
            Date(Find(tiff, little, details, OriginalTag)) ?? Date(Find(tiff, little, details, DigitizedTag)));
    }

    /// <summary>The bytes of one value in the directory at this offset. Empty when missing or outside the block.</summary>
    private static ReadOnlySpan<byte> Find(ReadOnlySpan<byte> tiff, bool little, uint directory, ushort tag)
    {
        if (directory < 8 || directory > tiff.Length - 2) return default;
        var entries = tiff[((int)directory + 2)..];
        for (int i = 0, count = U16(tiff[(int)directory..], little); i < count && entries.Length >= 12; i++, entries = entries[12..])
        {
            if (U16(entries, little) != tag) continue;
            var size = (long)U32(entries[4..], little) * U16(entries[2..], little) switch { Ascii or Undefined => 1, Short => 2, Long => 4, _ => 0 };
            if (size <= 4) return entries.Slice(8, (int)size);
            var offset = U32(entries[8..], little);
            return offset + size <= tiff.Length ? tiff.Slice((int)offset, (int)size) : default;
        }
        return default;
    }

    private static ushort U16(ReadOnlySpan<byte> b, bool little) => little ? BinaryPrimitives.ReadUInt16LittleEndian(b) : BinaryPrimitives.ReadUInt16BigEndian(b);
    private static uint U32(ReadOnlySpan<byte> b, bool little) => little ? BinaryPrimitives.ReadUInt32LittleEndian(b) : BinaryPrimitives.ReadUInt32BigEndian(b);

    /// <summary>Latin 1 keeps every byte as it is, whatever the camera wrote.</summary>
    private static string? Text(ReadOnlySpan<byte> value)
    {
        var end = value.IndexOf((byte)0);
        if (end >= 0) value = value[..end];
        return value.Length is > 0 and <= 200 && Encoding.Latin1.GetString(value).Trim() is { Length: > 0 } text ? text : null;
    }

    private static DateTime? Date(ReadOnlySpan<byte> value) =>
        DateTime.TryParseExact(Text(value), DateFormat, CultureInfo.InvariantCulture, DateTimeStyles.None, out var date) ? date : null;

    /// <summary>
    /// Adds these values to a JPEG that has no EXIF yet. No orientation: the
    /// pixels are upright. The picture must be sRGB.
    /// </summary>
    public byte[] AddTo(ReadOnlySpan<byte> jpeg)
    {
        if (this == None) return jpeg.ToArray();
        var date = Taken?.ToString(DateFormat, CultureInfo.InvariantCulture);
        List<(ushort, ushort, byte[])> main = [], details = [(VersionTag, Undefined, "0232"u8.ToArray())];
        if (Make is not null) main.Add((MakeTag, Ascii, Z(Make)));
        if (Model is not null) main.Add((ModelTag, Ascii, Z(Model)));
        if (date is not null)
        {
            main.Add((ChangedTag, Ascii, Z(date)));
            details.Add((OriginalTag, Ascii, Z(date)));
            details.Add((DigitizedTag, Ascii, Z(date)));
        }
        details.Add((ColorSpaceTag, Short, [1, 0]));
        main.Add((DetailsTag, Long, new byte[4]));
        // The size of the first directory does not depend on the value of this pointer.
        main[^1] = (DetailsTag, Long, BitConverter.GetBytes(8 + Directory(8, main).Length));
        var first = Directory(8, main);
        byte[] block = [.. Marker, .. "II*\0"u8, 8, 0, 0, 0, .. first, .. Directory(8 + first.Length, details)];

        // After the JFIF header, which has to be the first segment.
        var at = jpeg is [0xFF, 0xD8, 0xFF, 0xE0, ..] ? 4 + BinaryPrimitives.ReadUInt16BigEndian(jpeg[4..]) : 2;
        var length = block.Length + 2;
        return [.. jpeg[..at], 0xFF, 0xE1, (byte)(length >> 8), (byte)length, .. block, .. jpeg[at..]];

        static byte[] Z(string text) => Encoding.Latin1.GetBytes(text + "\0");
    }

    private static byte[] Directory(int offset, List<(ushort Tag, ushort Type, byte[] Value)> entries)
    {
        using var head = new MemoryStream();
        using var tail = new MemoryStream();
        using var w = new BinaryWriter(head);
        var tailAt = offset + 2 + entries.Count * 12 + 4;
        w.Write((ushort)entries.Count);
        foreach (var (tag, type, value) in entries)
        {
            w.Write(tag);
            w.Write(type);
            w.Write(value.Length / type switch { Short => 2, Long => 4, _ => 1 });
            if (value.Length <= 4) { w.Write([.. value, .. new byte[4 - value.Length]]); continue; }
            w.Write(tailAt + (int)tail.Length);
            tail.Write(value);
            if (value.Length % 2 == 1) tail.WriteByte(0);
        }
        w.Write(0);
        return [.. head.ToArray(), .. tail.ToArray()];
    }
}
