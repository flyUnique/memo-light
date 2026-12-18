using System.Collections.Concurrent;
using System.Globalization;
using System.Runtime.InteropServices.WindowsRuntime;
using Windows.Devices.Bluetooth;
using Windows.Devices.Bluetooth.Advertisement;
using Windows.Devices.Bluetooth.GenericAttributeProfile;
using Windows.Devices.Radios;
using Windows.Storage;
using Windows.Storage.FileProperties;

internal static class Program
{
    private static readonly Guid LanService = Guid.Parse("7ab491df-a2d9-46ed-8ba5-0b6929c57064");
    private static readonly Guid OfferCharacteristic = Guid.Parse("7ab491df-a2d9-46ed-8ba5-0b6929c57065");
    internal static readonly Guid TransferService = Guid.Parse("7ab491df-a2d9-46ed-8ba5-0b6929c57066");
    internal static readonly Guid ReadCharacteristic = Guid.Parse("7ab491df-a2d9-46ed-8ba5-0b6929c57067");
    internal static readonly Guid WriteCharacteristic = Guid.Parse("7ab491df-a2d9-46ed-8ba5-0b6929c57068");
    private static readonly Stream Input = Console.OpenStandardInput();
    private static readonly Stream Output = Console.OpenStandardOutput();

    private static async Task<int> Main(string[] args)
    {
        if (args.Length == 0) return 2;
        try
        {
            using var initialize = new CancellationTokenSource(TimeSpan.FromSeconds(7));
            if (args is ["thumbnail", var source, var destination])
                return await WriteThumbnail(source, destination, initialize.Token);
            var adapter = await BluetoothAdapter.GetDefaultAsync().AsTask(initialize.Token);
            if (adapter is null || !adapter.IsLowEnergySupported) return 3;
            var radio = await adapter.GetRadioAsync().AsTask(initialize.Token);
            if (radio?.State != RadioState.On) return 3;
            switch (args)
            {
                case ["scan"] when adapter.IsCentralRoleSupported:
                    await Scan();
                    return 0;
                case ["publish", var mode, var expiry] when adapter.IsPeripheralRoleSupported &&
                    mode is "L" or "W" && long.TryParse(expiry, CultureInfo.InvariantCulture, out var epoch):
                    await Publish(mode == "W", DateTimeOffset.FromUnixTimeSeconds(epoch), initialize.Token);
                    return 0;
                case ["connect", var address, var type] when adapter.IsCentralRoleSupported &&
                    ulong.TryParse(address, CultureInfo.InvariantCulture, out var mac) && mac <= 0xfffffffffffful &&
                    TryAddressType(type, out var addressType):
                    await Connect(mac, addressType, initialize.Token);
                    return 0;
                default:
                    return 3;
            }
        }
        catch (Exception exception) when (exception is IOException or ArgumentException
                   or OperationCanceledException or System.Runtime.InteropServices.COMException
                   or UnauthorizedAccessException or InvalidOperationException or TimeoutException)
        {
            // Do not place radio addresses, payloads or system diagnostic strings on stdout.
            return 3;
        }
    }

    private static async Task<int> WriteThumbnail(string source, string destination, CancellationToken token)
    {
        var photo = await StorageFile.GetFileFromPathAsync(source).AsTask(token);
        using var thumbnail = await photo.GetThumbnailAsync(ThumbnailMode.SingleItem, 384, ThumbnailOptions.None)
            .AsTask(token);
        if (thumbnail is null || thumbnail.Type != ThumbnailType.Image || thumbnail.Size is 0 or > 2 * 1024 * 1024)
            return 3;
        using var input = thumbnail.AsStreamForRead();
        await using var output = new FileStream(destination, FileMode.Truncate, FileAccess.Write, FileShare.None);
        await input.CopyToAsync(output, token);
        return 0;
    }

    private readonly record struct Address(ulong Mac, BluetoothAddressType Type, bool Transfer);

    private static bool TryAddressType(string input, out BluetoothAddressType type)
    {
        type = input switch
        {
            "P" => BluetoothAddressType.Public,
            "R" => BluetoothAddressType.Random,
            _ => BluetoothAddressType.Unspecified,
        };
        return input is "P" or "R" or "U";
    }

    private static string AddressCode(BluetoothAddressType type) => type switch
    {
        BluetoothAddressType.Public => "P",
        BluetoothAddressType.Random => "R",
        _ => "U",
    };

