using MySynologyPhotos.Library;

namespace MySynologyPhotos.Tests;

public class OneAtATimeTests
{
    private int _account = 1;

    [Fact]
    public void A_second_change_waits_until_the_first_has_ended()
    {
        var gate = new OneAtATime(() => _account);
        Assert.False(gate.IsBusy);
        var first = gate.Start();
        Assert.True(gate.IsBusy);
        Assert.Null(gate.Start());
        first!.Dispose();
        Assert.False(gate.IsBusy);
        Assert.NotNull(gate.Start());
    }

    [Fact]
    public void A_change_that_hangs_does_not_hold_up_the_next_user()
    {
        var gate = new OneAtATime(() => _account);
        var hanging = gate.Start();
        _account = 2;
        Assert.False(gate.IsBusy);
        using var next = gate.Start();
        Assert.NotNull(next);
        hanging!.Dispose(); // it ends at last
        Assert.True(gate.IsBusy);
    }
}
