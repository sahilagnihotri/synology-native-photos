using System.Reflection;
using System.Runtime.InteropServices;
using Avalonia;
using Avalonia.Controls;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia.Media.Imaging;
using Avalonia.Platform;
using Avalonia.Threading;
using LibVLCSharp.Shared;
using MySynologyPhotos.Library;

namespace MySynologyPhotos.Desktop;

/// <summary>
/// Plays a file with the VLC library of the system. VLC writes each picture into
/// memory and this draws it, because a window of VLC's own does not work on Wayland.
/// </summary>
internal sealed unsafe class VideoPlayer : UserControl
{
    /// <summary>VLC scales larger videos down to this while it converts them.</summary>
    private const uint MaxSide = 1920;

    private static readonly Lazy<LibVLC> Library = new(() =>
    {
        // Only the development package has the name without a number.
        NativeLibrary.SetDllImportResolver(typeof(LibVLC).Assembly, (name, assembly, path) => name switch
        {
            "libvlc" => NativeLibrary.Load("libvlc.so.5", assembly, path),
            _ => 0,
        });
        return new LibVLC("--quiet", "--no-video-title-show", "--no-osd", "--no-metadata-network-access", "--no-sub-autodetect-file", "--no-snapshot-preview");
    });

    private readonly Image _screen = new() { Stretch = Stretch.Uniform };
    private readonly Button _playButton, _muteButton;
    private readonly Slider _position = new Slider { Minimum = 0, Maximum = 1, SmallChange = .02, LargeChange = .1, VerticalAlignment = VerticalAlignment.Center }.Id("Player.Position", "Position");
    private readonly Slider _volume = new Slider { Minimum = 0, Maximum = 100, Value = 100, Width = 90, VerticalAlignment = VerticalAlignment.Center }.Id("Player.Volume", "Volume");
    private readonly TextBlock _time = new TextBlock { VerticalAlignment = VerticalAlignment.Center, FontFeatures = [FontFeature.Parse("tnum")] }.Id("Player.Time");
    private Playing? _playing;
    private bool _following;

