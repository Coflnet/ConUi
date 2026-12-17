import '../screens/events/add_event_screen.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:uuid/uuid.dart';

import '../l10n/gen/app_localizations.dart';
import '../models/models.dart';
import '../services/auth_service.dart';
import '../services/sync_service.dart';
import '../widgets/account_required_dialog.dart';
import '../widgets/support_report.dart';
import '../widgets/sync_prompt.dart';
import 'invite_link.dart';
import 'pairing_screen.dart' deferred as pairing;
import 'qr_display.dart';
import 'qr_payload.dart';
import 'qr_scanner.dart' deferred as scanner;
import 'sharing_models.dart';
import 'sharing_service.dart';
import 'shared_file_view.dart';

String sharingPermission(AppLocalizations l10n, String permission) =>
    switch (permission) {
      'edit' => l10n.sharingContribute,
      'contribute' => l10n.sharingContribute,
      _ => l10n.sharingView,
    };

String? sharingError(AppLocalizations l10n, Object error) => switch (error) {
      SharingFailure(code: 'share_sign_in_required') => l10n.sessionExpired,
      SharingFailure(code: 'share_unlock_required') => l10n.sharingUnlock,
      SharingFailure(code: 'sync_key_conflict') => l10n.syncKeyChanged,
      SharingFailure(code: 'storage_unavailable') => l10n.syncStorageUnavailable,
      SharingFailure(code: 'share_own_invite') => l10n.qrSameAccount,
      SharingFailure(code: 'share_not_found') => l10n.qrInviteExpired,
      SharingFailure(code: 'qr_load') => l10n.qrLoadError,
      SharingFailure(code: 'share_capacity') => l10n.sharingTooMany,
      SharingFailure(code: 'verified_email_required') =>
        l10n.sharingVerifyEmail,
      SharingFailure(code: 'share_email_unavailable') =>
        l10n.sharingEmailUnavailable,
      SharingFailure(code: 'share_email_mismatch') => l10n.sharingEmailMismatch,
      SharingFailure(code: 'share_key_missing') => l10n.sharingOpenAgain,
      SharingFailure(code: 'share_rotation_required') =>
        l10n.sharingRotateRequired,
      _ => null,
    };

String _sharingReason(Object error) {
  if (error is TimeoutException) return 'share_timeout';
  if (error is SharingFailure &&
      RegExp(r'^share_http_[0-9]{3}$').hasMatch(error.code)) {
    return error.code;
  }
  return switch (error) {
    SharingFailure(code: 'share_sign_in_required') => 'share_http_401',
    SharingFailure(code: 'storage_unavailable') => 'storage_unavailable',
    SharingFailure(code: 'sync_key_conflict') => 'sync_key_conflict',
    SharingFailure(code: 'qr_load') => 'qr_load',
    _ => 'sharing_failed',
  };
}

void showSharingError(BuildContext context, Object error) {
  final l10n = AppLocalizations.of(context);
  final message = sharingError(l10n, error);
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(message ?? l10n.sharingFailed),
      action: message == null || error is SharingFailure && error.code == 'qr_load'
          ? SnackBarAction(
              label: l10n.supportReportTitle,
              onPressed: () {
                if (context.mounted) {
                  showSupportReport(context, operation: l10n.sharingTitle,
                      reason: _sharingReason(error));
                }
              })
          : null));
}

Future<bool> _unlockForSharing(BuildContext context) async {
  final sync = context.read<SyncService>();
  final account = sync.accountId;
  if (sync.isUnlocked) return true;
  return await syncWithPrompts(context, unlockOnly: true) &&
      context.mounted && (account == null || sync.accountId == account);
}

class SharingScreen extends StatefulWidget {
  final InviteLink? invite;
  const SharingScreen({super.key, this.invite});

  @override
  State<SharingScreen> createState() => _SharingScreenState();
}

class _SharingScreenState extends State<SharingScreen> {
  bool _busy = false;
  InviteLink? _invite;
  Map<String, dynamic>? _preview;
  Object? _error;
  VoidCallback? _retry;
  bool _sponsor = false;
  bool _shareBack = false;
  bool _requested = false;

