# Sharing and sync plan

## Goal

The main purpose is that one person shares their stories with other people:

1. **Others can read them.** A shares stories with B so that B can look through them.
2. **Others can add what they know.** B can comment, add stories of their own, and, if A allows it, correct A’s stories. B’s additions sync back to A.

Phase 1 builds exactly this: one owner sharing with up to 49 people. Phase 2 adds **groups**, where several people share with each other in one place. Phase 2 reuses the invitations, permissions, and Premium rules from phase 1.

## Phase 1: sharing your stories

Everyone has **My collection** for the stories, people, and places they own. Each share connects the owner A with one recipient, for example A → B and A → C. Each share has its own permission and its own selection of stories. A can save a set of recipients, such as “Mom, Paul and Lea”, as a shortcut for picking them, but the shares stay separate.

What each person sees when A shares with B and with C:

| Content | A | B | C |
| --- | --- | --- | --- |
| A’s story S, shared with B and C | ✓ | ✓ | ✓ |
| Comments on S, from anyone | ✓ | ✓ | ✓ |
| B’s corrections to S (with **Can edit**) | ✓ | ✓ | ✓ |
| A new story or perspective that B adds | ✓ | ✓ | – |
| A’s story shared only with B | ✓ | ✓ | – |

Comments belong to the story they are on, so everyone who can read S sees them with the commenter’s name. That is the only way B and C learn of each other. Neither can see A’s full list of recipients. A story that B adds belongs to B and is shared with A only. A cannot pass it on to C without B’s consent. New stories A shares later, including those caught by **Include future stories**, keep syncing to B and C.

## Choosing where a story goes

The story editor has a **Share with** field next to **Save**. It starts at **Only me** for a new story. The author can pick one or more people or a saved set of recipients. Every saved story shows who it is shared with and lets the author change that.

From a person’s profile, **Share person** starts with a preview of the profile fields being shared. The author can explicitly include related stories and recordings. Story previews also show which place details and attachments are included, so the author can review what recipients will see.

## Invite and approve

1. The sender signs in, picks the permission, and creates an invitation with **Copy link**, **Show QR code**, or **Send by email**. The link looks like `https://con.coflnet.com/invite/<id>#<secret>`. The part after `#` holds the key for this share. Browsers do not send it to the server, so the server never receives it (see Keys). The sender can optionally enter the recipient’s expected email address.
2. The recipient opens the link or scans the code, then signs in or creates an account. They also unlock sync with their sync password, or set one up if they have none, because the share key is stored encrypted under their account key. Con keeps the `#` part on the device during sign-in and resumes the invitation afterwards. If sign-up continues in another tab, for example from an email verification link, the secret is gone. Con then asks the recipient to open the invite link again. The accept screen shows the verified account email, and the recipient can confirm, switch accounts, or cancel. Story content becomes available only after approval.
3. Under **Settings → Sharing & sync → Pending requests**, the sender reviews the verified email, the selected stories, and the permission. When an expected email was entered, it must match before approval. Approval binds the share to the recipient’s Con account ID.
4. The recipient sees the shared stories under **Shared with me** and in the usual lists, with a **Shared** label and the author’s name. **Sharing & sync** shows pending, active, and revoked shares. Owners can change access there, and recipients can leave.

**Send by email** puts the same link, including the `#` part, into the email that Con sends. In that case the server does handle the key, which is acceptable because the server is trusted. If both people want a key the server has never seen, they can **re-key by QR code** later.

A share’s details show how its key arrived: **by link or QR code** or **by email**. **Verify** shows the same short safety code on both devices, for example `4821 0937 5512`. Matching codes prove that both devices hold the same key and that it was not replaced along the way. They do not prove that the server never saw it. Only a key that arrived by link, QR code, or **re-key by QR code** has stayed away from the server. Verifying is optional and never required.

## Contributions and sync permissions

| Permission | What the recipient can do |
| --- | --- |
| **Can view** | Read the shared stories and receive the owner’s updates. |
| **Can contribute** | Also comment on shared stories, and add stories and perspectives that sync back to the owner. This is the suggested default. |
| **Can edit shared stories** | Also correct the owner’s shared stories. These changes are visible to everyone the story is shared with. |

