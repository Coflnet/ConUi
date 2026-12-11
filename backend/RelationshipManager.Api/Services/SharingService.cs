using System.Net;
using System.Net.Mail;
using System.Security.Cryptography;
using System.Text;
using RelationshipManager.Api.Data;
using RelationshipManager.Api.Models;

namespace RelationshipManager.Api.Services;

public sealed class SharingException(int status, string slug) : Exception(slug)
{
    public int Status { get; } = status;
    public string Slug { get; } = slug;
}

public sealed class SharingService(ISharingStore store, TimeProvider clock, IConfiguration configuration)
{
    private const int MaxRecipients = 49;
    private const int MaxCiphertext = 1024 * 1024;
    private const long Quota = 100L * 1024 * 1024;

    private static SharingException Missing() => new(404, "share_not_found");
    private static SharingException Denied() => new(403, "share_access_denied");
    private static SharingException Invalid() => new(400, "invalid_share_request");
    private static SharingException Conflict(string slug = "share_conflict") => new(409, slug);

    // All checks and changes for a sharing owner are retried together across API replicas.
    private async Task<T> Change<T>(Guid owner, Func<SharingState, T> action)
    {
        for (var attempt = 0; attempt < 16; attempt++)
        {
            var state = await store.GetState(owner);
            var result = action(state);
            state.Generation++;
            if (await store.TrySave(owner, state)) return result;
        }
        throw Conflict();
    }

    private static bool IsPermission(string permission) => permission is "view" or "contribute" or "edit";
    private static bool IsOpen(SharingGrant grant, DateTimeOffset now) =>
        grant.Status == "active" || grant.Status is "invited" or "requested" && grant.ExpiresAt > now;
    private static bool IsKeyEnvelope(string? value) => value is { Length: > 0 and <= 1024 };
    private static bool ValidEmail(string? value) => value is { Length: > 0 and <= 254 }
        && MailAddress.TryCreate(value, out var address) && address.Address.Equals(value, StringComparison.OrdinalIgnoreCase);

    private static bool ValidProof(string? proof) => proof is { Length: 64 } && proof.All(char.IsAsciiHexDigit);

    private static void VerifyProof(string? expected, string? supplied)
    {
        if (expected == null) return;
        if (!ValidProof(supplied) || !CryptographicOperations.FixedTimeEquals(
                Encoding.ASCII.GetBytes(expected), Encoding.ASCII.GetBytes(supplied!))) throw Denied();
    }

    public async Task<SharingGrant> Invite(Guid owner, CreateShareInvite request, string? ownerName = null)
    {
        var email = request.ExpectedEmail?.Trim();
        if (request.Id == Guid.Empty || !IsPermission(request.Permission) || !IsKeyEnvelope(request.OwnerKey) ||
            (email != null && !ValidEmail(email)) || (request.KeyProof != null && !ValidProof(request.KeyProof))) throw Invalid();
        if (request.EmailSecret != null && (email == null || request.EmailSecret.Length != 43 ||
            request.EmailSecret.Any(c => !char.IsAsciiLetterOrDigit(c) && c is not '-' and not '_'))) throw Invalid();
        if (request.EmailSecret != null && string.IsNullOrEmpty(configuration["Sharing:Smtp:Host"]))
            throw new SharingException(503, "share_email_unavailable");

        // The index is a routing hint. A request still needs the authoritative grant.
        await store.IndexInvite(request.Id, owner);
        var grant = await Change(owner, state =>
        {
            if (state.Grants.TryGetValue(request.Id, out var prior)) return prior;
            var now = clock.GetUtcNow();
            var open = state.Grants.Values.Where(g => IsOpen(g, now)).ToList();
            if (email != null && open.Any(grant => string.Equals(grant.RecipientEmail ?? grant.ExpectedEmail, email, StringComparison.OrdinalIgnoreCase)))
                throw Conflict("share_already_exists");
            var count = open.Count;
            if (count >= MaxRecipients) throw Conflict("share_capacity");
            var created = new SharingGrant
            {
                Id = request.Id, ExpectedEmail = email, Permission = request.Permission, OwnerName = ownerName,
                Delivery = request.EmailSecret == null ? "link" : "email",
                ExpiresAt = now.AddDays(7), PremiumNotice = count >= 2, KeyProof = request.KeyProof
            };
            state.Grants.Add(created.Id, created);
            state.AccountKeys.Add(created.Id, request.OwnerKey);
            return created;
        });
        if (request.EmailSecret != null)
        {
            try { await EmailInvite(email!, grant.Id, request.EmailSecret); }
            catch (SmtpException) { grant.EmailDeliveryFailed = true; }
        }
        return grant;
    }