  @override
  void initState() {
    super.initState();
    _invite = widget.invite;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_load());
    });
  }

  Future<void> _run(Future<void> Function() task,
      {VoidCallback? retry}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _retry = null;
    });
    try {
      await task();
    } catch (failure) {
      if (!mounted) return;
      var error = failure;
      if (error case SharingFailure(code: 'share_sign_in_required')) {
        final signedIn = await showAccountRequiredDialog(context,
            message: AppLocalizations.of(context).sessionExpired);
        if (!mounted) return;
        if (signedIn) {
          // Reload the current account, never replay a write after sign-in.
          try {
            await _refresh();
            return;
          } catch (refreshError) {
            error = refreshError;
          }
        }
      }
      if (mounted) {
        setState(() {
          _error = error;
          _retry = retry;
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _load() => _run(_refresh, retry: _load);

  Future<void> _refresh() async {
    final service = context.read<SharingService>();
    if (!service.auth.isAuthenticated) return;
    if (_invite != null) {
      _preview = null;
      final preview = await service.preview(_invite!.id);
      if (mounted) setState(() => _preview = preview);
    } else {
      final sync = service.sync;
      if (!sync.isUnlocked && !sync.isSyncing && !sync.needsEncryptionPassword) {
        await sync.prepareEncryption();
        if (sync.sessionExpired) {
          throw const SharingFailure('share_sign_in_required');
        }
      }
      await service.refresh();
    }
  }

  Future<void> _signIn({bool switchAccount = false}) async {
    final auth = context.read<AuthService>();
    if (switchAccount) await auth.logout();
    if (!mounted) return;
    if (await showAccountRequiredDialog(context) && mounted) await _load();
  }

  Future<void> _accept() async {
    final service = context.read<SharingService>();
    if (!await _unlockForSharing(context)) return;
    if (!mounted) return;
    await _run(() async {
      await service.requestAccess(_invite!,
          sponsor: _sponsor,
          collectionInvite: _preview?['canShareBack'] == true,
          shareBack: _preview?['canShareBack'] == true && _shareBack);
      if (mounted) {
        setState(() {
          _invite = null;
          _preview = null;
          _requested = true;
        });
      }
    });
  }

  Future<void> _pair([PairingCode? code]) async {
    final service = context.read<SharingService>();
    if (!service.auth.isAuthenticated &&
        !await showAccountRequiredDialog(context)) {
      return;
    }
    if (!mounted) return;
    if (code == null && !await _unlockForSharing(context)) return;
    try {
      await pairing.loadLibrary();
      if (mounted) await pairing.open(context, code);
    } catch (_) {
      if (mounted) showSharingError(context, const SharingFailure('qr_load'));
    }
  }

  Future<void> _scan() async {
    try {
      await scanner.loadLibrary();
      if (!mounted) return;
      final text = await scanner.scanQr(context);
      if (mounted && text != null) await _openCode(text);
    } catch (_) {
      if (mounted) showSharingError(context, const SharingFailure('qr_load'));
    }
  }

  Future<void> _openCode([String scanned = '']) async {
    final l10n = AppLocalizations.of(context);
    final text = scanned.isEmpty
        ? await sharingTextDialog(context, l10n.qrPaste, maxLines: 3)
        : scanned;
    if (!mounted || text == null) return;
    final code = QrPayload.parse(text, context.read<AuthService>().baseUrl);
    if (code is PairingCode) return _pair(code);
    if (code is! InvitationCode) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(l10n.qrUnknown)));
      return;
    }
    await Navigator.push(context,
        MaterialPageRoute<void>(builder: (_) => SharingScreen(invite: code.link)));
    if (mounted) await _load();
  }

  Future<void> _newInvite(SharingService service,
      {String email = '', bool sendEmail = false}) async {
    if (!await _unlockForSharing(context)) return;
    if (!mounted) return;
    final account = service.auth.userId;
    void retry() {
      if (service.auth.userId == account) {
        _newInvite(service, email: email, sendEmail: sendEmail);
      } else {
        _load();
      }
    }
    await _run(() => service.refresh(publish: false), retry: retry);
    if (!mounted || _error != null || service.auth.userId != account ||
        !service.sync.isUnlocked) {
      return;
    }
    final l10n = AppLocalizations.of(context);
    sendEmail = sendEmail && service.emailAvailable;
    final choice = await showDialog<bool>(
        context: context,
        builder: (context) => StatefulBuilder(
              builder: (context, update) => AlertDialog(
                scrollable: true,
                title: Text(l10n.sharingInvite),
                content: Column(mainAxisSize: MainAxisSize.min, children: [
                  Text(l10n.sharingCollectionInvite),
                  const SizedBox(height: 16),
                  TextFormField(
                      initialValue: email,
                      keyboardType: TextInputType.emailAddress,
                      decoration: InputDecoration(labelText: l10n.sharingEmail),
                      onChanged: (value) => update(() => email = value.trim())),
                  if (service.emailAvailable)
                    CheckboxListTile(
                        value: sendEmail,
                        onChanged: (value) => update(() => sendEmail = value!),
                        title: Text(l10n.sharingEmailInvite)),
                  if (service.pendingCount >= 2) Text(l10n.sharingPremiumNote),
                ]),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(context, false),
                      child: Text(l10n.commonCancel)),
                  FilledButton(
                      onPressed: sendEmail && email.isEmpty
                          ? null
                          : () => Navigator.pop(context, true),
                      child: Text(l10n.sharingInvite)),
                ],
              ),
            ));
    if (choice != true || !mounted || service.auth.userId != account) return;
    ShareGrant? grant;
    await _run(() async {
      final created = await service.invite(email.isEmpty ? null : email,
          sendEmail: sendEmail);
      grant = created.grant;
      if (!mounted) return;
      if (created.grant.data['emailDeliveryFailed'] == true) {
        showSharingError(
            context, const SharingFailure('share_email_unavailable'));
      }
      await _showInvite(l10n, created.uri);
    }, retry: retry);
    final invited = grant;
    if (!mounted || invited == null || service.auth.userId != account) return;
    await _run(() async {
      await service.refresh(publish: false);
      if (invited.premiumNotice) {
        await service.premiumNotice(service.userId, invited.id);
      }
      if (mounted) {
        await Navigator.push(
            context,
            MaterialPageRoute<void>(
                builder: (_) =>
                    ShareStorySelectionScreen(grant: invited)));
      }
    });
  }

  Future<void> _showInvite(AppLocalizations l10n, Uri uri) => showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
              title: Text(l10n.qrPerson),
              content: SingleChildScrollView(
                  child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(l10n.qrPersonHint),
                  QrDisplay(uri.toString()),
                  const SizedBox(height: 12),
                  SelectableText(uri.toString()),
                ],
              )),
              actions: [
                TextButton(
                    onPressed: () async {
                      await Clipboard.setData(
                          ClipboardData(text: uri.toString()));
                      if (context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(content: Text(l10n.sharingCopyDone)));
                      }
                    },
                    child: Text(l10n.sharingCopyLink)),
                TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: Text(l10n.commonClose)),
              ]));

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final service = context.watch<SharingService>();
    final authenticated = context.watch<AuthService>().isAuthenticated;
    final unlocked = context.watch<SyncService>().isUnlocked;
    final preview = _preview;
    return Scaffold(
        appBar: AppBar(
            title:
                Text(_invite == null ? l10n.sharingTitle : l10n.sharingAccept),
            actions: [
              IconButton(
                  tooltip: l10n.commonRetry,
                  icon: const Icon(Icons.refresh),
                  onPressed: _busy ? null : _load),
            ]),
        body: ListView(padding: const EdgeInsets.all(16), children: [
          if (_busy && ModalRoute.isCurrentOf(context) == true) const LinearProgressIndicator(),
          if (_error != null) _recovery(l10n),
          if (_requested) Text(l10n.sharingRequested),
          if (_invite == null) ...[
            ListTile(
                leading: const Icon(Icons.qr_code_scanner),
                title: Text(l10n.qrScan),
                onTap: _busy ? null : authenticated ? _scan : _signIn),
            ListTile(
                leading: const Icon(Icons.content_paste),
                title: Text(l10n.qrPaste),
                onTap: _busy ? null : authenticated ? _openCode : _signIn),
            const Divider(),
          ],
          if (!authenticated) ...[
            ListTile(
                leading: const Icon(Icons.login),
                title: Text(l10n.loginAccountButton),
                onTap: _busy ? null : _signIn),
          ] else if (_invite != null) ...[
            if (_error != null)
              TextButton(
                onPressed: () {
                  InviteLink.clear();
                  setState(() => _invite = null);
                  _load();
                },
                child: Text(l10n.sharingTitle)),
            if (_invite!.secret == null) Text(l10n.sharingOpenAgain),
            if (preview != null) ...[
              Text(l10n.sharingCheckEmail),
              ListTile(
                  leading: const Icon(Icons.verified_user_outlined),
                  title: Text(preview['email'] ?? l10n.sharingVerifyEmail),
                  subtitle:
                      Text(sharingPermission(l10n, preview['permission']))),
              TextButton(
                  onPressed: _busy ? null : () => _signIn(switchAccount: true),
                  child: Text(l10n.sharingSwitch)),
              if (preview['emailMatches'] != true)
                Text(l10n.sharingEmailMismatch),
              if (preview['canShareBack'] == true)
                CheckboxListTile(
                  value: _shareBack,
                  title: Text(l10n
                      .sharingBack(preview['ownerName'] ?? preview['ownerId'])),
                  subtitle: Text(l10n.sharingCollectionMedia),
                  onChanged: _busy
                      ? null
                      : (value) => setState(() => _shareBack = value!),
                ),
              if (preview['premiumNotice'] == true) ...[
                Text(l10n.sharingPremiumNote),
                CheckboxListTile(
                    value: _sponsor,
                    title: Text(l10n.sharingSponsor),
                    onChanged: (value) => setState(() => _sponsor = value!)),
              ],
              FilledButton(
                  onPressed: _busy ||
                          _invite!.secret == null ||
                          preview['emailMatches'] != true ||
                          preview['email'] == null
                      ? null
                      : _accept,
                  child: Text(l10n.sharingAccept)),
            ],
          ] else ...[
            ListTile(
                leading: const Icon(Icons.devices),
                title: Text(l10n.qrAdd),
                subtitle: Text(l10n.qrOwnOnly),
                onTap: _busy ? null : _pair),
            ListTile(
                leading: const Icon(Icons.person_add_alt_1),
                title: Text(l10n.qrPerson),
                subtitle: Text(l10n.qrPersonHint),
                onTap: _busy ? null : () => _newInvite(service)),
            const Divider(),
            if (!unlocked && _error == null)
              ListTile(
                  leading: const Icon(Icons.lock_open),
                  title: Text(l10n.sharingUnlock),
                  onTap: _busy ? null : () async {
                    if (await _unlockForSharing(context) && mounted) {
                      await _load();
                    }
                  }),
            if (service.outgoing
                .any((grant) => grant.status == 'requested')) ...[
              Text(l10n.sharingPending,
                  style: Theme.of(context).textTheme.titleMedium),
              for (final grant
                  in service.outgoing.where((g) => g.status == 'requested'))
                _grantTile(l10n, service, grant),
            ],
            if (service.outgoing.any((grant) => grant.status != 'requested'))
              Text(l10n.sharingOutgoing,
                  style: Theme.of(context).textTheme.titleMedium),
            for (final grant
                in service.outgoing.where((g) => g.status != 'requested'))
              _grantTile(l10n, service, grant),
            if (unlocked &&
                service.outgoing.where((g) => g.isActive).length > 1)
              ListTile(
                  title: Text(l10n.sharingSaveSet),
                  leading: const Icon(Icons.group_add_outlined),
                  onTap: () async {
                    final selected =
                        await chooseShareRecipients(context, service, {});
                    if (!context.mounted ||
                        selected == null ||
                        selected.isEmpty) {
                      return;
                    }
                    final name =
                        await sharingTextDialog(context, l10n.sharingSetName);
                    if (name != null) {
                      await _run(() => service.saveSet(name, selected));
                    }
                  }),
            if (service.incoming.isNotEmpty)
              Text(l10n.sharingIncoming,
                  style: Theme.of(context).textTheme.titleMedium),
            for (final grant in service.incoming)
              _grantTile(l10n, service, grant),
            for (final entry in service.entries.values.where((entry) =>
                entry.story != null &&
                (entry.author != service.userId ||
                    entry.contributionShare != null)))
              sharedStoryTile(context, entry),
            for (final entry in service.entries.values.where((entry) =>
                entry.person != null && entry.author != service.auth.userId))
              sharedPersonTile(context, entry),
          ],
        ]));
  }

  Widget _recovery(AppLocalizations l10n) {
    final error = _error!;
    final message = sharingError(l10n, error);
    final loading = _retry == _load;
    final code = error is SharingFailure ? error.code : null;
    final expired = code == 'share_sign_in_required';
    final locked = code == 'sync_key_conflict' || code == 'share_unlock_required';
    final operation = _invite != null ? l10n.sharingAccept
        : loading ? l10n.sharingRefresh
        : _retry != null ? l10n.sharingInvite : l10n.sharingTitle;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Semantics(
        liveRegion: true,
        child: Text(message ?? (loading && _invite == null
                ? l10n.sharingLoadFailed : l10n.sharingFailed),
            style: TextStyle(color: Theme.of(context).colorScheme.error)),
      ),
      if (message == null || expired || locked || code == 'storage_unavailable')
        Wrap(children: [
          if (expired)
            FilledButton(onPressed: _signIn, child: Text(l10n.loginAccountButton))
          else if (locked)
            FilledButton(onPressed: () async {
              if (await _unlockForSharing(context) && mounted) {
                (_retry ?? _load)();
              }
            }, child: Text(l10n.sharingUnlock))
          else
            FilledButton.icon(
                onPressed: _retry ?? _load,
                icon: const Icon(Icons.refresh),
                label: Text(_retry == null ? l10n.sharingRefresh : l10n.commonRetry)),
          supportReportButton(context, operation, _sharingReason(error)),
        ]),
    ]);
  }

  Widget _grantTile(
          AppLocalizations l10n, SharingService service, ShareGrant grant) =>
      ListTile(
        leading: Icon(grant.isActive ? Icons.group_outlined : Icons.schedule),
        title: Text(grant.name.isEmpty ? l10n.sharingInvite : grant.name),
        subtitle: Text(switch (grant.status) {
          'revoked' => l10n.sharingRevoked,
          'expired' => l10n.sharingExpired,
          'requested' || 'awaitingApproval' => l10n.sharingRequested,
          _ => sharingPermission(l10n, grant.permission),
        }),
        onTap: _busy ? null : () => _grantActions(l10n, service, grant),
      );

  Future<void> _grantActions(
      AppLocalizations l10n, SharingService service, ShareGrant grant) async {
    final outgoing = grant.owner == null;
    if (grant.premiumNotice && grant.status == 'requested') {
      unawaited(
          service.premiumNotice(service.userId, grant.id).catchError((_) {}));
    }
    final selection = service.selections[grant.id];
    final events = outgoing ? await service.db.getEvents() : <Event>[];
    if (!mounted) return;
    final action = await showDialog<String>(
        context: context,
        builder: (context) => SimpleDialog(
              title: Text(grant.name.isEmpty ? l10n.sharingInvite : grant.name),
              children: [
                if (!outgoing && grant.data['canShareBack'] == true)
                  SimpleDialogOption(
                      onPressed: () => Navigator.pop(context, 'shareBack'),
                      child: Text(l10n.sharingBack(grant.name))),
                if (grant.status == 'requested' && outgoing) ...[
                  Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(grant.data['recipientEmail'] ?? ''),
                            Text(sharingPermission(l10n, grant.permission)),
                            if (grant.data['shareBack'] == true)
                              Text(l10n.sharingReturnOffered),
                            if (grant.premiumNotice)
                              Text(l10n.sharingPremiumNote),
                            for (final story in events.where(
                                (story) => selection?.contains(story) == true))
                              Text(story.title),
                          ])),
                  SimpleDialogOption(
                      onPressed: () => Navigator.pop(context, 'approve'),
                      child: Text(l10n.sharingApprove)),
                ],
                if (outgoing &&
                    grant.status == 'invited' &&
                    service.sync.isUnlocked)
                  SimpleDialogOption(
                      onPressed: () => Navigator.pop(context, 'showLink'),
                      child: Text(l10n.sharingQr)),
                if (outgoing && !['revoked', 'expired'].contains(grant.status))
                  SimpleDialogOption(
                      onPressed: () => Navigator.pop(context, 'manage'),
                      child: Text(l10n.sharingManageStories)),
                if (outgoing && grant.isActive && !grant.collection)
                  for (final permission in ['view', 'contribute'])
                    SimpleDialogOption(
                        onPressed: () => Navigator.pop(context, permission),
                        child: Text(sharingPermission(l10n, permission))),
                if (outgoing && grant.isActive && service.sync.isUnlocked) ...[
                  SimpleDialogOption(
                      onPressed: () => Navigator.pop(context, 'rekey'),
                      child: Text(l10n.sharingRekey)),
                  if ((grant.data['rotation'] as Map?)?['requested'] == true)
                    SimpleDialogOption(
                        onPressed: () => Navigator.pop(context, 'finishRekey'),
                        child: Text(l10n.sharingFinishRekey)),
                ],
                if (grant.isActive && service.sync.isUnlocked)
                  SimpleDialogOption(
                      onPressed: () => Navigator.pop(context, 'verify'),
                      child: Text(l10n.sharingVerify)),
                if (grant.status != 'revoked')
                  SimpleDialogOption(
                      onPressed: () => Navigator.pop(context, 'revoke'),
                      child: Text(
                          outgoing ? l10n.sharingRevoke : l10n.sharingLeave)),
              ],
            ));
    if (!mounted || action == null) return;
    if (action == 'shareBack') {
      if (!await _unlockForSharing(context)) return;
      await _run(() => service.shareBack(grant));
    } else if (action == 'manage') {
      if (!await _unlockForSharing(context)) return;
      if (mounted) {
        await Navigator.push(
            context,
            MaterialPageRoute<void>(
                builder: (_) => ShareStorySelectionScreen(grant: grant)));
      }
    } else if (action == 'showLink') {
      await _run(() async {
        final link = await service.inviteUrl(grant);
        if (mounted) await _showInvite(l10n, link);
      });
    } else if (action == 'rekey') {
      await _run(() async {
        final link = await service.startRekey(grant);
        if (mounted) await _showInvite(l10n, link);
      });
    } else if (action == 'finishRekey') {
      await _run(() => service.finishRekey(grant));
    } else if (action == 'verify') {
      await _run(() async {
        final code = await service.safetyCode(grant);
        if (!mounted) return;
        await showDialog<void>(
            context: context,
            builder: (context) => AlertDialog(
                title: Text(l10n.sharingVerify),
                content: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(grant.delivery == 'email'
                        ? l10n.sharingByEmail
                        : l10n.sharingByLink),
                    const SizedBox(height: 12),
                    SelectableText(code,
                        style: Theme.of(context).textTheme.headlineSmall),
                    Text(l10n.sharingSafetyHelp)
                  ],
                )));
      });
    } else if (action == 'revoke') {
      final confirm = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
                  title:
                      Text(outgoing ? l10n.sharingRevoke : l10n.sharingLeave),
                  content: Text(l10n.sharingRevocation),
                  actions: [
                    TextButton(
                        onPressed: () => Navigator.pop(context, false),
                        child: Text(l10n.commonCancel)),
                    FilledButton(
                        onPressed: () => Navigator.pop(context, true),
                        child: Text(l10n.commonSave))
                  ]));
      if (confirm == true) await _run(() => service.revoke(grant));
    } else if (action == 'approve') {
      if (!await _unlockForSharing(context)) return;
      if (mounted) await _run(() => service.approve(grant));
    } else {
      await _run(() => service.setPermission(grant, action));
    }
  }
}

