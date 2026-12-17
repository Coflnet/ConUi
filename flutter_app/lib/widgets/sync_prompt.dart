import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../backup/backup_password_dialog.dart';
import '../backup/restore_screen.dart';
import '../l10n/gen/app_localizations.dart';
import '../services/interaction_feedback.dart';
import '../services/sync_service.dart';
import 'account_required_dialog.dart';
import 'support_report.dart';
import 'sync_progress_indicator.dart';
import 'sync_password_field.dart'
    if (dart.library.js_interop) 'sync_password_field_web.dart';

Future<bool> syncWithPrompts(
  BuildContext context, {
  bool unlockOnly = false,
}) async {
  final sync = context.read<SyncService>();
  if (sync.isSyncing) {
    final finished = await showDialog<bool>(
      context: context,
      builder: (context) => ListenableBuilder(
        listenable: sync,
        builder: (context, _) {
          if (!sync.isSyncing) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (context.mounted && ModalRoute.isCurrentOf(context) == true) {
                Navigator.pop(context, true);
              }
            });
          }
          return AlertDialog(
            content: SyncProgressIndicator(sync: sync),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: Text(AppLocalizations.of(context).commonCancel),
              ),
            ],
          );
        },
      ),
    );
    if (finished != true || !context.mounted) return false;
  }
  if (sync.needsSignIn && !await showAccountRequiredDialog(context)) {
    return false;
  }
  if (!context.mounted) return false;
  var keyChanged = sync.lastError == 'sync_key_conflict';
  var ready = await sync.prepareEncryption();
  keyChanged = keyChanged || sync.lastError == 'sync_key_conflict';
  if (!context.mounted) return false;
  if (sync.needsAccountConfirmation) {
    final account = sync.accountId;
    final l10n = AppLocalizations.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.syncAccountChanged),
        content: Text(l10n.syncAccountConfirm),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(l10n.commonCancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(l10n.homeSyncNow),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted || account != sync.accountId) {
      return false;
    }
    ready = await sync.prepareEncryption(confirmedAccount: account);
    if (!context.mounted) return false;
  }
  bool success = false;
  // Sharing only needs a verified account key. A pending recording upload
  // should not prevent someone from creating an invitation or pairing.
  if (ready && unlockOnly) return true;
  if (ready) {
    try {
      await sync.forceFullSync();
      success = sync.lastError == null && !sync.needsSignIn && sync.isUnlocked;
    } catch (_) {
      success = false;
    }
    if (sync.lastError == 'sync_key_conflict' && context.mounted) {
      keyChanged = true;
      ready = await sync.prepareEncryption();
    } else {
      keyChanged = false;
    }
  }
  if (!context.mounted) return false;
  final l10n = AppLocalizations.of(context);
  if (!ready && sync.needsEncryptionPassword) {
    success =
        await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (_) => _UnlockSyncDialog(sync: sync, keyChanged: keyChanged),
        ) ??
        false;
  }
  if (!context.mounted) return false;
  if (unlockOnly && sync.isUnlocked && !sync.sessionExpired) return true;
  if (success) {
    context.read<InteractionFeedback?>()?.play(FeedbackCue.success);
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(l10n.homeSyncComplete)));
  } else if (!sync.needsEncryptionPassword && !sync.needsSignIn) {
    final code = sync.lastError ?? '';
    final retry = sync.sessionExpired
        ? await showAccountRequiredDialog(context, message: l10n.sessionExpired)
        : await showDialog<bool>(
            context: context,
            builder: (context) => AlertDialog(
              scrollable: true,
              title: Text(ready ? l10n.homeSyncNow : l10n.syncUnlockTitle),
              content: Text(
                keyChanged || code == 'sync_key_conflict'
                    ? l10n.syncKeyChanged
                    : _syncError(
                        l10n,
                        sync,
                        ready ? l10n.syncInterrupted : l10n.syncKeyCheckFailed,
                      ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context, false),
                  child: Text(l10n.commonCancel),
                ),
                supportReportButton(
                  context,
                  ready ? l10n.homeSyncNow : l10n.syncUnlockTitle,
                  RegExp(r'^key_(lookup|registration)_http_[0-9]{3}$')
                          .hasMatch(code)
                      ? code
                      : _syncError(
                          l10n,
                          sync,
                          ready ? 'sync_failed' : 'key_unavailable',
                        ),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(context, true),
                  child: Text(l10n.commonRetry),
                ),
              ],
            ),
          );
    if (retry == true && context.mounted) {
      return syncWithPrompts(context, unlockOnly: unlockOnly);
    }
  }
  return success;
}

String _syncError(AppLocalizations l10n, SyncService sync, String fallback) =>
    sync.lastError?.contains('storage_unavailable') == true
    ? l10n.syncStorageUnavailable
    : fallback;