    private async Task EmailInvite(string email, Guid invite, string secret)
    {
        var settings = configuration.GetSection("Sharing:Smtp");
        var origin = configuration["Sharing:PublicOrigin"] ?? "https://con.coflnet.com";
        var link = new Uri(new Uri(origin), $"/invite/{invite}#{secret}");
        using var client = new SmtpClient(settings["Host"]!, settings.GetValue("Port", 587))
        {
            EnableSsl = settings.GetValue("UseTls", true),
            Credentials = settings["Username"] is { } username ? new NetworkCredential(username, settings["Password"]) : null
        };
        using var message = new MailMessage(settings["From"] ?? "sharing@con.coflnet.com", email,
            "Con invitation / Einladung", $"Open Con to request access.\nÖffne Con, um Zugriff zu beantragen.\n\n{link}");
        await client.SendMailAsync(message);
    }

    public async Task<bool> StartRotation(Guid owner, Guid share, StartShareRotation request)
    {
        if (request.Id == Guid.Empty || !IsKeyEnvelope(request.OwnerKey) || (request.KeyProof != null && !ValidProof(request.KeyProof))) throw Invalid();
        await store.IndexInvite(request.Id, owner);
        return await Change(owner, state =>
        {
            var grant = state.Grants.GetValueOrDefault(share) ?? throw Missing();
            if (grant.Status != "active") throw Denied();
            foreach (var previous in state.Rotations.Values.Where(rotation => rotation.Share == share).ToList())
            {
                state.Rotations.Remove(previous.Id);
                state.AccountKeys.Remove(previous.Id);
            }
            state.Rotations[request.Id] = new ShareRotation { Id = request.Id, Share = share, ExpiresAt = clock.GetUtcNow().AddHours(1), KeyProof = request.KeyProof };
            state.AccountKeys[request.Id] = request.OwnerKey;
            return true;
        });
    }

    public Task<bool> CompleteRotation(Guid owner, Guid share, CompleteShareRotation request) => Change(owner, state =>
    {
        var grant = state.Grants.GetValueOrDefault(share) ?? throw Missing();
        if (grant.KeyId == request.Id && grant.Status == "active") return true;
        var rotation = state.Rotations.GetValueOrDefault(request.Id) ?? throw Missing();
        if (grant.Status != "active" || rotation.Share != share || !rotation.Requested || rotation.ExpiresAt <= clock.GetUtcNow()) throw Denied();
        var records = state.Records.Values.Where(record => !record.Deleted && record.Wraps.ContainsKey(share)).ToList();
        if (request.Wraps.Count != records.Count || records.Any(record =>
            !request.Wraps.TryGetValue(record.Id, out var wrap) || !IsKeyEnvelope(wrap))) throw Conflict();
        foreach (var record in records)
        {
            record.Wraps[share] = request.Wraps[record.Id];
            if (record.Kind != "comment") record.RotateKey = true;
        }
        state.AccountKeys.Remove(grant.KeyId ?? grant.Id);
        grant.KeyId = rotation.Id;
        grant.Delivery = "link";
        state.Rotations.Remove(rotation.Id);
        return true;
    });