Future<String?> sharingTextDialog(BuildContext context, String title,
    {String initial = '', int maxLines = 1}) async {
  final l10n = AppLocalizations.of(context);
  var text = initial;
  return showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
            title: Text(title),
            content: TextFormField(
                autofocus: true,
                initialValue: initial,
                maxLines: maxLines,
                onChanged: (value) => text = value),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: Text(l10n.commonCancel)),
              FilledButton(
                  onPressed: () => Navigator.pop(
                      context, text.trim().isEmpty ? null : text.trim()),
                  child: Text(l10n.commonSave)),
            ],
          ));
}

Future<Set<String>?> chooseShareRecipients(
    BuildContext context, SharingService service, Set<String> initial) {
  final l10n = AppLocalizations.of(context);
  final selected = {...initial};
  final grants = service.outgoing.where((grant) => grant.isActive).toList();
  return showDialog<Set<String>>(
      context: context,
      builder: (context) => StatefulBuilder(
          builder: (context, update) => AlertDialog(
                scrollable: true,
                title: Text(l10n.sharingWith),
                content: Column(mainAxisSize: MainAxisSize.min, children: [
                  if (grants.isEmpty) Text(l10n.sharingOnlyMe),
                  for (final set in service.recipientSets.entries)
                    ActionChip(
                        label: Text(set.key),
                        onPressed: () => update(() => selected.addAll(set.value
                            .where((id) =>
                                grants.any((grant) => grant.id == id))))),
                  for (final grant in grants)
                    CheckboxListTile(
                        value: selected.contains(grant.id),
                        title: Text(grant.name),
                        onChanged: (value) => update(() {
                              if (value == true) {
                                selected.add(grant.id);
                              } else {
                                selected.remove(grant.id);
                              }
                            })),
                ]),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(context),
                      child: Text(l10n.commonCancel)),
                  FilledButton(
                      onPressed: () => Navigator.pop(context, selected),
                      child: Text(l10n.commonSave))
                ],
              )));
}