**Comment** adds a note to the owner’s story that all of its readers see. **Add a perspective** creates a story owned by the contributor, links it to the original, and shares it with the owner. **Add a story here** on a place creates an independent story with its own date and author, shared with the owner. If two editors change the same field offline, Con shows both versions for review. Edits to different fields merge automatically.

When a recipient leaves or is removed, their comments stay on the owner’s stories. The stories they contributed stay with the owner, unless the contributor deletes them.

## Bulk sharing and searches

**Sharing & sync → (person) → Manage shared stories** offers **All my stories**, **Share search results**, and **Pick stories**. All three open a preview checklist with the recipients, the number of selected stories, and any included recordings. The author can uncheck individual stories before applying the selection. Story search also offers **Share results with…** and opens the same preview.

For **Martin**, the results can include stories linked to Martin’s person record and stories mentioning Martin in the title or transcript. When several people have that name, the author can select a specific person for linked results. Each item shows why it matched, such as a linked person or a highlighted transcript excerpt.

Bulk sharing applies to the stories in the preview by default. **Include future stories** under **All my stories** and **Include future matches** under a search are explicit opt-ins. An active search is reevaluated as stories are added or edited. If a story stops matching, the rule stops granting access, though another rule or a manual share can still grant it. Rules run on the owner’s device, so future matches reach recipients only once one of the owner’s devices is online and has synced.

Unchecking a story from bulk sharing records an exclusion for that recipient. The exclusion takes precedence over every inclusion for that recipient, including a later **All my stories** selection. The author can remove an exclusion explicitly. The story’s access panel lists who has access and whether each share came from a manual selection or a rule.

## Phase 2: groups

A group, such as **Family**, lets several authors share with one another. The Family view brings together what each member has chosen to share with the group. A group has its own ID and admins. Admins invite, approve, and remove members, and other members can suggest invites. If two members invite the same account, Con shows one membership. A group holds at most 50 accounts. A shared entry keeps one identity, even when a reader receives it through a group and through a personal share. **Add story for Family** preselects the group in **Share with**.

## Premium

Sharing among up to **3 accounts** stays free. In phase 1, the accounts counted are the owner plus everyone they share with, including pending invitations. In phase 2, they are the members of a group. Later, going above 3 will need **one person in it with Premium**, and that one subscription covers everyone. The owner or any recipient can be that person. Contributions that sync back to the owner never count against the contributor.

| Plan | Price | First year for first-time subscribers (−50 %) |
| --- | --- | --- |
| Monthly | 2.99 €/month | 1.49 €/month for the first 12 months |
| Yearly | 20 €/year | 10 € for the first year |

“First-time” means the account has never had Premium. The server stores this, so cancelling and subscribing again does not repeat the discount.

### Free preview (now)

There is no payment yet, and sharing may grow to 50 accounts. Most users never see Premium. The note appears only when an invite, accept, or approval leaves more than 3 accounts and nobody in them has Premium. That covers the 4th account and every later one, in whatever order pending invitations are accepted. It is shown inline in the flow, never as a blocking dialog, and only to two people:

1. **The person adding the account**, in the invite dialog and on the approval screen for that request.
2. **The invited person**, on the accept screen. They also get the option **I’d cover Premium for everyone here**. Someone who wants to join may be more willing to pay than the person who invited them.

Existing recipients, sharing with 3 or fewer accounts, Settings, global search, and the search aliases never show the note. It disappears once someone involved has Premium.

| | English | German |
| --- | --- | --- |
| Note | Free for now. In a few months, when more than 3 people share, one of them will need Premium (2.99 €/month or 20 €/year, 50 % off the first year). One subscription covers everyone. | Aktuell kostenlos. Wenn mehr als 3 Personen teilen, braucht in einigen Monaten eine davon Premium (2,99 €/Monat oder 20 €/Jahr, im ersten Jahr 50 % günstiger). Ein Abo gilt für alle. |
| Invitee option | I’d cover Premium for everyone here | Ich würde Premium für alle hier übernehmen |

The server records when the note was first shown and who chose **I’d cover Premium**. These counts measure demand, and volunteers are asked first once payment exists.