    /// <summary>
    /// The reader of VLC for this file, or null when it is no video. VLC goes by
    /// the content and not by the name, so a playlist called .mov would make it
    /// open addresses in the network. With the reader named it uses no other.
    /// </summary>
    internal static string? Reader(string path)
    {
        Span<byte> head = stackalloc byte[12];
        try { using var file = File.OpenRead(path); if (file.ReadAtLeast(head, 12, throwOnEndOfStream: false) < 12) return null; }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return null; }
        var box = head[4..8];
        if (box.SequenceEqual("ftyp"u8) || box.SequenceEqual("moov"u8) || box.SequenceEqual("mdat"u8)
            || box.SequenceEqual("wide"u8) || box.SequenceEqual("free"u8) || box.SequenceEqual("skip"u8)) return "mp4"; // and QuickTime
        if (head.StartsWith((ReadOnlySpan<byte>)[0x1A, 0x45, 0xDF, 0xA3])) return "mkv"; // and WebM
        if (head.StartsWith("RIFF"u8) && head[8..].SequenceEqual("AVI "u8)) return "avi";
        if (head.StartsWith((ReadOnlySpan<byte>)[0x30, 0x26, 0xB2, 0x75])) return "asf"; // Windows Media
        if (head.StartsWith((ReadOnlySpan<byte>)[0, 0, 1, 0xBA])) return "ps"; // MPEG
#if DEBUG
        if (head.StartsWith("YUV4MPEG2"u8)) return "avformat"; // the made up library
#endif
        return IsTransportStream(path) ? "ts" : null;
    }

    /// <summary>MPEG-TS, also from AVCHD cameras: a mark in every packet.</summary>
    private static bool IsTransportStream(string path)
    {
        var head = new byte[4 + 3 * 192];
        using var file = File.OpenRead(path);
        if (file.ReadAtLeast(head, head.Length, throwOnEndOfStream: false) < head.Length) return false;
        bool Marks(int first, int step) => head[first] == 0x47 && head[first + step] == 0x47 && head[first + 2 * step] == 0x47;
        return Marks(0, 188) || Marks(4, 192);
    }

    /// <summary>VLC is missing or cannot play this file. With the name of the format when the system has no decoder for it.</summary>
    public event Action<string?>? Failed;

    public VideoPlayer()
    {
        _playButton = Ui.IconButton("pause", "Pause", "Player.Play", PlayOrPause);
        _muteButton = Ui.IconButton("sound", "Mute", "Player.Mute", () => { if (_playing is { } p) { p.Player.Mute = _isMuted = !_isMuted; ShowMuted(); } });
        _playButton.Classes.Add("quiet");
        _muteButton.Classes.Add("quiet");
        _position.ValueChanged += (_, e) =>
        {
            if (_following || _playing is not { } p) return;
            if (p.IsAtEnd) Start(p);
            p.Player.Position = (float)e.NewValue;
        };
        _volume.ValueChanged += (_, e) => { if (_playing is { } p) p.Player.Volume = (int)e.NewValue; };
        var bar = new Grid
        {
            ColumnDefinitions = new ColumnDefinitions("Auto,*,Auto,Auto,Auto"), ColumnSpacing = 10, Margin = new Thickness(16, 4, 16, 10),
            Children = { _playButton, _position.At(column: 1), _time.At(column: 2), _muteButton.At(column: 3), _volume.At(column: 4) },
        };
        Content = new Grid { RowDefinitions = new RowDefinitions("*,Auto"), Children = { _screen, bar.At(1) } };
        this.Id("Viewer.Player", "Video");
    }

    public bool IsPlaying => _playing is { Player.IsPlaying: true };
    /// <summary>How many pictures were drawn. For the tests.</summary>
    internal int Frames { get; private set; }
    internal PixelSize VideoSize => (_screen.Source as Bitmap)?.PixelSize ?? default;

    public void Play(string path)
    {
        Stop();
        if (Reader(path) is not { } reader) { Failed?.Invoke(null); return; }
        try { _playing = new Playing(this, path, reader); }
        catch (Exception e) when (e is DllNotFoundException or VLCException or TypeInitializationException or TargetInvocationException) { Failed?.Invoke(null); return; }
        _playing.Player.Volume = (int)_volume.Value;
        _playing.Player.Mute = _isMuted;
        Start(_playing);
    }

    private bool _isMuted;

    private void Start(Playing p)
    {
        if (p.IsAtEnd) { p.IsAtEnd = false; p.Player.Stop(); } // VLC does not play on after the end without this
        if (!p.Player.Play()) Failed?.Invoke(null);
    }

    public void PlayOrPause()
    {
        if (_playing is not { } p) return;
        if (p.Player.IsPlaying) p.Player.SetPause(true); else Start(p);
    }

    public void Pause() { if (_playing is { Player.IsPlaying: true } p) p.Player.SetPause(true); }

    public void Stop()
    {
        _playing?.End();
        _playing = null;
        _screen.Source = null;
        _following = true;
        _position.Value = 0;
        _following = false;
        _time.Text = "";
        ShowPlaying(true);
    }

    private void ShowPlaying(bool playing)
    {
        _playButton.Content = Ui.Icon(playing ? "pause" : "play", 16);
        _playButton.Id("Player.Play", playing ? "Pause" : "Play").Tip(playing ? "Pause (Space)" : "Play (Space)");
    }

    private void ShowMuted()
    {
        _muteButton.Content = Ui.Icon(_isMuted ? "mute" : "sound", 16);
        _muteButton.Id("Player.Mute", _isMuted ? "Sound on" : "Mute").Tip(_isMuted ? "Sound on" : "Mute");
    }

    private static string Clock(long milliseconds)
    {
        var time = TimeSpan.FromMilliseconds(Math.Max(0, milliseconds));
        return time.TotalHours >= 1 ? $"{(int)time.TotalHours}:{time:mm\\:ss}" : $"{time.Minutes}:{time:ss}";
    }

    /// <summary>One file being played. VLC calls it from its own threads, also for a moment after it was stopped.</summary>
    private sealed class Playing
    {
        private readonly VideoPlayer _owner;
        private readonly Lock _lock = new();
        private readonly Media _media;
        // VLC keeps only pointers to these.
        private readonly MediaPlayer.LibVLCVideoFormatCb _format;
        private readonly MediaPlayer.LibVLCVideoCleanupCb _cleanup;
        private readonly MediaPlayer.LibVLCVideoLockCb _lockPicture;
        private readonly MediaPlayer.LibVLCVideoDisplayCb _display;
        private byte* _work, _ready;
        private int _width, _height;
        private bool _isPosted, _isEnded;
        /// <summary>A decoder made its first picture.</summary>
        private volatile bool _hasPictures;
        private long? _started;
        private WriteableBitmap? _bitmap;

        public MediaPlayer Player { get; }
        public bool IsAtEnd { get; set; }

        public Playing(VideoPlayer owner, string path, string reader)
        {
            _owner = owner;
            _media = new Media(Library.Value, path, FromType.FromPath, $":demux={reader}");
            Player = new MediaPlayer(_media);
            (_format, _cleanup, _lockPicture, _display) = (Format, Cleanup, LockPicture, Display);
            Player.SetVideoFormatCallbacks(_format, _cleanup);
            Player.SetVideoCallbacks(_lockPicture, null, _display);
            Player.Playing += (_, _) => Post(() => { _started ??= Environment.TickCount64; _owner.ShowPlaying(true); });
            Player.Paused += (_, _) => Post(() => _owner.ShowPlaying(false));
            Player.EndReached += (_, _) => Post(() => { if (!CheckPictures(atEnd: true)) return; IsAtEnd = true; _owner.ShowPlaying(false); Follow(Player.Length, 1); });
            Player.EncounteredError += (_, _) => Post(() => _owner.Failed?.Invoke(null));
            Player.TimeChanged += (_, e) => Post(() => { if (!IsAtEnd && CheckPictures()) Follow(e.Time, Player.Position); });
        }

        private void Post(Action run) => Dispatcher.UIThread.Post(() => { if (_owner._playing == this) run(); });

        /// <summary>
        /// Without a decoder VLC reports no error: it plays the sound, or nothing, up to
        /// the end. So no picture after a while means that there is none.
        /// </summary>
        private bool CheckPictures(bool atEnd = false)
        {
            if (_hasPictures || !atEnd && !(Environment.TickCount64 - _started > 3000)) return true;
            var format = _media.Tracks.Where(t => t.TrackType == TrackType.Video).Select(t => _media.CodecDescription(TrackType.Video, t.Codec)).FirstOrDefault();
            _owner.Stop();
            _owner.Failed?.Invoke(format);
            return false;
        }

        private void Follow(long time, double position)
        {
            _owner._following = true;
            _owner._position.Value = position;
            _owner._following = false;
            _owner._time.Text = $"{Clock(time)} / {Clock(Player.Length)}";
        }

        /// <summary>
        /// VLC names the size with the rows and columns that only fill up the blocks of the
        /// format, already turned upright. It scales the visible part to whatever it is given back.
        /// </summary>
        private (uint, uint) VisibleSize(uint width, uint height)
        {
            foreach (var track in _media.Tracks)
            {
                if (track.TrackType != TrackType.Video) continue;
                var video = track.Data.Video;
                var (w, h) = (video.Width, video.Height);
                var isOnItsSide = video.Orientation >= VideoOrientation.LeftTop;
                var (fullW, fullH) = isOnItsSide ? (height, width) : (width, height);
                // Of several videos in the file, the one that is played. Some formats do not know the size this early.
                if (w == 0 || h == 0 || w > fullW || h > fullH || fullW - w >= 128 || fullH - h >= 128) continue;
                if (video.SarNum > 0 && video.SarDen > 0) w = (uint)Math.Clamp(Math.Round((double)w * video.SarNum / video.SarDen), 2, 16 * 1024);
                return isOnItsSide ? (h, w) : (w, h);
            }
            return (width, height);
        }

        /// <summary>VLC asks which kind of picture to make.</summary>
        private uint Format(ref IntPtr opaque, IntPtr chroma, ref uint width, ref uint height, ref uint pitches, ref uint lines)
        {
            if (width == 0 || height == 0) return 0;
            _hasPictures = true;
            "RV32"u8.CopyTo(new Span<byte>((void*)chroma, 4)); // blue, green, red, nothing
            (width, height) = VisibleSize(width, height);
            if (Math.Max(width, height) is var longest and > MaxSide)
                (width, height) = (Math.Max(2, width * MaxSide / longest) & ~1u, Math.Max(2, height * MaxSide / longest) & ~1u);
            (pitches, lines) = (width * 4, height);
            lock (_lock)
            {
                Free();
                (_width, _height) = ((int)width, (int)height);
                // VLC may write a little past the last line.
                var size = (nuint)width * 4 * (height + 32);
                _work = (byte*)NativeMemory.AlignedAlloc(size, 64);
                _ready = (byte*)NativeMemory.AlignedAlloc(size, 64);
            }
            return 1;
        }

        private IntPtr LockPicture(IntPtr opaque, IntPtr planes) { *(byte**)planes = _work; return 0; }

        private void Display(IntPtr opaque, IntPtr picture)
        {
            lock (_lock)
            {
                if (_work is null) return;
                Buffer.MemoryCopy(_work, _ready, Bytes, Bytes);
                if (_isPosted) return; // a slow screen skips pictures
                _isPosted = true;
            }
            Dispatcher.UIThread.Post(Draw, DispatcherPriority.Render);
        }

        private long Bytes => 4L * _width * _height;

        private void Draw()
        {
            lock (_lock)
            {
                _isPosted = false;
                if (_isEnded || _ready is null) return;
                if (_bitmap?.PixelSize != new PixelSize(_width, _height))
                    _bitmap = new WriteableBitmap(new PixelSize(_width, _height), new Vector(96, 96), PixelFormat.Bgra8888, AlphaFormat.Opaque);
                using var target = _bitmap.Lock();
                for (var y = 0; y < _height; y++)
                    Buffer.MemoryCopy(_ready + y * _width * 4L, (byte*)target.Address + y * (long)target.RowBytes, target.RowBytes, _width * 4L);
            }
            if (_owner._playing != this) return;
            _owner._screen.Source = _bitmap;
            _owner._screen.InvalidateVisual();
            _owner.Frames++;
        }

        private void Cleanup(ref IntPtr opaque) { lock (_lock) Free(); }

        private void Free()
        {
            NativeMemory.AlignedFree(_work);
            NativeMemory.AlignedFree(_ready);
            _work = _ready = null;
        }

        /// <summary>Not on the UI thread, because VLC waits here until its own threads are done.</summary>
        public void End()
        {
            lock (_lock) _isEnded = true;
            Task.Run(() =>
            {
                Player.Stop();
                Player.Dispose();
                _media.Dispose();
                lock (_lock) Free();
                GC.KeepAlive(this);
            });
        }
    }
}