class ShareStorySelectionScreen extends StatefulWidget {
  final ShareGrant grant;
  final String? query;
  const ShareStorySelectionScreen({super.key, required this.grant, this.query});

  @override
  State<ShareStorySelectionScreen> createState() =>
      _ShareStorySelectionScreenState();
}

class _ShareStorySelectionScreenState extends State<ShareStorySelectionScreen> {
  List<Event> _events = [];
  List<Person> _people = [];
  final _selected = <String>{};
  String _mode = 'pick';
  String _query = '';
  String? _person;
  bool _future = false, _loading = true;
  StoryShareSelection? _existing;

  @override
  void initState() {
    super.initState();
    if (widget.query != null) {
      _mode = 'search';
      _query = widget.query!;
    }
    unawaited(_load());
  }

  Future<void> _load() async {
    final service = context.read<SharingService>();
    try {
      _events = await service.db.getEvents();
      _people = await service.db.getPersons();
      _existing = service.selections[widget.grant.id];
      if (widget.query == null &&
          _existing?.rules.any((r) => r.query.isEmpty && r.personId == null) ==
              true) {
        _mode = 'all';
        _future = true;
      }
      _applyMode();
    } catch (error) {
      if (mounted) showSharingError(context, error);
    }
    if (mounted) setState(() => _loading = false);
  }