    public async Task<object> Preview(Guid invite, Guid actor, string? email)
    {
        var owner = await store.FindInvite(invite) ?? throw Missing();
        var state = await store.GetState(owner);
        var rotation = state.Rotations.GetValueOrDefault(invite);
        var grant = state.Grants.GetValueOrDefault(rotation?.Share ?? invite) ?? throw Missing();
        if (rotation != null && (rotation.ExpiresAt <= clock.GetUtcNow() || grant.Status != "active" || grant.Recipient != actor)) throw Missing();
        if (owner == actor || !IsOpen(grant, clock.GetUtcNow()) || (grant.Recipient != null && grant.Recipient != actor)) throw Missing();
        return new
        {
            OwnerId = owner, grant.OwnerName, grant.Id, grant.Permission, grant.Delivery, grant.Status,
            Email = email, EmailMatches = grant.ExpectedEmail == null || string.Equals(grant.ExpectedEmail, email, StringComparison.OrdinalIgnoreCase),
            PremiumNotice = rotation == null && grant.PremiumNotice, IsRotation = rotation != null
        };
    }

    public async Task Request(Guid invite, Guid actor, string? email, string? name, RequestShareAccess request)
    {
        var owner = await store.FindInvite(invite) ?? throw Missing();
        if (owner == actor || !ValidEmail(email)) throw new SharingException(403, "verified_email_required");
        if (!IsKeyEnvelope(request.AccountKey)) throw Invalid();
        var snapshot = await store.GetState(owner);
        var pendingRotation = snapshot.Rotations.GetValueOrDefault(invite);
        if (pendingRotation != null)
        {
            var original = snapshot.Grants.GetValueOrDefault(pendingRotation.Share) ?? throw Missing();
            if (pendingRotation.ExpiresAt <= clock.GetUtcNow() || original.Status != "active" || original.Recipient != actor ||
                !string.Equals(original.RecipientEmail, email, StringComparison.OrdinalIgnoreCase)) throw Denied();
            VerifyProof(pendingRotation.KeyProof, request.KeyProof);
        }
        else
        {
            var pending = snapshot.Grants.GetValueOrDefault(invite) ?? throw Missing();
            if (!IsOpen(pending, clock.GetUtcNow()) || (pending.Recipient != null && pending.Recipient != actor)) throw Missing();
            if (pending.ExpectedEmail != null && !string.Equals(pending.ExpectedEmail, email, StringComparison.OrdinalIgnoreCase))
                throw new SharingException(403, "share_email_mismatch");
            VerifyProof(pending.KeyProof, request.KeyProof);
        }
        await store.IndexRecipient(actor, owner);
        // Store the recipient's account-encrypted key in their personal sharing metadata first.
        await Change(actor, state =>
        {
            state.AccountKeys.TryAdd(invite, request.AccountKey);
            return true;
        });
        await Change(owner, state =>
        {
            if (state.Rotations.TryGetValue(invite, out var rotation))
            {
                var original = state.Grants.GetValueOrDefault(rotation.Share) ?? throw Missing();
                if (rotation.ExpiresAt <= clock.GetUtcNow() || original.Status != "active" || original.Recipient != actor ||
                    !string.Equals(original.RecipientEmail, email, StringComparison.OrdinalIgnoreCase)) throw Denied();
                VerifyProof(rotation.KeyProof, request.KeyProof);
                rotation.Requested = true;
                return true;
            }
            var grant = state.Grants.GetValueOrDefault(invite) ?? throw Missing();
            if (!IsOpen(grant, clock.GetUtcNow()) || (grant.Recipient != null && grant.Recipient != actor)) throw Missing();
            if (grant.ExpectedEmail != null && !string.Equals(grant.ExpectedEmail, email, StringComparison.OrdinalIgnoreCase))
                throw new SharingException(403, "share_email_mismatch");
            if (state.Grants.Values.Any(other => other.Id != invite && other.Recipient == actor && IsOpen(other, clock.GetUtcNow())))
                throw Conflict("share_already_exists");
            VerifyProof(grant.KeyProof, request.KeyProof);
            if (grant.Status == "invited")
            {
                grant.Recipient = actor;
                grant.RecipientEmail = email;
                grant.RecipientName = name;
                grant.Status = "requested";
            }
            if (grant.PremiumNotice)
            {
                grant.NoticeShownAt ??= clock.GetUtcNow();
                if (request.WouldSponsor) grant.WouldSponsor = true;
            }
            return true;
        });
    }

