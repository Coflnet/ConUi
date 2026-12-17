namespace RelationshipManager.Api.Models;

public class SharingState
{
    public long Generation { get; set; }
    public Dictionary<Guid, SharingGrant> Grants { get; set; } = [];
    public Dictionary<Guid, SharedRecord> Records { get; set; } = [];
    public Dictionary<Guid, string> AccountKeys { get; set; } = [];
    public string? Preferences { get; set; }
    public long PreferencesRevision { get; set; }
    public Dictionary<Guid, ShareRotation> Rotations { get; set; } = [];
    public Dictionary<Guid, PendingSharedFile> PendingFiles { get; set; } = [];
}

public class SharingGrant
{
    public Guid Id { get; set; }
    public Guid? Recipient { get; set; }
    public string? ExpectedEmail { get; set; }
    public string? RecipientEmail { get; set; }
    public string? RecipientName { get; set; }
    public string? OwnerName { get; set; }
    public string Permission { get; set; } = "contribute";
    public string Status { get; set; } = "invited";
    public string Delivery { get; set; } = "link";
    public DateTimeOffset ExpiresAt { get; set; }
    public bool PremiumNotice { get; set; }
    public DateTimeOffset? NoticeShownAt { get; set; }
    public bool WouldSponsor { get; set; }
    public Guid? KeyId { get; set; }
    public string? KeyProof { get; set; }
    public Guid? ReturnId { get; set; }
    public string? ReturnDelivery { get; set; }
    public Guid? ReturnFor { get; set; }
    public bool ShareBack { get; set; }
    public bool Collection => ReturnId.HasValue || ReturnFor.HasValue;
    public bool EmailDeliveryFailed { get; set; }
}

public class SharedRecord
{
    public Guid Id { get; set; }
    public Guid Author { get; set; }
    public string? AuthorName { get; set; }
    public string Kind { get; set; } = "story";
    public Guid? ParentId { get; set; }
    public Guid? ContributionShare { get; set; }
    public Guid Payload { get; set; }
    public long Revision { get; set; }
    public int KeyVersion { get; set; }
    public bool RotateKey { get; set; }
    public string AuthorEnvelope { get; set; } = "";
    public string? RetainedOwnerEnvelope { get; set; }
    public Dictionary<Guid, string> Wraps { get; set; } = [];
    public long Size { get; set; }
    public bool Deleted { get; set; }
    public Dictionary<Guid, SharedFile> Files { get; set; } = [];
}

public sealed class ShareRotation
{
    public Guid Id { get; set; }
    public Guid Share { get; set; }
    public DateTimeOffset ExpiresAt { get; set; }
    public bool Requested { get; set; }
    public string? KeyProof { get; set; }
}

public record RetainSharedContributions(Dictionary<Guid, string> Keys);
public record StartShareRotation(Guid Id, string OwnerKey, string? KeyProof = null);
public record CompleteShareRotation(Guid Id, Dictionary<Guid, string> Wraps);
public record CreateShareInvite(Guid Id, string Permission, string? ExpectedEmail, string OwnerKey, string? EmailSecret, string? KeyProof = null, string? ReturnAccountKey = null);
public record SetShareInviteEmail(string ExpectedEmail, string? EmailSecret = null);
public record RequestShareAccess(string AccountKey, bool WouldSponsor, string? KeyProof = null, string? ReturnAccountKey = null, bool ShareBack = false);
public record ChangeSharePermission(string Permission);
public record ShareNotice(bool WouldSponsor);
public record SharedRecordUpdates(Dictionary<Guid, long> Known);
public record SharePreferences(string Envelope, long BaseRevision);
public record SharedFile(Guid Upload, int Chunks, long Size, bool CollectionOnly = false, string? Metadata = null);
public record ReserveSharedFile(Guid Story, Guid File, Guid Upload, long Size);
public record PendingSharedFile(Guid Story, Guid File, long Size, DateTimeOffset ExpiresAt);
public record WriteSharedRecord(Guid Id, string Kind, Guid? ParentId, Guid? ContributionShare,
    long BaseRevision, int KeyVersion, string Ciphertext, string? AuthorEnvelope, Dictionary<Guid, string>? Wraps,
    bool Deleted = false, Dictionary<Guid, Dictionary<Guid, string>>? CommentWraps = null, Dictionary<Guid, SharedFile>? Files = null);
