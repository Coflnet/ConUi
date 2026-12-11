using RelationshipManager.Api.Data;
using RelationshipManager.Api.Models;

namespace RelationshipManager.Api.Services;

public sealed class SharingFiles(ISharingStore store, IS3Service storage, TimeProvider clock)
{
    public const int ChunkSize = 512 * 1024;
    public const int EncryptedChunkLimit = ChunkSize + 28;
    public const int MaxChunks = 200;

    public async Task<bool> Reserve(Guid actor, ReserveSharedFile file)
    {
        Validate(file.Story, file.Upload, file.File, 0);
        if (file.Size <= 0 || file.Size > (long)ChunkSize * MaxChunks) throw new SharingException(400, "invalid_share_request");
        if (!storage.IsConfigured) throw new S3UnavailableException("Shared file storage is unavailable");
        for (var attempt = 0; attempt < 16; attempt++)
        {
            var state = await store.GetState(actor);
            if (!state.Grants.Values.Any(grant => grant.Status == "active")) throw new SharingException(403, "share_access_denied");
            if (state.Records.TryGetValue(file.Story, out var current) && (current.Author != actor || current.Kind != "story"))
                throw new SharingException(403, "share_access_denied");
            var now = clock.GetUtcNow();
            var stale = state.PendingFiles.Where(item => item.Value.ExpiresAt <= now).ToList();
            foreach (var (id, expired) in stale)
            {
                for (var chunk = 0; chunk < ChunkCount(expired.Size); chunk++)
                    await storage.DeleteObjectAsync(StorageKey(actor, expired.Story, id, expired.File, chunk));
                state.PendingFiles.Remove(id);
            }
            if (state.PendingFiles.ContainsKey(file.Upload)) throw new SharingException(409, "share_conflict");
            var committed = state.Records.Values.Where(record => record.Author == actor).Sum(record => record.Size);
            var staging = state.PendingFiles.Values.Sum(pending => pending.Size);
            var replaced = current?.Files.GetValueOrDefault(file.File)?.Size ?? 0;
            if (state.PendingFiles.Count >= 100 || committed + staging + file.Size - replaced > (long)ChunkSize * MaxChunks)
                throw new SharingException(409, "share_storage_limit");
            state.PendingFiles[file.Upload] = new PendingSharedFile(file.Story, file.File, file.Size, now.AddMinutes(30));
            state.Generation++;
            if (await store.TrySave(actor, state)) return true;
        }
        throw new SharingException(409, "share_conflict");
    }

    internal static int ChunkCount(long size) => (int)((size + ChunkSize - 1) / ChunkSize);

    public async Task Put(Guid actor, Guid story, Guid upload, Guid file, int chunk, long? length, Stream body)
    {
        Validate(story, upload, file, chunk);
        if (length != null && length is not (> 28 and <= EncryptedChunkLimit)) throw new SharingException(400, "invalid_share_request");
        var state = await store.GetState(actor);
        if (!state.PendingFiles.TryGetValue(upload, out var pending) || pending.ExpiresAt <= clock.GetUtcNow() ||
            pending.Story != story || pending.File != file || chunk >= ChunkCount(pending.Size))
            throw new SharingException(403, "share_access_denied");
        var expectedSize = Math.Min(ChunkSize, pending.Size - (long)chunk * ChunkSize) + 28;
        if (length != null && length != expectedSize) throw new SharingException(400, "invalid_share_request");
        var bytes = new byte[(int)expectedSize];
        try { await body.ReadExactlyAsync(bytes); }
        catch (EndOfStreamException) { throw new SharingException(400, "invalid_share_request"); }
        if (await body.ReadAsync(new byte[1]) != 0) throw new SharingException(400, "invalid_share_request");
        using var buffered = new MemoryStream(bytes, writable: false);
        await storage.UploadAsync(StorageKey(actor, story, upload, file, chunk), buffered);
    }

    public async Task<Stream> Get(Guid actor, Guid owner, Guid story, Guid upload, Guid file, int chunk)
    {
        Validate(story, upload, file, chunk);
        var state = await store.GetState(owner);
        if (!state.Records.TryGetValue(story, out var record) || record.Deleted || record.Kind != "story" ||
            !record.Files.TryGetValue(file, out var manifest) || manifest.Upload != upload || chunk >= manifest.Chunks ||
            (actor != owner && !state.Grants.Values.Any(grant => grant.Status == "active" && grant.Recipient == actor && record.Wraps.ContainsKey(grant.Id) && (!manifest.CollectionOnly || grant.Collection))))
            throw new SharingException(404, "share_not_found");
        return await storage.DownloadAsync(StorageKey(owner, story, upload, file, chunk))
            ?? throw new SharingException(404, "share_file_missing");
    }

    private static void Validate(Guid story, Guid upload, Guid file, int chunk)
    {
        if (story == Guid.Empty || upload == Guid.Empty || file == Guid.Empty || chunk is < 0 or >= MaxChunks)
            throw new SharingException(400, "invalid_share_request");
    }

    private static string StorageKey(Guid owner, Guid story, Guid upload, Guid file, int chunk) =>
        $"{owner}/shared-files/{story}/{upload}/{file}/{chunk}";
}