    public Task<bool> Approve(Guid actor, Guid invite) => Change(actor, state =>
    {
        var grant = state.Grants.GetValueOrDefault(invite) ?? throw Missing();
        if (grant.Status == "active") return true;
        if (grant.Status != "requested" || grant.ExpiresAt <= clock.GetUtcNow()) throw Missing();
        grant.Status = "active";
        return true;
    });

    public Task<bool> Permission(Guid actor, Guid invite, string permission) => Change(actor, state =>
    {
        if (!IsPermission(permission)) throw Invalid();
        var grant = state.Grants.GetValueOrDefault(invite) ?? throw Missing();
        if (!IsOpen(grant, clock.GetUtcNow())) throw Missing();
        grant.Permission = permission;
        return true;
    });

    public Task<bool> Notice(Guid actor, Guid owner, Guid invite, bool wouldSponsor) => Change(owner, state =>
    {
        var grant = state.Grants.GetValueOrDefault(invite) ?? throw Missing();
        if (actor != owner && actor != grant.Recipient) throw Missing();
        if (!grant.PremiumNotice) return false;
        grant.NoticeShownAt ??= clock.GetUtcNow();
        if (actor == grant.Recipient && wouldSponsor) grant.WouldSponsor = true;
        return true;
    });

    public Task<bool> Revoke(Guid actor, Guid owner, Guid invite) => Change(owner, state =>
    {
        var grant = state.Grants.GetValueOrDefault(invite) ?? throw Missing();
        if (actor != owner && actor != grant.Recipient) throw Missing();
        grant.Status = "revoked";
        foreach (var record in state.Records.Values)
        {
            if (record.ContributionShare == invite) continue;
            if (record.Wraps.Remove(invite)) record.RotateKey = true;
        }
        return true;
    });

    public Task<bool> Retain(Guid owner, Guid invite, RetainSharedContributions request) => Change(owner, state =>
    {
        var grant = state.Grants.GetValueOrDefault(invite) ?? throw Missing();
        if (grant.Status != "revoked") throw Denied();
        var contributed = state.Records.Values.Where(record => !record.Deleted && record.ContributionShare == invite).ToList();
        foreach (var record in contributed)
        {
            if (record.RetainedOwnerEnvelope != null) continue;
            if (!request.Keys.TryGetValue(record.Id, out var key) || !IsKeyEnvelope(key)) throw Invalid();
            record.RetainedOwnerEnvelope = key;
            record.Wraps.Remove(invite);
        }
        state.AccountKeys.Remove(invite);
        if (grant.KeyId is { } keyId) state.AccountKeys.Remove(keyId);
        return true;
    });

    public async Task<object> GetShares(Guid actor)
    {
        var own = await store.GetState(actor);
        var incoming = new List<object>();
        var accessibleKeys = new Dictionary<Guid, string>(own.AccountKeys);
        foreach (var owner in await store.FindOwners(actor))
        {
            var state = await store.GetState(owner);
            foreach (var grant in state.Grants.Values.Where(g => g.Recipient == actor))
            {
                incoming.Add(new { OwnerId = owner, grant.OwnerName, grant.Id, grant.Permission, grant.Status, grant.Delivery, grant.KeyId });
                if (grant.Status != "revoked") continue;
                accessibleKeys.Remove(grant.Id);
                if (grant.KeyId is { } keyId) accessibleKeys.Remove(keyId);
            }
        }
        var now = clock.GetUtcNow();
        return new
        {
            Outgoing = own.Grants.Values.Select(g => new
            {
                g.Id, g.Recipient, g.RecipientEmail, g.RecipientName, g.ExpectedEmail, g.Permission,
                Status = IsOpen(g, now) || g.Status == "revoked" ? g.Status : "expired",
                g.Delivery, g.PremiumNotice, g.ExpiresAt, g.KeyId,
                Rotation = own.Rotations.Values.FirstOrDefault(rotation => rotation.Share == g.Id && rotation.ExpiresAt > now)
            }),
            Incoming = incoming,
            Keys = accessibleKeys,
            own.Preferences, own.PreferencesRevision,
            PendingCount = own.Grants.Values.Count(g => IsOpen(g, now)),
            EmailAvailable = !string.IsNullOrEmpty(configuration["Sharing:Smtp:Host"])
        };
    }

