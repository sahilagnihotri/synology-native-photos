using System.Collections.Concurrent;

namespace MySynologyPhotos.Tests;

/// <summary>Runs a test on one thread that also takes the continuations, like the UI thread of the app.</summary>
public static class UiThread
{
    private sealed class Pump : SynchronizationContext
    {
        public readonly BlockingCollection<(SendOrPostCallback Call, object? State)> Queue = [];
        public override void Post(SendOrPostCallback d, object? state) => Queue.Add((d, state));
    }

    public static void Run(Func<Task> test)
    {
        var (previous, pump) = (SynchronizationContext.Current, new Pump());
        SynchronizationContext.SetSynchronizationContext(pump);
        try
        {
            var task = test();
            task.ContinueWith(_ => pump.Post(_ => { }, null), TaskScheduler.Default);
            while (!task.IsCompleted)
            {
                if (!pump.Queue.TryTake(out var item, TimeSpan.FromSeconds(30))) throw new TimeoutException("The test waits for something that never comes.");
                item.Call(item.State);
            }
            task.GetAwaiter().GetResult();
        }
        finally { SynchronizationContext.SetSynchronizationContext(previous); }
    }
}
