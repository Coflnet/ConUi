using System.Buffers;
using System.Globalization;
using System.IO.Compression;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using RelationshipManager.Api.Data;
using RelationshipManager.Api.Models;

namespace RelationshipManager.Api.Services;

public sealed class SyncArchiveService(ISyncStore syncStore, IUserStore users, ISharingStore sharing,
    IS3Service storage, SyncKeyService syncKeys, IConfiguration configuration, TimeProvider clock)
{
    private static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web);

    private sealed record Snapshot(Guid UserId, Guid NamespaceId, string? Salt, SyncKeyRegistration? Registration,
        IReadOnlyList<SyncEntry> Entries, IReadOnlyList<UserObject> Objects, IReadOnlyList<S3StoredObject> Inventory,
        string? SharingPreferences, long SharingPreferencesRevision, SortedDictionary<Guid, string> SharingAccountKeys);

    public async Task<bool> MatchesReceiptAsync(Guid userId, string receipt, CancellationToken cancellationToken)
    {
        if (receipt.Length != 64) return false;
        byte[] signature;
        try { signature = Convert.FromHexString(receipt); }
        catch (FormatException) { return false; }

        var snapshot = await CaptureAsync(userId, cancellationToken);
        if (snapshot is null) return false;
        var current = await SignAsync(snapshot, cancellationToken);
        return CryptographicOperations.FixedTimeEquals(signature, current);
    }

    public async Task<bool> WriteAsync(Guid userId, bool german, Stream destination, CancellationToken cancellationToken)
    {
        var snapshot = await CaptureFencedAsync(userId, cancellationToken);
        if (snapshot is null) return false;
        var signature = await SignAsync(snapshot, cancellationToken);
        var createdAt = clock.GetUtcNow();
        var blobFiles = snapshot.Inventory.Select((item, index) => new
        {
            S3Key = item.Key, Path = FormattableString.Invariant($"blobs/{index}"), item.Size
        }).ToArray();
        var stored = snapshot.Inventory.ToDictionary(item => item.Key, item => item.Size, StringComparer.Ordinal);
        string PhysicalKey(string key) =>
            PackReference.TryParse(key, out var pack) ? pack.PhysicalKey(snapshot.NamespaceId) : key;
        foreach (var item in snapshot.Objects.Where(item => !item.IsDeleted))
        {
            if (!stored.TryGetValue(PhysicalKey(item.S3Key), out var size) ||
                (PackReference.TryParse(item.S3Key, out var pack)
                    ? pack.Offset + pack.Length > size || pack.Length != item.Size
                    : size != item.Size))
                throw new S3UnavailableException("A current encrypted sync object is missing or incomplete.");
        }
        var missingBlobKeys = snapshot.Entries.Where(entry => !entry.IsDeleted).Select(entry => PhysicalKey(entry.S3Key))
            .Where(key => !stored.ContainsKey(key)).Distinct(StringComparer.Ordinal).Order(StringComparer.Ordinal);

        await using var zip = await ZipArchive.CreateAsync(destination, ZipArchiveMode.Create,
            leaveOpen: true, entryNameEncoding: null, cancellationToken);
        await WriteTextAsync(zip, "README.txt", Readme(snapshot, createdAt, german), cancellationToken);
        await using (var manifest = await zip.CreateEntry("sync-archive.json", CompressionLevel.NoCompression)
                         .OpenAsync(cancellationToken))
        {
            await JsonSerializer.SerializeAsync(manifest, new
            {
                Version = 1, CreatedAt = createdAt, snapshot.UserId, snapshot.NamespaceId, snapshot.Salt,
                Kdf = new { Algorithm = "PBKDF2-HMAC-SHA256", Iterations = 600000, KeyBytes = 32,
                    SaltPrefix = "con:encryption:v1:", KeyBackupInput = "key-backup:v1:{userId}:{salt}:{keyId}" },
                KeyId = snapshot.Registration?.KeyId,
                WrappedKey = snapshot.Registration?.WrappedKey,
                Legacy = snapshot.Registration?.Legacy ?? true,
                snapshot.Entries, snapshot.Objects, BlobFiles = blobFiles, MissingBlobKeys = missingBlobKeys,
                snapshot.SharingPreferences, snapshot.SharingAccountKeys
            }, Json, cancellationToken);
        }

        var buffer = ArrayPool<byte>.Shared.Rent(64 * 1024);
        try
        {
            for (var index = 0; index < snapshot.Inventory.Count; index++)
            {
                var item = snapshot.Inventory[index];
                await using var source = await storage.DownloadSnapshotAsync(item, cancellationToken);
                await using var entry = await zip.CreateEntry(blobFiles[index].Path, CompressionLevel.NoCompression)
                    .OpenAsync(cancellationToken);
                var remaining = item.Size;
                while (remaining > 0)
                {
                    var read = await source.ReadAsync(buffer.AsMemory(0, (int)Math.Min(remaining, buffer.Length)),
                        cancellationToken);
                    if (read == 0) throw new S3UnavailableException("An encrypted blob was truncated during export.");
                    await entry.WriteAsync(buffer.AsMemory(0, read), cancellationToken);
                    remaining -= read;
                }
                if (await source.ReadAsync(buffer.AsMemory(0, 1), cancellationToken) != 0)
                    throw new S3UnavailableException("An encrypted blob exceeded its listed size during export.");
            }
        }
        finally
        {
            ArrayPool<byte>.Shared.Return(buffer);
        }

        var current = await CaptureFencedAsync(userId, cancellationToken);
        var currentSignature = current is null ? [] : await SignAsync(current, cancellationToken);
        if (!CryptographicOperations.FixedTimeEquals(signature, currentSignature))
            throw new S3UnavailableException("The encrypted sync archive changed during export.");
        await WriteTextAsync(zip, "receipt.txt", Convert.ToHexStringLower(signature) + "\n", cancellationToken);
        return true;
    }

    private async Task<Snapshot?> CaptureFencedAsync(Guid userId, CancellationToken cancellationToken)
    {
        await using var gate = await syncKeys.AcquireWriteLockAsync(userId, cancellationToken);
        if (gate is null) throw new S3UnavailableException("Sync is busy. Please retry the export.");
        var snapshot = await CaptureAsync(userId, cancellationToken);
        if (!await gate.StillHeldAsync()) throw new S3UnavailableException("Sync changed during export. Please retry.");
        return snapshot;
    }

    private async Task<Snapshot?> CaptureAsync(Guid userId, CancellationToken cancellationToken)
    {
        var account = await users.GetByIdAsync(userId);
        if (account is null) return null;
        var registration = await syncStore.GetSyncKeyAsync(userId);
        if (registration?.Reset?.PreviousNamespaceId is not null)
            throw new S3UnavailableException("The encrypted sync vault is being reset.");
        var namespaceId = registration?.NamespaceId ?? userId;
        var entries = await syncStore.GetSyncEntriesAsync(namespaceId);
        var objects = await syncStore.GetUserObjectsAsync(namespaceId);
        var inventory = await storage.ListSyncObjectsAsync($"{namespaceId}/", cancellationToken);
        var state = await sharing.GetState(userId);
        return new(userId, namespaceId, account.EncryptionKeySalt, registration,
            entries.OrderByDescending(entry => entry.Version).ThenBy(entry => entry.BlobType, StringComparer.Ordinal)
                .ThenBy(entry => entry.BlobId, StringComparer.Ordinal).ToArray(),
            objects.OrderBy(item => item.BlobType, StringComparer.Ordinal)
                .ThenBy(item => item.BlobId, StringComparer.Ordinal).ToArray(),
            inventory.OrderBy(item => item.Key, StringComparer.Ordinal).ToArray(),
            state.Preferences, state.PreferencesRevision, new(state.AccountKeys));
    }

    private async Task<byte[]> SignAsync(Snapshot snapshot, CancellationToken cancellationToken)
    {
        var secret = configuration["jwt:secret"] ?? throw new InvalidOperationException("jwt:secret is not set");
        var key = HMACSHA256.HashData(Encoding.UTF8.GetBytes(secret), "con-sync-archive-receipt:v1"u8);
        using var mac = new HMACSHA256(key);
        await using var signature = new CryptoStream(Stream.Null, mac, CryptoStreamMode.Write);
        await JsonSerializer.SerializeAsync(signature, snapshot, Json, cancellationToken);
        await signature.FlushFinalBlockAsync(cancellationToken);
        return mac.Hash!;
    }

    private static async Task WriteTextAsync(ZipArchive zip, string name, string text, CancellationToken cancellationToken)
    {
        await using var entry = await zip.CreateEntry(name, CompressionLevel.NoCompression).OpenAsync(cancellationToken);
        await entry.WriteAsync(Encoding.UTF8.GetBytes(text), cancellationToken);
    }

    private static string Readme(Snapshot snapshot, DateTimeOffset createdAt, bool german)
    {
        var date = createdAt.ToString("u", CultureInfo.InvariantCulture);
        var keyId = snapshot.Registration?.KeyId;
        var english = $"""
            Con encrypted cloud archive
            Export date (UTC) {date}
            Account ID {snapshot.UserId}
            Sync key ID {keyId ?? "unregistered"}

            These files are encrypted with your previous sync key. If you have forgotten the password,
            keep this archive safe. No one, including Coflnet, can read your encrypted data without the
            old key or the password that unlocks it.
            If you find the old password, an unlocked device that still has the key, or a backup of that key,
            you can use it to restore this archive in Con.
            """;
        if (!german) return english + "\n";
        return english + "\n\n" + $"""
            Verschlüsseltes Con-Cloud-Archiv
            Exportdatum (UTC) {date}
            Konto-ID {snapshot.UserId}
            Sync-Schlüssel-ID {keyId ?? "nicht registriert"}

            Diese Dateien sind mit deinem bisherigen Sync-Schlüssel verschlüsselt. Wenn du das Passwort
            vergessen hast, bewahre dieses Archiv sicher auf. Ohne den bisherigen Schlüssel
            oder das Passwort, das ihn entsperrt, kann niemand die verschlüsselten Daten lesen, auch
            Coflnet nicht. Wenn du das alte Passwort, ein entsperrtes
            Gerät mit dem Schlüssel oder eine Sicherung des Schlüssels wiederfindest, kannst du das
            Archiv damit in Con wiederherstellen.
            """ + "\n";
    }
}
