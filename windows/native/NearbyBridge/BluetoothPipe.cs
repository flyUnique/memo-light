using System.Runtime.InteropServices.WindowsRuntime;
using System.Threading.Channels;
using Windows.Devices.Bluetooth;
using Windows.Devices.Bluetooth.GenericAttributeProfile;

/** Only untrusted TLS ciphertext crosses this adapter. GATT trust never substitutes for the device pin. */
internal sealed class BluetoothPipe : IDisposable
{
    private const int Chunk = 244;
    private const byte Waiting = 0;
    private const byte Data = 1;
    private const byte Finished = 2;
    private readonly object gate = new();
    private readonly TaskCompletionSource<bool> attached = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly CancellationTokenSource disconnected = new();
    private readonly Channel<byte[]> received = Channel.CreateBounded<byte[]>(8);
    private readonly Channel<byte[]> pendingOutput = Channel.CreateBounded<byte[]>(1);
    private readonly GattLocalCharacteristic read;
    private readonly GattLocalCharacteristic write;
    private GattSession? peer;
    private string? peerId;
    private byte[]? pending;
    private int offset;
    private bool outputFinished;
    private bool disposed;

    private BluetoothPipe(GattLocalCharacteristic read, GattLocalCharacteristic write)
    {
        this.read = read;
        this.write = write;
        read.ReadRequested += ReadFromServer;
        write.WriteRequested += WriteToServer;
    }

    public bool HasPeer { get { lock (gate) return peerId is not null; } }

    public static async Task<BluetoothPipe> Create(GattLocalService service, CancellationToken token)
    {
        var read = await Program.LocalCharacteristic(service, Program.ReadCharacteristic, new GattLocalCharacteristicParameters
        {
            CharacteristicProperties = GattCharacteristicProperties.Read,
            ReadProtectionLevel = GattProtectionLevel.Plain,
        }, token);
        var write = await Program.LocalCharacteristic(service, Program.WriteCharacteristic, new GattLocalCharacteristicParameters
        {
            CharacteristicProperties = GattCharacteristicProperties.Write,
            WriteProtectionLevel = GattProtectionLevel.Plain,
        }, token);
        return new BluetoothPipe(read, write);
    }

    public async Task RunServer(Stream input, Stream output, DateTimeOffset expiry, CancellationToken token)
    {
        using var link = CancellationTokenSource.CreateLinkedTokenSource(token, disconnected.Token);
        var remaining = expiry - DateTimeOffset.UtcNow;
        if (remaining <= TimeSpan.Zero) throw new IOException();
        await attached.Task.WaitAsync(remaining, link.Token);
        Console.WriteLine("LINK");
        Console.Out.Flush();
        await Duplex(
            async cancellation =>
            {
                await foreach (var chunk in received.Reader.ReadAllAsync(cancellation))
                {
                    await output.WriteAsync(chunk, cancellation);
                    await output.FlushAsync(cancellation);
                }
            },
            async cancellation =>
            {
                var bytes = new byte[Chunk];
                int count;
                while ((count = await input.ReadAsync(bytes, cancellation)) > 0)
                    await pendingOutput.Writer.WriteAsync(bytes.AsSpan(0, count).ToArray(), cancellation);
                lock (gate) outputFinished = true;
            },
            link.Token);
    }

    public static async Task RunClient(GattSession session, GattCharacteristic read, GattCharacteristic write,
        Stream input, Stream output)
    {
        // The TLS initiator sends the first octets. The server only accepts reads after that first acknowledged write.
        var firstWrite = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        await Duplex(
            async token =>
            {
                await firstWrite.Task.WaitAsync(token);
                while (!token.IsCancellationRequested)
                {
                    using var operation = Deadline(token);
                    var result = await read.ReadValueAsync(BluetoothCacheMode.Uncached).AsTask(operation.Token);
                    if (result.Status != GattCommunicationStatus.Success || result.Value.Length is 0 or > Chunk + 1)
                        throw new IOException();
                    var packet = result.Value.ToArray();
                    if (packet[0] == Waiting && packet.Length == 1)
                        await Task.Delay(30, token);
                    else if (packet[0] == Finished && packet.Length == 1)
                        return;
                    else if (packet[0] == Data && packet.Length > 1)
                    {
                        await output.WriteAsync(packet.AsMemory(1), token);
                        await output.FlushAsync(token);
                    }
                    else throw new IOException();
                }
            },
            async token =>
            {
                var bytes = new byte[Chunk];
                while (!token.IsCancellationRequested)
                {
                    var size = Math.Clamp((int)session.MaxPduSize - 3, 1, Chunk);
                    var count = await input.ReadAsync(bytes.AsMemory(0, size), token);
                    if (count == 0) return;
                    using var operation = Deadline(token);
                    var result = await write.WriteValueWithResultAsync(bytes.AsBuffer(0, count),
                        GattWriteOption.WriteWithResponse).AsTask(operation.Token);
                    if (result.Status != GattCommunicationStatus.Success) throw new IOException();
                    firstWrite.TrySetResult(true);
                }
            },
            CancellationToken.None);
    }