### After payment launches

- **Preview sharing stays free for a while.** Every owner or group already above 3 accounts at launch stays free for a grace period, proposed as 6 months. The accounts it had at launch stay free for that whole period. Adding more accounts after launch follows the normal rules.
- Before a grace period ends, the people affected get at least 30 days’ notice in the app.
- Without Premium, nothing is lost and nothing is blocked for existing people. Content is never hidden or deleted because of billing. This also applies after a grace period ends, a subscription lapses, or the payer leaves, with a further 14-day grace in the last two cases. Invitations can still be sent and accepted. An invitation that takes the count above 3 completes once anyone involved, including the person joining, has Premium. The accept screen offers the subscription right there.
- Entitlements live on the server and are fed by store notifications. Android uses Google Play Billing, iOS uses StoreKit if Con ships there, and the web uses a merchant of record such as Paddle so EU VAT is handled. Prices include VAT. The server’s count is authoritative. The client only explains it.

## Finding sharing and sync

Add a Settings search field and use the same localized destinations and aliases in global search. Results are discoverable before sign-in and open the relevant destination directly.

| Destination | Search aliases |
| --- | --- |
| **Sharing & sync** / **Teilen & synchronisieren** | Teilen, Freigabe, Zugriff, Einladung, QR-Code, share, sharing, access, invite |
| **Sync now** / **Jetzt synchronisieren** | Sync, syncing, Synchronisierung, synchronisieren, abgleichen |

A search for **sync** can surface both destinations so the user can choose between managing sharing and running a sync.

## Implementation outline

### Trust model

The server is trusted to enforce permissions and to deliver email invitations. It is not trusted to read content. Content is encrypted on the device, and link and QR invitations keep the share key away from the server. One limit applies to the web app: its code comes from the same server, so a server that was compromised could serve code that reads the `#` part. The optional safety-code check and re-keying by QR code cover users who want more than this.

### Keys

- **One share key per share.** The invite secret in the `#` part is 32 random bytes. Both devices derive the share key K(A,B) from it with HKDF. Each side stores K(A,B) encrypted with its account key in its normal personal sync, so all its devices have it. Phase 1 needs no account key pairs.
- **One content key per shared record.** Today stories sync as `event_month` blobs, which pack a whole month and encrypt it with the owner’s password-derived key. A shared story, person, place, or recording becomes its own blob with a random content key (CEK). The CEK is wrapped once with each recipient’s share key. Private entries stay in monthly packs. Sharing an entry moves it out of its pack.
- **Cost at 50 accounts.** 2,000 shared stories × 49 recipients is about 100,000 wraps of roughly 60 bytes, or about 6 MB on the server. Each recipient downloads only their own share, about 120 KB. A new recipient with **All my stories** costs the owner’s device one wrap per story.
- **Comments** are encrypted with the CEK the story had when the comment was written, and each comment records which CEK version that was. Readers keep earlier CEK versions of the stories they can still read, so older comments stay readable after a rotation. **Contributions** get their own CEK, wrapped only with K(A,B), so only A and B can read them.
- **Revocation.** Removing B deletes B’s wraps and access on the server. B’s device discards K(A,B). Before A’s device discards it, it re-wraps the CEKs of B’s contributions under A’s account key, so A keeps them readable. The owner’s device gives each affected story a new CEK on its next edit, so later versions are unreadable to B. The access screen explains that B keeps what they already downloaded or exported.
- **Safety code.** The code is a short hash of K(A,B) and both account IDs. **Re-key by QR code** creates a new invite secret face to face and re-wraps that share’s CEKs. Email invitations are the case where this matters.
- **The fragment on the device.** Before an OIDC redirect, the `#` secret goes into session storage, and it is deleted once the invitation is redeemed. It must never appear in a query string, log, analytics event, or `Referer` header. Invite IDs are random, expire, and are rate-limited. Each acceptance still needs the owner’s approval, so a link that is forwarded grants nothing on its own.
- **Phase 2 groups** need account key pairs (X25519). Each group key per epoch is wrapped for every member. A new epoch starts at every join or removal, so a new member reads earlier stories only once their authors extend them.

### Server

