using System.Runtime.InteropServices;
using SkiaSharp;

namespace MySynologyPhotos.Desktop;

/// <summary>
/// HEIC, HEIF and AVIF through the libheif of the system, version 1.12 or newer.
/// Without that library every call throws a DllNotFoundException.
/// </summary>
internal static unsafe class Heif
{
    private const string Lib = "libheif.so.1";
    private const int Rgb = 1, InterleavedRgba = 11, InterleavedChannel = 10;

    /// <summary>All files of this family start with an ftyp box.</summary>
    public static bool Is(ReadOnlySpan<byte> file) => file.Length > 12 && file[4..8].SequenceEqual("ftyp"u8);

    /// <summary>The main picture. libheif has applied its rotation and mirroring already.</summary>
    public static SKImage Decode(byte[] file, long maxPixels) => WithMainPicture(file, maxPixels, handle =>
    {
        // The stored picture is decoded in full, however little of it is shown.
        PictureFile.CheckSize(heif_image_handle_get_ispe_width(handle), heif_image_handle_get_ispe_height(handle), maxPixels);
        PictureFile.CheckSize(heif_image_handle_get_width(handle), heif_image_handle_get_height(handle), maxPixels);
        var profile = Profile(handle);
        IntPtr image = 0, options = heif_decoding_options_alloc();
        if (options == 0) throw new OutOfMemoryException();
        try
        {
            // Since version 2 of this struct: 10 bit pictures come as 8 bit.
            if (((byte*)options)[0] >= 2) ((byte*)options)[40] = 1;
            Check(heif_decode_image(handle, out image, Rgb, InterleavedRgba, options));
            // What was decoded counts, not what the header promised.
            int width = heif_image_get_width(image, InterleavedChannel), height = heif_image_get_height(image, InterleavedChannel);
            PictureFile.CheckSize(width, height, maxPixels);
            var pixels = heif_image_get_plane_readonly(image, InterleavedChannel, out var stride);
            if (pixels == 0 || stride < width * 4L) throw new InvalidDataException("libheif gave no pixels.");
            var alpha = heif_image_handle_has_alpha_channel(handle) != 0 ? SKAlphaType.Unpremul : SKAlphaType.Opaque;
            using var map = new SKPixmap(new SKImageInfo(width, height, SKColorType.Rgba8888, alpha, profile), pixels, stride);
            var decoded = image;
            var result = SKImage.FromPixels(map, (_, _) => heif_image_release(decoded)) ?? throw new InvalidDataException("Skia did not take the pixels.");
            image = 0; // belongs to the result now
            return result;
        }
        finally
        {
            if (image != 0) heif_image_release(image);
            heif_decoding_options_free(options);
        }
    });

    /// <summary>The EXIF block of the main picture, or an empty one.</summary>
    public static byte[] Exif(byte[] file) => WithMainPicture(file, PictureFile.MaxPixels, handle =>
    {
        if (heif_image_handle_get_list_of_metadata_block_IDs(handle, "Exif", out var id, 1) < 1) return [];
        var size = heif_image_handle_get_metadata_size(handle, id);
        if (size == 0 || size > (nuint)file.Length) return [];
        var block = new byte[size];
        fixed (byte* p = block) Check(heif_image_handle_get_metadata(handle, id, p));
        return block;
    });

    private static SKColorSpace Profile(IntPtr handle)
    {
        var size = heif_image_handle_get_raw_color_profile_size(handle);
        if (size is > 0 and < 1 << 24)
        {
            var icc = new byte[size];
            fixed (byte* p = icc) Check(heif_image_handle_get_raw_color_profile(handle, p));
            // Null for a broken one.
            using var profile = SKColorSpaceIccProfile.Create(icc);
            if (profile is not null && SKColorSpace.CreateIcc(profile) is { } space) return space;
        }
        return FromNumbers(handle) ?? SKColorSpace.CreateSrgb();
    }

    /// <summary>
    /// The colours of a file that has only the numbers of ITU-T H.273 in the place of
    /// a profile. Null for everything that is shown as sRGB: BT.709, what is not
    /// known, and HDR (PQ and HLG), which would need more than other colours.
    /// </summary>
    private static SKColorSpace? FromNumbers(IntPtr handle)
    {
        if (heif_image_handle_get_nclx_color_profile(handle, out var numbers).Code != 0 || numbers == null) return null;
        var (primaries, transfer) = (numbers->Primaries, numbers->Transfer);
        heif_nclx_color_profile_free(numbers);
        SKColorSpaceXyz? colours = primaries switch { 9 => SKColorSpaceXyz.Rec2020, 12 => SKColorSpaceXyz.DisplayP3, _ => null };
        SKColorSpaceTransferFn? curve = transfer switch
        {
            1 or 6 or 14 or 15 => SKColorSpaceTransferFn.Rec2020, // one curve with four numbers
            2 or 13 => SKColorSpaceTransferFn.Srgb, // 2 is "not specified"
            _ => null,
        };
        return colours is { } c && curve is { } t ? SKColorSpace.CreateRgb(t, c) : null;
    }