  StoryShareRule get _rule => StoryShareRule(
      query: _mode == 'search' ? _query : '',
      personId: _mode == 'search' ? _person : null);
  List<Event> get _results =>
      _mode != 'search' ? _events : _events.where(_rule.matches).toList();

  void _applyMode() {
    _selected.clear();
    _selected.addAll(_results
        .where((event) => _mode == 'pick'
            ? _existing?.contains(event) == true
            : _existing?.excluded.contains(event.id) != true)
        .map((event) => event.id));
  }

  Future<void> _save() async {
    final service = context.read<SharingService>();
    final selection = StoryShareSelection.fromJson(_existing?.toJson() ?? {});
    for (final event in _results) {
      if (_mode == 'pick' &&
          _selected.contains(event.id) ==
              (_existing?.contains(event) == true)) {
        continue;
      }
      if (_selected.contains(event.id)) {
        selection.excluded.remove(event.id);
        selection.included.add(event.id);
      } else {
        selection.included.remove(event.id);
        selection.excluded.add(event.id);
      }
    }
    if (!_future && _mode != 'pick') {
      selection.rules.removeWhere(
          (r) => r.query == _rule.query && r.personId == _rule.personId);
    }
    if (_future && _mode != 'pick') {
      if (!selection.rules.any((rule) =>
          rule.query == _rule.query && rule.personId == _rule.personId)) {
        selection.rules.add(_rule);
      }
      for (final id in _selected) {
        if (!(_existing?.included.contains(id) ?? false)) {
          selection.included.remove(id);
        }
      }
    }
    setState(() => _loading = true);
    try {
      await service.saveSelection(widget.grant.id, selection);
      if (mounted) Navigator.pop(context);
    } catch (error) {
      if (mounted) {
        showSharingError(context, error);
        setState(() => _loading = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return Scaffold(
        appBar: AppBar(title: Text(l10n.sharingManageStories), actions: [
          TextButton(
              onPressed: _loading ? null : _save, child: Text(l10n.commonSave)),
        ]),
        body: ListView(padding: const EdgeInsets.all(16), children: [
          Text(widget.grant.name),
          for (final rule in _existing?.rules ?? <StoryShareRule>[])
            ListTile(
                leading: const Icon(Icons.sync),
                title: Text(rule.query.isEmpty && rule.personId == null
                    ? l10n.sharingFutureStories
                    : [
                        rule.query,
                        ..._people
                            .where((person) => person.id == rule.personId)
                            .map((person) => person.name)
                      ].where((label) => label.isNotEmpty).join(' · ')),
                trailing: IconButton(
                    tooltip: l10n.commonDelete,
                    icon: const Icon(Icons.close),
                    onPressed: () => setState(() {
                          _existing =
                              StoryShareSelection.fromJson(_existing!.toJson());
                          _existing!.rules.removeWhere((value) =>
                              value.query == rule.query &&
                              value.personId == rule.personId);
                          _applyMode();
                        }))),
          if (_loading) const LinearProgressIndicator(),
          Wrap(spacing: 8, children: [
            for (final (mode, label) in [
              ('all', l10n.sharingAllStories),
              ('search', l10n.sharingSearchResults),
              ('pick', l10n.sharingPickStories)
            ])
              ChoiceChip(
                  label: Text(label),
                  selected: _mode == mode,
                  onSelected: (_) => setState(() {
                        _mode = mode;
                        _future = false;
                        _applyMode();
                      })),
          ]),
          if (_mode == 'search') ...[
            TextFormField(
                initialValue: _query,
                decoration: InputDecoration(labelText: l10n.sharingQuery),
                onChanged: (value) => setState(() {
                      _query = value;
                      _applyMode();
                    })),
            if (_people.isNotEmpty)
              DropdownButtonFormField<String>(
                  initialValue: _person,
                  hint: Text(l10n.sharingMatchedPerson),
                  items: [
                    const DropdownMenuItem(value: '', child: Text('–')),
                    for (final person in _people)
                      DropdownMenuItem(
                          value: person.id, child: Text(person.name))
                  ],
                  onChanged: (value) => setState(() {
                        _person = value == '' ? null : value;
                        _applyMode();
                      })),
          ],
          if (_mode != 'pick')
            CheckboxListTile(
                value: _future,
                onChanged: (value) => setState(() => _future = value!),
                title: Text(_mode == 'all'
                    ? l10n.sharingFutureStories
                    : l10n.sharingFutureMatches)),
          Text('${l10n.sharingStoryPreview} (${_selected.length})'),
          for (final event in _results)
            CheckboxListTile(
              value: _selected.contains(event.id),
              title: Text(event.title),
              subtitle: Text([
                if (_mode == 'search')
                  switch (_rule.matchReason(event)) {
                    'person' => l10n.sharingMatchedPerson,
                    'title' => l10n.sharingMatchedTitle,
                    'transcript' => l10n.sharingMatchedTranscript,
                    _ => '',
                  },
                event.displayDate(l10n.localeName),
                for (final file in event.files)
                  if (context
                      .read<SharingService>()
                      .selectedFiles(event)
                      .contains(file.id))
                    file.fileName,
              ].where((value) => value.isNotEmpty).join(' · ')),
              onChanged: (value) => setState(() {
                if (value == true) {
                  _selected.add(event.id);
                } else {
                  _selected.remove(event.id);
                }
              }),
            ),
        ]));
  }
}

Widget sharedStoryTile(BuildContext context, SharedEntry entry) {
  final l10n = AppLocalizations.of(context);
  return ListTile(
      leading: const Icon(Icons.people_outline),
      title: Text(entry.story!.title),
      subtitle: Text([
        l10n.sharingOwnedBy(
            entry.authorName.isEmpty ? entry.author : entry.authorName),
        entry.story!.displayDate(l10n.localeName)
      ].where((value) => value.isNotEmpty).join(' · ')),
      onTap: () => Navigator.push(
          context,
          MaterialPageRoute<void>(
              builder: (_) =>
                  SharedStoryScreen(owner: entry.owner, id: entry.id))));
}

class SharedStoryScreen extends StatelessWidget {
  final String owner, id;
  const SharedStoryScreen({super.key, required this.owner, required this.id});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final service = context.watch<SharingService>();
    final entry = service.entry(owner, id);
    final story = entry?.story;
    if (entry == null || story == null) {
      return Scaffold(
          appBar: AppBar(),
          body: Center(child: Text(l10n.eventDetailNotFound)));
    }
    final pair = service.incoming
        .where((grant) => grant.owner == owner && grant.isActive)
        .firstOrNull;
    final canContribute = entry.permission != 'view';
    final canEdit =
        entry.author == service.userId && entry.permission == 'edit';
    Future<void> run(Future<void> Function() action) async {
      try {
        await action();
      } catch (error) {
        if (context.mounted) showSharingError(context, error);
      }
    }

    return Scaffold(
        appBar: AppBar(title: Text(story.title)),
        body: ListView(padding: const EdgeInsets.all(16), children: [
          Text([
            l10n.sharingOwnedBy(
                entry.authorName.isEmpty ? entry.author : entry.authorName),
            story.displayDate(l10n.localeName),
            entry.place?.name ?? ''
          ].where((value) => value.isNotEmpty).join(' · ')),
          if (story.description != null) SelectableText(story.description!),
          for (final file in story.files)
            if ((entry.header['files'] as Map?)?.containsKey(file.id) == true)
              SharedFileView(
                  key: ValueKey('${entry.keyVersion}/${file.id}'),
                  service: service,
                  entry: entry,
                  file: file),
          if (canEdit && service.conflicts.containsKey('$owner/$id'))
            if (service.conflicts['$owner/$id']
                case final SharedStoryMerge conflict)
              Card(
                  child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(l10n.sharingConflict),
                            for (final field in conflict.conflicts.entries) ...[
                              Text(field.key == 'title'
                                  ? l10n.addEventTitleFieldLabel
                                  : l10n.eventDetailDescriptionHeading),
                              SelectableText(
                                  '${l10n.sharingKeepMine} · ${field.value.local ?? ''}'),
                              SelectableText(
                                  '${l10n.sharingUseRemote} · ${field.value.remote ?? ''}'),
                            ],
                            Wrap(children: [
                              TextButton(
                                  onPressed: () => run(() =>
                                      service.resolveConflict(entry, true)),
                                  child: Text(l10n.sharingKeepMine)),
                              TextButton(
                                  onPressed: () => run(() =>
                                      service.resolveConflict(entry, false)),
                                  child: Text(l10n.sharingUseRemote)),
                            ]),
                          ]))),
          if (canEdit)
            TextButton.icon(
                icon: const Icon(Icons.edit),
                label: Text(l10n.sharingEdit),
                onPressed: () => run(() async {
                      final changed = await showDialog<Event>(
                          context: context,
                          builder: (_) => _SharedStoryEditor(event: story));
                      if (changed != null) {
                        await service.editShared(entry, changed);
                      }
                    })),
          for (final item in service.entries.values
              .where((item) => item.owner == owner && item.parent == id))
            if (item.kind == 'comment')
              ListTile(
                  leading: const Icon(Icons.comment_outlined),
                  title: Text(item.data['text'] ?? ''),
                  subtitle: Text(item.authorName))
            else if (item.kind == 'perspective' && item.story != null)
              sharedStoryTile(context, item),
          for (final item in service.entries.values.where((item) =>
              item.story?.perspectiveOnStory == id &&
              item.story?.perspectiveOnOwner == owner))
            sharedStoryTile(context, item),
          if (pair?.collection == true && entry.kind == 'story')
            TextButton.icon(
              icon: const Icon(Icons.mic_outlined),
              label: Text(l10n.sharingAddPerspective),
              onPressed: () => Navigator.push(
                  context,
                  MaterialPageRoute<bool>(
                      builder: (_) => AddEventScreen(
                          initialTitle: story.title,
                          perspectiveOn: (owner: owner, story: id)))),
            ),
          if (canContribute &&
              entry.kind == 'story' &&
              entry.contributionShare == null) ...[
            TextButton.icon(
                icon: const Icon(Icons.comment_outlined),
                label: Text(l10n.sharingAddComment),
                onPressed: () => run(() async {
                      final comment = await sharingTextDialog(
                          context, l10n.sharingAddComment,
                          maxLines: 5);
                      if (comment != null) {
                        await service.comment(entry, comment);
                      }
                    })),
            if (pair != null)
              for (final perspective in [true, false])
                if (perspective || entry.place != null)
                  TextButton.icon(
                      icon: const Icon(Icons.add),
                      label: Text(perspective
                          ? l10n.sharingAddPerspective
                          : l10n.sharingAddStoryHere),
                      onPressed: () => run(() async {
                            final result = await showDialog<Event>(
                                context: context,
                                builder: (_) => _SharedStoryEditor(
                                    chooseDate: true,
                                    event: Event(
                                      id: const Uuid().v4(),
                                      title: perspective ? story.title : '',
                                      dateTime: DateTime.now(),
                                      datePrecision: DatePrecision.day,
                                      placeId: entry.place?.id,
                                    )));
                            if (result != null) {
                              await service.contribute(pair, result,
                                  source: entry, perspective: perspective);
                            }
                          })),
          ],
          if (entry.contributionShare != null && entry.author == service.userId)
            TextButton.icon(
                icon: const Icon(Icons.delete_outline),
                label: Text(l10n.commonDelete),
                onPressed: () => run(() async {
                      final confirm = await showDialog<bool>(
                          context: context,
                          builder: (context) => AlertDialog(
                                  title: Text(l10n.commonDelete),
                                  content: Text(story.title),
                                  actions: [
                                    TextButton(
                                        onPressed: () =>
                                            Navigator.pop(context, false),
                                        child: Text(l10n.commonCancel)),
                                    FilledButton(
                                        onPressed: () =>
                                            Navigator.pop(context, true),
                                        child: Text(l10n.commonDelete))
                                  ]));
                      if (confirm == true) {
                        await service.deleteContribution(entry);
                        if (context.mounted) Navigator.pop(context);
                      }
                    })),
        ]));
  }
}