    private static async Task Scan()
    {
        var addresses = new ConcurrentDictionary<Address, byte>();
        var abort = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        var watcher = new BluetoothLEAdvertisementWatcher { ScanningMode = BluetoothLEScanningMode.Active };
        watcher.Received += (_, request) =>
        {
            if (addresses.Count >= 24) return;
            foreach (var uuid in request.Advertisement.ServiceUuids)
            {
                if (uuid == LanService || uuid == TransferService)
                    addresses.TryAdd(new Address(request.BluetoothAddress, request.BluetoothAddressType,
                        uuid == TransferService), 0);
            }
        };
        watcher.Stopped += (_, details) =>
        {
            if (details.Error != BluetoothError.Success) abort.TrySetResult(false);
        };
        watcher.Start();
        try
        {
            if (await Task.WhenAny(abort.Task, Task.Delay(TimeSpan.FromSeconds(4))) == abort.Task)
                throw new IOException();
        }
        finally { watcher.Stop(); }

        using var scan = new CancellationTokenSource(TimeSpan.FromSeconds(12));
        await Parallel.ForEachAsync(addresses.Keys, new ParallelOptions { MaxDegreeOfParallelism = 4 }, async (address, _) =>
        {
            using var candidate = CancellationTokenSource.CreateLinkedTokenSource(scan.Token);
            candidate.CancelAfter(TimeSpan.FromSeconds(4));
            try
            {
                using var device = await OpenDevice(address.Mac, address.Type, candidate.Token);
                using var service = await OpenService(device, address.Transfer ? TransferService : LanService, candidate.Token);
                var characteristic = await RemoteCharacteristic(service, OfferCharacteristic, candidate.Token);
                var payload = await ReadOffer(characteristic, candidate.Token);
                Console.WriteLine(string.Create(CultureInfo.InvariantCulture,
                    $"{(address.Transfer ? "W" : "L")} {address.Mac} {AddressCode(address.Type)} {payload}"));
            }
            catch (Exception exception) when (exception is IOException or
                       System.Runtime.InteropServices.COMException or OperationCanceledException or UnauthorizedAccessException)
            {
                // Another advertised device being unavailable does not discard resolved offers.
            }
        });
    }

    private static async Task Publish(bool transfer, DateTimeOffset expiry, CancellationToken token)
    {
        var payload = new byte[128];
        var lengthBytes = new byte[1];
        await Input.ReadExactlyAsync(lengthBytes, token);
        if (lengthBytes[0] is 0 or > 128 || expiry <= DateTimeOffset.UtcNow) throw new IOException();
        await Input.ReadExactlyAsync(payload.AsMemory(0, lengthBytes[0]), token);
        var ready = await GattServiceProvider.CreateAsync(transfer ? TransferService : LanService).AsTask(token);
        if (ready.Error != BluetoothError.Success || ready.ServiceProvider is null) throw new IOException();
        var provider = ready.ServiceProvider;
        var offer = await LocalCharacteristic(provider.Service, OfferCharacteristic, new GattLocalCharacteristicParameters
        {
            CharacteristicProperties = GattCharacteristicProperties.Read,
            ReadProtectionLevel = GattProtectionLevel.Plain,
            StaticValue = transfer ? null : payload.AsBuffer(0, lengthBytes[0]),
        }, token);
        using var pipe = transfer ? await BluetoothPipe.Create(provider.Service, token) : null;
        var content = payload.AsBuffer(0, lengthBytes[0]);
        if (pipe is not null)
        {
            offer.ReadRequested += async (_, request) =>
            {
                using var deferral = request.GetDeferral();
                try
                {
                    var read = await request.GetRequestAsync();
                    if (read is null) return;
                    if (pipe.HasPeer || DateTimeOffset.UtcNow >= expiry)
                        read.RespondWithProtocolError(0x08);
                    else if (read.Offset <= content.Length)
                        read.RespondWithValue(payload.AsBuffer((int)read.Offset, lengthBytes[0] - (int)read.Offset));
                    else
                        read.RespondWithProtocolError(0x07);
                }
                catch (Exception exception) when (exception is System.Runtime.InteropServices.COMException or
                                                  ObjectDisposedException) { }
            };
        }

        var started = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        using var quit = new CancellationTokenSource();
        provider.AdvertisementStatusChanged += (_, status) =>
        {
            if (status.Status is GattServiceProviderAdvertisementStatus.Started or
                GattServiceProviderAdvertisementStatus.StartedWithoutAllAdvertisementData)
                started.TrySetResult(true);
            if (status.Status is GattServiceProviderAdvertisementStatus.Aborted or
                GattServiceProviderAdvertisementStatus.Stopped)
            {
                started.TrySetResult(false);
                try { quit.Cancel(); } catch (ObjectDisposedException) { }
            }
        };
        try
        {
            var parameters = new GattServiceProviderAdvertisingParameters { IsConnectable = true, IsDiscoverable = true };
            provider.StartAdvertising(parameters);
            if (provider.AdvertisementStatus is GattServiceProviderAdvertisementStatus.Started or
                GattServiceProviderAdvertisementStatus.StartedWithoutAllAdvertisementData)
                started.TrySetResult(true);
            if (!await started.Task.WaitAsync(token)) throw new IOException();
            Console.WriteLine("READY");
            Console.Out.Flush();
            if (pipe is null)
            {
                var remaining = expiry - DateTimeOffset.UtcNow;
                if (remaining > TimeSpan.Zero)
                {
                    var timeout = Task.Delay(remaining, quit.Token);
                    var ownerClosed = Input.ReadAsync(new byte[1], quit.Token).AsTask();
                    await await Task.WhenAny(timeout, ownerClosed);
                }
            }
            else
            {
                await pipe.RunServer(Input, Output, expiry, quit.Token);
            }
        }
        finally { provider.StopAdvertising(); }
    }