    private async void WriteToServer(GattLocalCharacteristic sender, GattWriteRequestedEventArgs details)
    {
        using var deferral = details.GetDeferral();
        try
        {
            var request = await details.GetRequestAsync();
            if (request is null) return;
            if (request.Offset != 0 || request.Value.Length is 0 or > Chunk)
            {
                request.RespondWithProtocolError(0x0D);
                return;
            }
            var bytes = request.Value.ToArray();
            lock (gate)
            {
                var id = details.Session.DeviceId.Id;
                if (disposed || (peerId is not null && peerId != id))
                {
                    request.RespondWithProtocolError(0x08);
                    return;
                }
                if (!received.Writer.TryWrite(bytes))
                {
                    request.RespondWithProtocolError(0x11);
                    return;
                }
                if (peer is null)
                {
                    peer = details.Session;
                    peerId = id;
                    peer.SessionStatusChanged += OnSessionStatusChanged;
                    attached.TrySetResult(true);
                }
                request.Respond();
            }
        }
        catch (Exception exception) when (exception is System.Runtime.InteropServices.COMException or
                                          ObjectDisposedException) { }
    }

    private async void ReadFromServer(GattLocalCharacteristic sender, GattReadRequestedEventArgs details)
    {
        using var deferral = details.GetDeferral();
        try
        {
            var request = await details.GetRequestAsync();
            if (request is null) return;
            lock (gate)
            {
                if (peerId != details.Session.DeviceId.Id || disposed)
                {
                    request.RespondWithProtocolError(0x08);
                    return;
                }
                if (request.Offset != 0)
                {
                    request.RespondWithProtocolError(0x07);
                    return;
                }
                if (pending is null && !pendingOutput.Reader.TryRead(out pending))
                {
                    request.RespondWithValue(new byte[] { outputFinished ? Finished : Waiting }.AsBuffer());
                    return;
                }
                // Leave one ATT byte unused so the central does not request a long-read continuation.
                var available = Math.Clamp((int)details.Session.MaxPduSize - 3, 1, Chunk);
                var count = Math.Min(available, pending.Length - offset);
                var packet = new byte[count + 1];
                packet[0] = Data;
                pending.AsSpan(offset, count).CopyTo(packet.AsSpan(1));
                offset += count;
                if (offset == pending.Length)
                {
                    pending = null;
                    offset = 0;
                }
                request.RespondWithValue(packet.AsBuffer());
            }
        }
        catch (Exception exception) when (exception is System.Runtime.InteropServices.COMException or
                                          ObjectDisposedException) { }
    }

    private void OnSessionStatusChanged(GattSession sender, GattSessionStatusChangedEventArgs details)
    {
        if (details.Status != GattSessionStatus.Closed) return;
        lock (gate)
        {
            if (!disposed) disconnected.Cancel();
        }
    }

    public void Dispose()
    {
        lock (gate)
        {
            if (disposed) return;
            disposed = true;
            read.ReadRequested -= ReadFromServer;
            write.WriteRequested -= WriteToServer;
            if (peer is not null) peer.SessionStatusChanged -= OnSessionStatusChanged;
            disconnected.Cancel();
            disconnected.Dispose();
        }
    }

    private static CancellationTokenSource Deadline(CancellationToken token)
    {
        var result = CancellationTokenSource.CreateLinkedTokenSource(token);
        result.CancelAfter(TimeSpan.FromSeconds(10));
        return result;
    }

    private static async Task Duplex(Func<CancellationToken, Task> first, Func<CancellationToken, Task> second,
        CancellationToken token)
    {
        using var stop = CancellationTokenSource.CreateLinkedTokenSource(token);
        var one = first(stop.Token);
        var two = second(stop.Token);
        var done = await Task.WhenAny(one, two);
        stop.Cancel();
        // Windows may not cancel reads already issued on a synchronous stdin pipe. Exit with the first
        // closed direction instead of blocking device shutdown waiting for the external pipe owner.
        var other = done == one ? two : one;
        _ = other.ContinueWith(task => _ = task.Exception, TaskContinuationOptions.OnlyOnFaulted |
            TaskContinuationOptions.ExecuteSynchronously);
        await done;
    }
}