    public Task<long> Preferences(Guid actor, SharePreferences request) => Change(actor, state =>
    {
        if (request.Envelope is not { Length: > 0 and <= 262144 }) throw Invalid();
        if (request.BaseRevision != state.PreferencesRevision) throw Conflict("share_preferences_conflict");
        state.Preferences = request.Envelope;
        return ++state.PreferencesRevision;
    });

    private static SharingGrant? ReaderGrant(SharingState state, SharedRecord record, Guid actor) =>
        state.Grants.Values.FirstOrDefault(g => g.Recipient == actor && g.Status == "active" && record.Wraps.ContainsKey(g.Id));

    private static bool CanRead(SharingState state, SharedRecord record, Guid owner, Guid actor) =>
        !record.Deleted && (owner == actor || record.Author == actor && record.Kind != "comment" ||
            (record.Kind == "comment"
                ? record.ParentId is { } parent && state.Records.TryGetValue(parent, out var story) && CanRead(state, story, owner, actor)
                : ReaderGrant(state, record, actor) != null));

    private static object RecordHeader(SharedRecord record, SharingState state, Guid owner, Guid actor)
    {
        var story = record.Kind == "comment" && record.ParentId is { } parent ? state.Records[parent] : record;
        var grant = ReaderGrant(state, story, actor);
        var wraps = actor == owner ? record.Wraps : record.Wraps
            .Where(item => item.Key == grant?.Id || item.Key == record.ContributionShare && record.Author == actor)
            .ToDictionary(item => item.Key, item => item.Value);
        return new
        {
            OwnerId = owner, record.Id, record.Author, record.AuthorName, record.Kind, record.ParentId, record.ContributionShare,
            record.Revision, record.KeyVersion, record.RotateKey, record.Deleted, record.Files, Wraps = wraps,
            AuthorEnvelope = (record.Kind == "comment" ? actor == owner : record.Author == actor)
                ? record.AuthorEnvelope : actor == owner ? record.RetainedOwnerEnvelope : null,
            Permission = record.Author == actor || owner == actor ? "edit" : grant?.Permission ?? "view"
        };
    }

    public async Task<IReadOnlyList<object>> Records(Guid actor) => (await ReadRecordUpdates(actor, new())).Records;

    public Task<(Dictionary<Guid, long> Generations, List<object> Records)> RecordUpdates(Guid actor, SharedRecordUpdates request) =>
        ReadRecordUpdates(actor, request.Known);

    private async Task<(Dictionary<Guid, long> Generations, List<object> Records)> ReadRecordUpdates(Guid actor, Dictionary<Guid, long> known)
    {
        var result = new List<object>();
        var generations = new Dictionary<Guid, long>();
        var owners = await store.FindOwners(actor);
        foreach (var owner in owners.Append(actor).Distinct())
        {
            var state = await store.GetState(owner);
            generations[owner] = state.Generation;
            if (known.TryGetValue(owner, out var previous) && previous == state.Generation) continue;
            result.AddRange(state.Records.Values.Where(r => CanRead(state, r, owner, actor) || r.Deleted && r.Author == actor)
                .Select(r => RecordHeader(r, state, owner, actor)));
        }
        return (generations, result);
    }

    public async Task<object> Record(Guid actor, Guid owner, Guid id)
    {
        var state = await store.GetState(owner);
        if (!state.Records.TryGetValue(id, out var record) || !CanRead(state, record, owner, actor)) throw Missing();
        var ciphertext = await store.GetPayload(owner, record.Payload) ?? throw Missing();
        return new { Header = RecordHeader(record, state, owner, actor), Ciphertext = ciphertext };
    }

