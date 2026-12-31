using MySynologyPhotos.Auth;

namespace MySynologyPhotos.Tests;

public sealed class CredentialManagerTests
{
    /// <summary>The real Credential Manager, under a name of its own that is removed again.</summary>
    [Fact]
    public void Credential_manager_keeps_small_and_large_values()
    {
        // Windows mixes up entries when two processes write at once, so runs of this test take turns.
        using var turn = new Mutex(false, @"Local\MySynologyPhotos.Tests.Credentials");
        try { Assert.True(turn.WaitOne(TimeSpan.FromSeconds(60))); } catch (AbandonedMutexException) { }
        var name = $"MySynologyPhotos.Tests.{Guid.NewGuid():N}";
        var (store, other) = (new CredentialManagerStore(name), new CredentialManagerStore(name + "2"));
        try
        {
            foreach (var size in new[] { 0, 10, 2556, 2557, 2560, 9000 })
            {
                var value = new byte[size];
                Random.Shared.NextBytes(value);
                store.Write("x", value);
                Assert.Equal(value, store.Read("x"));
            }
            store.Write("x", [1]);
            Assert.Equal([1], store.Read("x")!);
            store.Write("x", new byte[9000]);
            store.Write("xy", [3]);
            store.Delete("x");
            Assert.Null(store.Read("x"));
            Assert.Equal([3], store.Read("xy")!); // a longer name is another value

            store.Write("y", new byte[6000]);
            other.Write("x", [2]);
            store.DeleteAll();
            Assert.Null(store.Read("x"));
            Assert.Null(store.Read("y"));
            Assert.Equal([2], other.Read("x")!);
        }
        finally
        {
            other.DeleteAll();
            store.DeleteAll();
            var left = store.Read("x");
            turn.ReleaseMutex();
            Assert.Null(left);
        }
    }
}
