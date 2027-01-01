using Avalonia;
using Avalonia.Controls;
using Avalonia.Input;
using MySynologyPhotos.Desktop;

namespace MySynologyPhotos.ScreenTests;

/// <summary>
/// Photos and videos in HEVC, as an iPhone makes them, on a system with a decoder
/// for it and on one without. Fedora has none of its own, so test-package.sh runs
/// these there too, with HEVC=missing, where the same steps have to end differently.
/// The videos are test pictures of ffmpeg, encoded with x265, with and without a tone.
/// The files are real ones: 160 x 80 pixels, and 160 x 120 for 4 seconds.
/// </summary>
public class HevcScreen
{
    private static readonly bool Missing = Environment.GetEnvironmentVariable("HEVC") == "missing";
    private static byte[] Sample(string name) => File.ReadAllBytes(Path.Combine(AppContext.BaseDirectory, "Files", name));

    /// <summary>The library, where the original of every photo or video is this file.</summary>
    private static Task RunWith(string file, MediaKind kind, Func<Screen, Task> test) => Screen.Run(async s =>
    {
        s.Click(s.Photos.First(p => p.Asset!.mediaKind == kind));
        s.Press(Key.Enter);
        await s.Find("Viewer.Close");
        await test(s);
        // And the app goes on.
        s.Press(Key.Escape);
        await s.Gone("Viewer");
        await s.Text("1 of 20,000 items selected");
    }, slow: core => core.Original = Sample(file));

    [Fact]
    public Task A_heic_photo_shows_the_original_or_else_the_preview() => RunWith("turned.heic", MediaKind.Photo, async s =>
    {
        var picture = await s.Find<PhotoView>("Viewer.Picture");
        if (!Missing)
        {
            await s.Until(() => picture.PictureSize is { Width: 160, Height: 80 } or { Width: 80, Height: 160 }, "the original");
            Assert.Null(s.Now("Viewer.Notice"));
            return;
        }
        await s.Text("The original of this photo cannot be opened here, so you see the preview from your NAS.*");
        Assert.Equal(new PixelSize(1280, 960), picture.PictureSize);
        s.Shot("hevc-missing-photo");
        await s.Click("Viewer.Edit");
        await s.Text("*so it cannot be edited.");
        Assert.Null(s.Now("Editor.Save"));
    });

    [Theory, InlineData("sound.mov"), InlineData("silent.mov")]
    public Task A_hevc_video_plays_or_else_says_that_it_cannot(string file) => RunWith(file, MediaKind.Video, async s =>
    {
        if (!Missing)
        {
            var player = await s.Find<VideoPlayer>("Viewer.Player");
            await s.Until(() => player.Frames > 20, "pictures of the video", 20);
            Assert.Equal(new PixelSize(160, 120), player.VideoSize);
            await s.Until(() => !player.IsPlaying, "the end");
            Assert.Null(s.Now("Viewer.Notice"));
            return;
        }
        await s.Text("This video cannot be played here, because your system has no decoder for its format: *HEVC*");
        s.Shot("hevc-missing-video");
        Assert.Null(s.Now("Viewer.Player")); // a picture of the video is in its place
        var picture = await s.Find<PhotoView>("Viewer.Picture");
        await s.Until(() => picture.HasPicture, "the picture");
    });
}