class _SharedStoryEditor extends StatefulWidget {
  final Event event;
  final bool chooseDate;
  const _SharedStoryEditor({required this.event, this.chooseDate = false});
  @override
  State<_SharedStoryEditor> createState() => _SharedStoryEditorState();
}

class _SharedStoryEditorState extends State<_SharedStoryEditor> {
  late String _title = widget.event.title;
  late String _description = widget.event.description ?? '';
  late DateTime _date = widget.event.dateTime;
  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return AlertDialog(
        scrollable: true,
        title: Text(l10n.sharingStoryPreview),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          TextFormField(
              initialValue: _title,
              decoration:
                  InputDecoration(labelText: l10n.addEventTitleFieldLabel),
              onChanged: (value) => setState(() => _title = value)),
          if (widget.chooseDate)
            ListTile(
                leading: const Icon(Icons.calendar_today),
                title: Text(formatDateWithPrecision(
                    _date, DatePrecision.day, l10n.localeName)),
                onTap: () async {
                  final date = await showDatePicker(
                      context: context,
                      initialDate: _date,
                      firstDate: DateTime(1800),
                      lastDate: DateTime(DateTime.now().year + 10));
                  if (date != null && mounted) setState(() => _date = date);
                }),
          TextFormField(
              initialValue: _description,
              decoration: InputDecoration(
                  labelText: l10n.eventDetailDescriptionHeading),
              minLines: 3,
              maxLines: 8,
              onChanged: (value) => _description = value),
        ]),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(l10n.commonCancel)),
          FilledButton(
              onPressed: _title.trim().isEmpty
                  ? null
                  : () => Navigator.pop(
                      context,
                      widget.event.copyWith(
                          title: _title.trim(),
                          description: _description,
                          dateTime: _date)),
              child: Text(l10n.commonSave))
        ]);
  }
}