    // Only the public characteristic may be re-read. Keep the caller's cancellation budget.
    private static async Task<string> ReadOffer(GattCharacteristic offer, CancellationToken token)
    {
        for (var attempt = 0; attempt < 2; attempt++)
        {
            token.ThrowIfCancellationRequested();
            using var read = CancellationTokenSource.CreateLinkedTokenSource(token);
            if (attempt == 0) read.CancelAfter(TimeSpan.FromSeconds(2));
            try
            {
                var result = await offer.ReadValueAsync(BluetoothCacheMode.Uncached).AsTask(read.Token);
                var error = result.ProtocolError;
                if (result.Status == GattCommunicationStatus.AccessDenied ||
                    error == GattProtocolError.ReadNotPermitted || error == GattProtocolError.InsufficientAuthentication ||
                    error == GattProtocolError.InsufficientAuthorization || error == GattProtocolError.InsufficientEncryption ||
                    error == GattProtocolError.InsufficientEncryptionKeySize)
                    throw new UnauthorizedAccessException();
                if (result.Status != GattCommunicationStatus.Success || result.Value.Length is 0 or > 128) continue;
                var bytes = result.Value.ToArray();
                if (bytes.Count(value => value == '|') == 3 && bytes[^1] != '|') return Convert.ToBase64String(bytes);
            }
            catch (OperationCanceledException) when (attempt == 0 && read.IsCancellationRequested && !token.IsCancellationRequested)
            {
                // Retry the read once if the device did not respond before the short deadline.
            }
        }
        throw new IOException();
    }

    private static async Task Connect(ulong address, BluetoothAddressType type, CancellationToken token)
    {
        using var device = await OpenDevice(address, type, token);
        using var service = await OpenService(device, TransferService, token);
        var offer = await RemoteCharacteristic(service, OfferCharacteristic, token);
        var current = await ReadOffer(offer, token);
        var read = await RemoteCharacteristic(service, ReadCharacteristic, token);
        var write = await RemoteCharacteristic(service, WriteCharacteristic, token);
        Console.WriteLine($"OFFER {current}");
        Console.Out.Flush();
        await BluetoothPipe.RunClient(service.Session, read, write, Input, Output);
    }

    private static async Task<BluetoothLEDevice> OpenDevice(ulong address, BluetoothAddressType type, CancellationToken token)
    {
        var operation = type == BluetoothAddressType.Unspecified
            ? BluetoothLEDevice.FromBluetoothAddressAsync(address)
            : BluetoothLEDevice.FromBluetoothAddressAsync(address, type);
        return await operation.AsTask(token) ?? throw new IOException();
    }

    private static async Task<GattDeviceService> OpenService(BluetoothLEDevice device, Guid uuid, CancellationToken token)
    {
        var result = await device.GetGattServicesForUuidAsync(uuid, BluetoothCacheMode.Uncached).AsTask(token);
        if (result.Status == GattCommunicationStatus.Success && result.Services.Count == 1) return result.Services[0];
        foreach (var service in result.Services) service.Dispose();
        throw new IOException();
    }

    private static async Task<GattCharacteristic> RemoteCharacteristic(GattDeviceService service, Guid uuid,
        CancellationToken token)
    {
        var result = await service.GetCharacteristicsForUuidAsync(uuid, BluetoothCacheMode.Uncached).AsTask(token);
        if (result.Status != GattCommunicationStatus.Success || result.Characteristics.Count != 1) throw new IOException();
        return result.Characteristics[0];
    }

    internal static async Task<GattLocalCharacteristic> LocalCharacteristic(GattLocalService service, Guid uuid,
        GattLocalCharacteristicParameters parameters, CancellationToken token)
    {
        var result = await service.CreateCharacteristicAsync(uuid, parameters).AsTask(token);
        if (result.Error != BluetoothError.Success || result.Characteristic is null) throw new IOException();
        return result.Characteristic;
    }
}