    private static T WithMainPicture<T>(byte[] file, long maxPixels, Func<IntPtr, T> use)
    {
        var context = heif_context_alloc();
        if (context == 0) throw new OutOfMemoryException();
        IntPtr handle = 0;
        try
        {
            LimitSize(context, maxPixels);
            fixed (byte* p = file)
            {
                Check(heif_context_read_from_memory_without_copy(context, p, (nuint)file.Length, 0));
                Check(heif_context_get_primary_image_handle(context, out handle));
                return use(handle);
            }
        }
        finally
        {
            if (handle != 0) heif_image_handle_release(handle);
            heif_context_free(context);
        }
    }

    /// <summary>
    /// The limit inside libheif, which also holds for the parts that a picture is
    /// made of. Since 1.19 it is a number of pixels. Before, it is a length that
    /// width and height each have to stay below.
    /// </summary>
    private static void LimitSize(IntPtr context, long maxPixels)
    {
        if (NativeLibrary.TryGetExport(Library.Value, "heif_context_get_security_limits", out var get))
        {
            // A struct of the context itself: a version, then the number of pixels.
            var limits = ((delegate* unmanaged<IntPtr, byte*>)get)(context);
            if (limits == null) throw new InvalidDataException("libheif has no limits.");
            *(ulong*)(limits + 8) = (ulong)maxPixels;
        }
        else heif_context_set_maximum_image_size_limit(context, (int)Math.Min(maxPixels, MaxSide));
    }

    /// <summary>More than the widest phone pictures, which are panoramas of 16000 pixels.</summary>
    private const int MaxSide = 20_000;
    private static readonly Lazy<IntPtr> Library = new(() => NativeLibrary.Load(Lib));

    internal static void Check(Error error)
    {
        if (error.Code != 0) throw new InvalidDataException($"libheif: {Marshal.PtrToStringUTF8(error.Message)} ({error.Code}.{error.Subcode})");
    }

    [StructLayout(LayoutKind.Sequential)]
    internal readonly struct Error { public readonly int Code, Subcode; public readonly IntPtr Message; }

    /// <summary>The start of heif_color_profile_nclx, the same in every version.</summary>
    [StructLayout(LayoutKind.Sequential)]
    private readonly struct Nclx { public readonly byte Version; public readonly int Primaries, Transfer, Matrix; }

    [DllImport(Lib)] private static extern IntPtr heif_context_alloc();
    [DllImport(Lib)] private static extern void heif_context_free(IntPtr context);
    [DllImport(Lib)] private static extern Error heif_context_read_from_memory_without_copy(IntPtr context, byte* bytes, nuint size, IntPtr options);
    [DllImport(Lib)] private static extern Error heif_context_get_primary_image_handle(IntPtr context, out IntPtr handle);
    [DllImport(Lib)] private static extern void heif_image_handle_release(IntPtr handle);
    [DllImport(Lib)] private static extern void heif_context_set_maximum_image_size_limit(IntPtr context, int side);
    [DllImport(Lib)] private static extern int heif_image_handle_get_ispe_width(IntPtr handle);
    [DllImport(Lib)] private static extern int heif_image_handle_get_ispe_height(IntPtr handle);
    [DllImport(Lib)] private static extern int heif_image_handle_get_width(IntPtr handle);
    [DllImport(Lib)] private static extern int heif_image_handle_get_height(IntPtr handle);
    [DllImport(Lib)] private static extern int heif_image_handle_has_alpha_channel(IntPtr handle);
    [DllImport(Lib)] private static extern nuint heif_image_handle_get_raw_color_profile_size(IntPtr handle);
    [DllImport(Lib)] private static extern Error heif_image_handle_get_raw_color_profile(IntPtr handle, byte* data);
    [DllImport(Lib)] private static extern Error heif_image_handle_get_nclx_color_profile(IntPtr handle, out Nclx* numbers);
    [DllImport(Lib)] private static extern void heif_nclx_color_profile_free(Nclx* numbers);
    [DllImport(Lib)] private static extern int heif_image_handle_get_list_of_metadata_block_IDs(IntPtr handle, [MarshalAs(UnmanagedType.LPUTF8Str)] string type, out uint id, int count);
    [DllImport(Lib)] private static extern nuint heif_image_handle_get_metadata_size(IntPtr handle, uint id);
    [DllImport(Lib)] private static extern Error heif_image_handle_get_metadata(IntPtr handle, uint id, byte* data);
    [DllImport(Lib)] private static extern IntPtr heif_decoding_options_alloc();
    [DllImport(Lib)] private static extern void heif_decoding_options_free(IntPtr options);
    [DllImport(Lib)] private static extern Error heif_decode_image(IntPtr handle, out IntPtr image, int colorspace, int chroma, IntPtr options);
    [DllImport(Lib)] private static extern void heif_image_release(IntPtr image);
    [DllImport(Lib)] private static extern int heif_image_get_width(IntPtr image, int channel);
    [DllImport(Lib)] private static extern int heif_image_get_height(IntPtr image, int channel);
    [DllImport(Lib)] private static extern IntPtr heif_image_get_plane_readonly(IntPtr image, int channel, out int stride);
}