    public async Task<long> Write(Guid actor, Guid owner, WriteSharedRecord request, string? authorName = null)
    {
        if (request.Id == Guid.Empty || request.KeyVersion < 1 || request.Kind is not ("story" or "person" or "place" or "perspective" or "comment") ||
            request.Ciphertext == null || request.Ciphertext.Length > MaxCiphertext || (!request.Deleted && request.Ciphertext.Length < 40) ||
            (request.Wraps != null && (request.Wraps.Count > MaxRecipients || request.Wraps.Values.Any(value => !IsKeyEnvelope(value)))))
            throw Invalid();
        var payload = Guid.NewGuid();
        for (var attempt = 0; attempt < 16; attempt++)
        {
            var state = await store.GetState(owner);
            var record = PrepareWrite(state, actor, owner, request, authorName);
            ApplyCommentWraps(state, actor, owner, record, request.CommentWraps);
            PublishFiles(state, record, state.Records.GetValueOrDefault(record.Id));
            if (attempt == 0) await store.PutPayload(owner, payload, request.Ciphertext);
            record.Payload = payload;
            state.Records[record.Id] = record;
            state.Generation++;
            if (await store.TrySave(owner, state)) return record.Revision;
        }
        throw Conflict();
    }

    private void PublishFiles(SharingState state, SharedRecord record, SharedRecord? previous)
    {
        foreach (var (file, manifest) in record.Files)
        {
            if (previous?.Files.GetValueOrDefault(file) == manifest) continue;
            if (!state.PendingFiles.TryGetValue(manifest.Upload, out var pending) || pending.ExpiresAt <= clock.GetUtcNow() ||
                pending.Story != record.Id || pending.File != file || pending.Size != manifest.Size ||
                SharingFiles.ChunkCount(pending.Size) != manifest.Chunks) throw Invalid();
            state.PendingFiles.Remove(manifest.Upload);
        }
    }

    private static void ApplyCommentWraps(SharingState state, Guid actor, Guid owner, SharedRecord story,
        Dictionary<Guid, Dictionary<Guid, string>>? additions)
    {
        if (additions is null || additions.Count == 0) return;
        if (actor != owner || story.Kind != "story" || story.ContributionShare != null) throw Denied();
        foreach (var (id, wraps) in additions)
        {
            var comment = state.Records.GetValueOrDefault(id);
            if (comment?.Kind != "comment" || comment.ParentId != story.Id ||
                wraps.Any(item => !story.Wraps.ContainsKey(item.Key) || !IsKeyEnvelope(item.Value))) throw Invalid();
            foreach (var wrap in wraps) comment.Wraps[wrap.Key] = wrap.Value;
        }
    }