Future<void> showShareSearch(
    BuildContext context, SharingService service, String query) async {
  final l10n = AppLocalizations.of(context);
  final grant = await showDialog<ShareGrant>(
      context: context,
      builder: (context) => SimpleDialog(
            title: Text(l10n.sharingWith),
            children: [
              for (final grant
                  in service.outgoing.where((grant) => grant.isActive))
                SimpleDialogOption(
                    onPressed: () => Navigator.pop(context, grant),
                    child: Text(grant.name)),
            ],
          ));
  if (grant != null && context.mounted) {
    await Navigator.push(
        context,
        MaterialPageRoute<void>(
            builder: (_) =>
                ShareStorySelectionScreen(grant: grant, query: query)));
  }
}

class StoryAudienceTile extends StatelessWidget {
  final Event? story;
  final Set<String>? selected;
  final ValueChanged<Set<String>>? onChanged;
  final Future<bool> Function()? beforeSignIn;
  const StoryAudienceTile(
      {super.key,
      this.story,
      this.selected,
      this.onChanged,
      this.beforeSignIn});

  @override
  Widget build(BuildContext context) {
    final service = context.watch<SharingService?>();
    if (service == null) return const SizedBox.shrink();
    final l10n = AppLocalizations.of(context);
    final sharing = selected ??
        (story == null
            ? service.newStoryRecipients
            : service.storyRecipients(story!));
    final names = service.outgoing
        .where((grant) => sharing.contains(grant.id))
        .map((grant) => grant.name);
    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: const Icon(Icons.share_outlined),
      title: Text(l10n.sharingWith),
      subtitle: Text(service.auth.isAuthenticated &&
              !service.sync.isUnlocked &&
              selected == null
          ? l10n.sharingUnlock
          : names.isEmpty
              ? l10n.sharingOnlyMe
              : names.join(', ')),
      trailing: const Icon(Icons.chevron_right),
      onTap: () async {
        try {
          if (!service.auth.isAuthenticated &&
              !await showAccountRequiredDialog(context,
                  beforeSignIn: beforeSignIn)) {
            return;
          }
          if (!context.mounted) return;
          if (!await _unlockForSharing(context)) {
            return;
          }
          if (!context.mounted) return;
          await service.refresh(publish: false);
          if (!context.mounted) return;
          if (service.outgoing.every((grant) => !grant.isActive)) {
            await Navigator.push(context,
                MaterialPageRoute<void>(builder: (_) => const SharingScreen()));
            return;
          }
          final chosen = await chooseShareRecipients(
              context,
              service,
              selected ??
                  (story == null
                      ? service.newStoryRecipients
                      : service.storyRecipients(story!)));
          if (chosen == null || !context.mounted) return;
          if (onChanged != null) {
            onChanged!(chosen);
          } else if (story != null) {
            await service.shareStory(story!, chosen);
          }
        } catch (error) {
          if (context.mounted) showSharingError(context, error);
        }
      },
    );
  }
}