class _UnlockSyncDialog extends StatefulWidget {
  final SyncService sync;
  final bool keyChanged;
  const _UnlockSyncDialog({required this.sync, required this.keyChanged});

  @override
  State<_UnlockSyncDialog> createState() => _UnlockSyncDialogState();
}

class _UnlockSyncDialogState extends State<_UnlockSyncDialog> {
  final _password = TextEditingController();
  final _form = GlobalKey<FormState>();
  bool _busy = false;
  bool _failed = false;
  bool _original = false;
  late bool _keyChanged = widget.keyChanged;

  Future<void> _unlock() async {
    if (_busy || !_form.currentState!.validate()) return;
    setState(() {
      _busy = true;
      _failed = false;
    });
    try {
      await widget.sync.recoverAndSync(_password.text, useOriginal: _original);
      if (await _refreshChangedKey()) return;
      if (!widget.sync.isUnlocked) throw StateError('Sync did not unlock');
      TextInput.finishAutofillContext();
      if (mounted) Navigator.pop(context, widget.sync.lastError == null);
    } catch (_) {
      if (!await _refreshChangedKey() && mounted) {
        setState(() => _failed = true);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<bool> _refreshChangedKey() async {
    if (!mounted || widget.sync.lastError != 'sync_key_conflict') return false;
    await widget.sync.prepareEncryption();
    if (mounted) {
      setState(() {
        _original = false;
        _failed = false;
        _keyChanged = true;
      });
    }
    return true;
  }

  Future<void> _startNewSync() async {
    final sync = widget.sync;
    final l10n = AppLocalizations.of(context);
    final reset = await showSyncArchiveDialog(context, sync, reset: true);
    if (!mounted) return;
    if (sync.lastError == 'sync_key_conflict') {
      await _refreshChangedKey();
      return;
    }
    if (!reset) return;
    final syncSucceeded = sync.lastError == null && sync.isUnlocked;
    if (sync.isUnlocked) {
      await showBackupPasswordDialog<void>(
        context,
        confirm: true,
        syncKey: true,
        cancelLabel: l10n.syncPasswordSkip,
        submit: sync.setPasswordBackup,
      );
    }
    if (await _refreshChangedKey()) return;
    if (mounted) {
      Navigator.pop(
        context,
        syncSucceeded && sync.lastError == null && sync.isUnlocked,
      );
    }
  }

  @override
  void dispose() {
    _password.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final wrapped = widget.sync.hasPasswordBackup && !_original;
    final canUnlock = wrapped || widget.sync.hasOriginalPassword;
    return PopScope(
      canPop: !_busy,
      child: AlertDialog(
        scrollable: true,
        title: Text(l10n.syncUnlockTitle),
        content: AutofillGroup(
          onDisposeAction: AutofillContextAction.cancel,
          child: Form(
            key: _form,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (_keyChanged)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: Text(l10n.syncKeyChanged),
                  ),
                Text(
                  wrapped
                      ? l10n.syncKeyRecovery
                      : canUnlock
                      ? l10n.syncUnlockBody
                      : l10n.syncKeyMissing,
                ),
                if (canUnlock) ...[
                  const SizedBox(height: 16),
                  KeyedSubtree(
                    key: ValueKey(wrapped),
                    child: syncPasswordField(
                      controller: _password,
                      label: l10n.loginPasswordLabel,
                      enabled: !_busy,
                      validator: (v) => v == null || v.isEmpty
                          ? l10n.syncPasswordRequired
                          : null,
                      onSubmitted: _unlock,
                    ),
                  ),
                  if (widget.sync.hasOriginalPassword &&
                      widget.sync.hasPasswordBackup)
                    TextButton(
                      onPressed: _busy
                          ? null
                          : () => setState(() {
                              _original = !_original;
                              _failed = false;
                              _password.clear();
                            }),
                      child: Text(
                        _original
                            ? l10n.syncBackupPassword
                            : l10n.syncOriginalPassword,
                      ),
                    ),
                ],
                if (_failed) ...[
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(
                      _syncError(l10n, widget.sync, l10n.syncUnlockFailed),
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ),
                  supportReportButton(
                    context,
                    l10n.syncUnlockTitle,
                    _syncError(l10n, widget.sync, 'unlock_failed'),
                  ),
                ],
                if (_busy)
                  Padding(
                    padding: const EdgeInsets.only(top: 16),
                    child: SyncProgressIndicator(sync: widget.sync),
                  ),
                TextButton(
                  onPressed: _busy ? null : _startNewSync,
                  child: Text(
                    canUnlock ? l10n.syncForgotPassword : l10n.syncResetAction,
                  ),
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: _busy ? null : () => Navigator.pop(context, false),
            child: Text(l10n.commonCancel),
          ),
          TextButton(
            onPressed: _busy
                ? null
                : () {
                    final navigator = Navigator.of(context);
                    navigator.pop(false);
                    navigator.push(
                      MaterialPageRoute(builder: (_) => const RestoreScreen()),
                    );
                  },
            child: Text(l10n.backupRestoreTitle),
          ),
          if (canUnlock)
            FilledButton(
              onPressed: _busy ? null : _unlock,
              child: Text(_busy ? l10n.syncInProgress : l10n.syncUnlockAction),
            ),
        ],
      ),
    );
  }
}

Future<bool> showSyncArchiveDialog(
  BuildContext context,
  SyncService sync, {
  bool reset = false,
}) async =>
    await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _SyncArchiveDialog(sync: sync, reset: reset),
    ) ??
    false;

class _SyncArchiveDialog extends StatefulWidget {
  const _SyncArchiveDialog({required this.sync, required this.reset});

  final SyncService sync;
  final bool reset;

  @override
  State<_SyncArchiveDialog> createState() => _SyncArchiveDialogState();
}

class _SyncArchiveDialogState extends State<_SyncArchiveDialog> {
  static const _confirmationWord = 'RESET';
  final _confirmation = TextEditingController();
  bool _saved = false;
  bool _busy = false;
  String? _error;

  bool get _canSubmit =>
      !_busy &&
      _saved &&
      (!widget.reset || _confirmation.text == _confirmationWord);

  Future<void> _download() async {
    if (_busy) return;
    final l10n = AppLocalizations.of(context);
    setState(() {
      _busy = true;
      _saved = false;
      _error = null;
    });
    try {
      await widget.sync.saveCloudArchive(l10n.localeName);
      if (mounted) setState(() => _saved = true);
    } catch (_) {
      if (!mounted) return;
      if (_dismissForKeyChange()) return;
      setState(() => _error = l10n.syncCloudArchiveFailed);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _submit() async {
    if (!_canSubmit) return;
    final l10n = AppLocalizations.of(context);
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (widget.reset) {
        await widget.sync.startNewSync();
      } else {
        await widget.sync.setPasswordBackup(null);
      }
      if (mounted) Navigator.pop(context, true);
    } catch (_) {
      if (!mounted) return;
      if (_dismissForKeyChange()) return;
      setState(() {
        _confirmation.clear();
        _saved = false;
        _busy = false;
        _error = widget.sync.lastError == 'sync_sharing_key_required'
            ? l10n.syncResetSharing
            : widget.reset
            ? l10n.syncResetFailed
            : l10n.syncKeyBackupFailed;
      });
    }
  }

  bool _dismissForKeyChange() {
    if (widget.sync.lastError != 'sync_key_conflict') return false;
    Navigator.pop(context, false);
    return true;
  }

  @override
  void dispose() {
    _confirmation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final reset = widget.reset;
    final colors = Theme.of(context).colorScheme;
    return PopScope(
      canPop: !_busy,
      child: AlertDialog(
        scrollable: true,
        title: Text(reset ? l10n.syncResetAction : l10n.syncKeyRemove),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(reset ? l10n.syncResetBody : l10n.syncKeyRemoveHint),
            const SizedBox(height: 12),
            OutlinedButton(
              onPressed: _busy ? null : _download,
              child: Text(l10n.syncCloudArchiveDownload),
            ),
            if (_saved) Text(l10n.syncCloudArchiveSaved),
            if (reset)
              TextField(
                controller: _confirmation,
                decoration: InputDecoration(labelText: l10n.syncResetConfirm),
                autocorrect: false,
                enableSuggestions: false,
                enabled: !_busy,
                onChanged: (_) => setState(() {}),
              ),
            if (_error != null) ...[
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Text(_error!, style: TextStyle(color: colors.error)),
              ),
              supportReportButton(
                context,
                reset ? l10n.syncResetAction : l10n.syncKeyRemove,
                _error!,
              ),
            ],
            if (_busy)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: reset && _saved
                    ? SyncProgressIndicator(sync: widget.sync)
                    : const LinearProgressIndicator(),
              ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: _busy ? null : () => Navigator.pop(context, false),
            child: Text(l10n.commonCancel),
          ),
          FilledButton(
            onPressed: _canSubmit ? _submit : null,
            style: reset
                ? FilledButton.styleFrom(
                    backgroundColor: colors.error,
                    foregroundColor: colors.onError,
                  )
                : null,
            child: Text(
              reset ? l10n.syncResetAction : l10n.syncKeyRemoveAction,
            ),
          ),
        ],
      ),
    );
  }
}