    private static SharedRecord PrepareWrite(SharingState state, Guid actor, Guid owner, WriteSharedRecord request, string? authorName)
    {
        var existing = state.Records.GetValueOrDefault(request.Id);
        var parent = request.ParentId is { } parentId ? state.Records.GetValueOrDefault(parentId) : null;
        if (request.ParentId.HasValue && (parent?.Kind != "story" || parent.Deleted)) throw Missing();
        if (existing != null)
        {
            if (existing.Author != actor && !CanRead(state, existing, owner, actor)) throw Missing();
            if (existing.Kind != request.Kind || existing.ParentId != request.ParentId ||
                existing.ContributionShare != request.ContributionShare || existing.Kind == "comment") throw Denied();
            if (request.Deleted && existing.Author != actor) throw Denied();
            if (!request.Deleted && existing.ContributionShare is { } previousPair &&
                state.Grants.GetValueOrDefault(previousPair)?.Status != "active") throw Denied();
            if (existing.Author != actor && (existing.Kind != "story" || ReaderGrant(state, existing, actor)?.Permission != "edit")) throw Denied();
        }
        else if (actor != owner || request.Kind == "comment")
        {
            if (request.Kind == "comment")
            {
                if (parent == null || (actor != owner && ReaderGrant(state, parent, actor)?.Permission is not ("contribute" or "edit"))) throw Denied();
            }
            else if (request.Kind is not ("story" or "perspective") || request.ContributionShare is not { } pair ||
                !state.Grants.TryGetValue(pair, out var contributionGrant) || contributionGrant.Recipient != actor ||
                contributionGrant.Status != "active" || contributionGrant.Permission is not ("contribute" or "edit") ||
                (parent != null && !CanRead(state, parent, owner, actor))) throw Denied();
        }
        else if (request.ContributionShare != null || request.Kind == "perspective" || request.ParentId != null) throw Invalid();

        if ((existing?.Revision ?? 0) != request.BaseRevision) throw Conflict("share_revision_conflict");
        if (!request.Deleted && existing?.RotateKey == true && (actor != existing.Author || request.KeyVersion != existing.KeyVersion + 1))
            throw Conflict("share_rotation_required");
        if (existing != null && (request.KeyVersion < existing.KeyVersion || request.KeyVersion > existing.KeyVersion + 1)) throw Invalid();
        if (existing != null && actor != existing.Author && request.KeyVersion != existing.KeyVersion) throw Denied();
        if (request.Kind == "comment" && (parent!.RotateKey || request.KeyVersion != parent.KeyVersion)) throw Conflict("share_rotation_required");
        if (existing == null && request.Kind != "comment" && request.KeyVersion != 1) throw Invalid();

        var wraps = existing?.Wraps ?? parent?.Wraps ?? new Dictionary<Guid, string>();
        if (request.Wraps != null)
        {
            if (existing != null && existing.Author != actor || request.Kind == "comment") throw Denied();
            if (request.ContributionShare != null)
            {
                if (request.Wraps.Count != 1 || !request.Wraps.ContainsKey(request.ContributionShare.Value)) throw Denied();
            }
            else if (actor != owner || request.Wraps.Keys.Any(id => !state.Grants.TryGetValue(id, out var grant) || grant.Status != "active")) throw Denied();
            wraps = request.Wraps;
        }
        if (existing == null && request.ContributionShare != null && request.Wraps == null) throw Invalid();
        if (existing != null && request.KeyVersion != existing.KeyVersion && request.Wraps == null) throw Invalid();
        if (!request.Deleted && existing != null && request.Wraps != null && existing.Wraps.Keys.Except(wraps.Keys).Any() &&
            request.KeyVersion != existing.KeyVersion + 1) throw Conflict("share_rotation_required");
        var author = existing?.Author ?? actor;
        var envelope = request.AuthorEnvelope ?? existing?.AuthorEnvelope ?? parent?.AuthorEnvelope ?? "";
        if (request.AuthorEnvelope != null && actor != author) throw Denied();
        if (request.Kind != "comment" && !IsKeyEnvelope(envelope)) throw Invalid();
        var files = request.Files ?? existing?.Files ?? new Dictionary<Guid, SharedFile>();
        if (request.Files != null && (owner != actor || author != actor || request.Kind != "story" ||
            request.Files.Count > 100 || request.Files.Any(file => file.Key == Guid.Empty || file.Value.Upload == Guid.Empty ||
            file.Value.Chunks is < 1 or > SharingFiles.MaxChunks || file.Value.Size <= 0 ||
            file.Value.Size > (long)SharingFiles.ChunkSize * file.Value.Chunks))) throw Invalid();
        var size = request.Deleted ? 0 : request.Ciphertext.Length + files.Values.Sum(file => file.Size);
        if (state.Records.Values.Where(r => r.Author == author && r.Id != request.Id).Sum(r => r.Size) + size > Quota)
            throw Conflict("share_storage_limit");
        return new SharedRecord
        {
            Id = request.Id, Author = author, AuthorName = existing == null ? authorName : existing.AuthorName, Kind = request.Kind, ParentId = request.ParentId,
            ContributionShare = request.ContributionShare, Revision = request.BaseRevision + 1,
            KeyVersion = request.KeyVersion, AuthorEnvelope = envelope, RetainedOwnerEnvelope = existing?.RetainedOwnerEnvelope,
            Wraps = new Dictionary<Guid, string>(wraps),
            Size = size, Deleted = request.Deleted, Files = files
        };
    }
}