Future<void> showPersonShare(BuildContext context, Person person) async {
  final service = context.read<SharingService>();
  final l10n = AppLocalizations.of(context);
  try {
    if (!await _unlockForSharing(context)) return;
    if (!context.mounted) return;
    await service.refresh(publish: false);
    final events = (await service.db.getEvents())
        .where((e) => e.participantIds.contains(person.id))
        .toList();
    if (!context.mounted) return;
    if (service.outgoing.every((grant) => !grant.isActive)) {
      await Navigator.push(context,
          MaterialPageRoute<void>(builder: (_) => const SharingScreen()));
      return;
    }
    final selected = await chooseShareRecipients(
        context, service, service.personRecipients(person.id));
    if (!context.mounted || selected == null) return;
    final related = <String>{};
    final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => StatefulBuilder(
            builder: (context, update) => AlertDialog(
                  scrollable: true,
                  title: Text(l10n.sharingPerson),
                  content: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(l10n.sharingProfileFields),
                        Text([
                          person.name,
                          ...person.aliases,
                          if (person.birthday != null)
                            person.displayBirthday(l10n.localeName)!,
                          if (person.deathDate != null)
                            person.displayDeathDate(l10n.localeName)!,
                          if (person.email != null) person.email!,
                          if (person.phoneNumber != null) person.phoneNumber!,
                          if (person.address != null) person.address!,
                          if (person.company != null) person.company!,
                          if (person.jobTitle != null) person.jobTitle!,
                          if (person.notes != null) person.notes!,
                          ...person.customAttributes.values,
                          ...person.storyFacts.values
                        ].join('\n')),
                        for (final event in events)
                          CheckboxListTile(
                              value: related.contains(event.id),
                              title: Text(event.title),
                              onChanged: (value) => update(() {
                                    if (value == true) {
                                      related.add(event.id);
                                    } else {
                                      related.remove(event.id);
                                    }
                                  })),
                      ]),
                  actions: [
                    TextButton(
                        onPressed: () => Navigator.pop(context, false),
                        child: Text(l10n.commonCancel)),
                    FilledButton(
                        onPressed: () => Navigator.pop(context, true),
                        child: Text(l10n.commonSave))
                  ],
                )));
    if (confirmed == true) await service.sharePerson(person, selected, related);
  } catch (error) {
    if (context.mounted) showSharingError(context, error);
  }
}

Future<void> showStoryAttachments(BuildContext context, Event story) async {
  final service = context.read<SharingService>();
  final l10n = AppLocalizations.of(context);
  final selected = {...service.selectedFiles(story)};
  final files = service.shareableFiles(story).toList();
  final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
          builder: (context, update) => AlertDialog(
                scrollable: true,
                title: Text(l10n.sharingAttachments),
                content: Column(mainAxisSize: MainAxisSize.min, children: [
                  Text(l10n.sharingAttachmentsScope),
                  for (final file in files)
                    CheckboxListTile(
                        value: selected.contains(file.id),
                        title: Text(file.fileName),
                        onChanged: (value) => update(() {
                              if (value == true) {
                                selected.add(file.id);
                              } else {
                                selected.remove(file.id);
                              }
                            })),
                ]),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(context, false),
                      child: Text(l10n.commonCancel)),
                  FilledButton(
                      onPressed: () => Navigator.pop(context, true),
                      child: Text(l10n.commonSave))
                ],
              )));
  if (confirmed == true) {
    try {
      await service.shareFiles(story, selected);
    } catch (error) {
      if (context.mounted) showSharingError(context, error);
    }
  }
}

Widget sharedPersonTile(BuildContext context, SharedEntry entry) {
  final l10n = AppLocalizations.of(context);
  return ListTile(
      leading: const Icon(Icons.person_outline),
      title: Text(entry.person!.name),
      subtitle: Text([l10n.sharingShared, entry.authorName]
          .where((value) => value.isNotEmpty)
          .join(' · ')),
      onTap: () => Navigator.push(
          context,
          MaterialPageRoute<void>(
              builder: (_) =>
                  SharedPersonScreen(owner: entry.owner, id: entry.id))));
}

class SharedPersonScreen extends StatelessWidget {
  final String owner, id;
  const SharedPersonScreen({super.key, required this.owner, required this.id});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final entry = context.watch<SharingService>().entry(owner, id);
    final person = entry?.person;
    if (person == null) {
      return Scaffold(
          appBar: AppBar(), body: Center(child: Text(l10n.sharingRevoked)));
    }
    final details = [
      person.aliases.join(', '),
      person.displayBirthday(l10n.localeName),
      person.displayDeathDate(l10n.localeName),
      person.email,
      person.phoneNumber,
      person.address,
      person.company,
      person.jobTitle,
      person.notes,
      ...person.customAttributes.values,
      ...person.storyFacts.values
    ];
    return Scaffold(
        appBar: AppBar(title: Text(person.name)),
        body: ListView(padding: const EdgeInsets.all(16), children: [
          Text([l10n.sharingShared, entry!.authorName]
              .where((value) => value.isNotEmpty)
              .join(' · ')),
          for (final value
              in details.whereType<String>().where((value) => value.isNotEmpty))
            Padding(
                padding: const EdgeInsets.only(top: 8),
                child: SelectableText(value)),
        ]));
  }
}