- **Permissions on the server.** Grants (record → account, permission) are stored as plaintext metadata. The server checks them on every read, download, upload, comment, and edit. Read access alone already gives the CEK, so cryptography cannot tell **Can view** from **Can edit**.
- **Problems in the existing sync to fix first.** `GetUpdatesAsync` reads a user’s whole `sync_entries` partition and filters it in memory. Versions are server wall-clock milliseconds, which can collide or go backwards across API replicas, so a client’s cursor can skip an entry. The `ExpectedVersion` check is a read followed by a separate write, so two writes can race.
- **An inbox for each recipient.** A blob is stored once. When a shared record changes, the server adds a small index row to the inbox of every account that can read it, at most 50. Inboxes are partitioned by (account, month) and ordered by timeuuid. Clients re-read a short overlap window, about 5 minutes, and apply changes idempotently by (record, revision), so entries that arrive out of order are not missed.
- **Revisions and merging.** A write to a shared record is a lightweight transaction (LWT): `IF revision = base`. The server cannot merge ciphertext, so each record stores per-field values and its base revision, and the client does a three-way merge. If the same field changed on both sides, both versions are kept for review.
- **Limits in one LWT.** The 50-account cap and the 3-account Premium count are checked in the same LWT that adds an invitation or grant. An LWT works within one partition, so the recipient list and its counter are partitioned by owner (by group in phase 2).
- **Email delivery is missing.** The backend has no mail service yet, so **Send by email** needs one, such as an SMTP relay or a transactional mail provider. Link and QR invitations do not depend on it. During the free preview, only the 50-account cap rejects a request. The 3-account check just returns a flag that shows the note.
- **Storage.** At the October 2026 handoff, production ran with S3 disabled, and only recordings had a blob-transfer path. Shared photos and other attachments need the same path, and S3 must be enabled before recordings are shared. Shared blobs count against their author’s quota (default 100 MB), and a contributor’s stories count against the contributor. Downloads by up to 49 recipients create egress, so use chunked downloads with ranges and cache them on the device.

## Cross-check scenarios

- [ ] A shares S with B and C (**Can contribute**). B comments on S and adds a perspective. C sees B’s comment but not the perspective. A sees both.
- [ ] A shares **All my stories** with **Include future stories**. A records a new story offline, and it reaches B and C after A’s next sync.
- [ ] A link invitation is redeemed through sign-in. The `#` secret survives the OIDC redirect, and no server request, log, or `Referer` header contains it.
- [ ] An email invitation works the same way. Afterwards, A and B compare safety codes, re-key by QR code, and the codes change and still match.
- [ ] A shares with B, C, and D. The invitation to D takes the count to 4, so the Premium note appears in that invite dialog, on D’s accept screen, and on the approval. It appears again for a 5th person, and never for B, C, or after someone has Premium.
- [ ] D chooses **I’d cover Premium for everyone here**. The choice is recorded, nothing is charged, and D’s access works as for the others.
- [ ] A shares with 49 people. A 50th invitation is refused by the server, even when it is sent from two devices at the same moment.
- [ ] A removes one of 49 recipients. Their wraps are deleted, A’s next edit uses a new CEK, and the other 48 keep syncing without missing an entry. Comments written before the rotation stay readable. A can still read the stories the removed recipient contributed.
- [ ] Preview sharing that was above 3 at payment launch stays free during the grace period. A new account added after launch shows the Premium path.
- [ ] A and E both share with C. C sees both under **Shared with me**, each with its own permission.
- [ ] A shares **All my stories** and excludes one. The exclusion still applies after a second bulk share or a matching search rule.
- [ ] A **Martin** search distinguishes a linked person from a transcript mention. The author reviews the results and chooses whether future matches are included.
- [ ] Two editors change the same field offline. Both versions appear for review when they reconnect.
- [ ] **Teilen**, **Zugriff**, and **syncing** surface the expected destinations in global search and Settings search.

## Open questions

- How long should the preview grace period be? This plan proposes 6 months.
- One subscription covers every share or group the subscriber is part of. Someone could also stay under the limit with several owners or groups of 3. Is that acceptable?
- With B’s consent, may A share B’s contribution with C, for example through **Ask B to share with C**?
