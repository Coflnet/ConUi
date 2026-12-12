import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../backup/restore_screen.dart';
import '../l10n/gen/app_localizations.dart';
import '../services/interaction_feedback.dart';
import '../services/sync_service.dart';
import 'account_required_dialog.dart';
import 'sync_progress_indicator.dart';
import 'sync_password_field.dart'
    if (dart.library.js_interop) 'sync_password_field_web.dart';

Future<bool> syncWithPrompts(BuildContext context) async {
  final sync = context.read<SyncService>();
  if (sync.isSyncing) return false;
  if (sync.needsSignIn && !await showAccountRequiredDialog(context)) {
    return false;
  }
  if (!context.mounted) return false;
  var ready = await sync.prepareEncryption();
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
  if (!ready && sync.needsEncryptionPassword) {
    success =
        await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (_) => _UnlockSyncDialog(sync: sync),
        ) ??
        false;
  } else if (ready) {
    try {
      await sync.forceFullSync();
      success = sync.lastError == null && !sync.needsSignIn && sync.isUnlocked;
    } catch (_) {
      success = false;
    }
  }
  if (context.mounted && success) {
    context.read<InteractionFeedback?>()?.play(FeedbackCue.success);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(AppLocalizations.of(context).homeSyncComplete)),
    );
  } else if (context.mounted &&
      !sync.needsEncryptionPassword &&
      !sync.needsSignIn) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          sync.lastError?.contains('storage_unavailable') == true
              ? AppLocalizations.of(context).syncStorageUnavailable
              : AppLocalizations.of(context).settingsSyncRecovery,
        ),
        action: SnackBarAction(
          label: AppLocalizations.of(context).commonRetry,
          onPressed: () => syncWithPrompts(context),
        ),
      ),
    );
  }
  return success;
}

class _UnlockSyncDialog extends StatefulWidget {
  final SyncService sync;
  const _UnlockSyncDialog({required this.sync});

  @override
  State<_UnlockSyncDialog> createState() => _UnlockSyncDialogState();
}

class _UnlockSyncDialogState extends State<_UnlockSyncDialog> {
  final _password = TextEditingController();
  final _form = GlobalKey<FormState>();
  bool _busy = false;
  bool _failed = false;
  bool _original = false;

  Future<void> _unlock() async {
    if (_busy || !_form.currentState!.validate()) return;
    setState(() {
      _busy = true;
      _failed = false;
    });
    try {
      await widget.sync.recoverAndSync(_password.text, useOriginal: _original);
      if (!widget.sync.isUnlocked) throw StateError('Sync did not unlock');
      TextInput.finishAutofillContext();
      if (mounted) Navigator.pop(context, widget.sync.lastError == null);
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _busy = false);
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
                if (_failed)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(
                      widget.sync.lastError?.contains('storage_unavailable') ==
                              true
                          ? l10n.syncStorageUnavailable
                          : l10n.syncUnlockFailed,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ),
                if (_busy)
                  Padding(
                    padding: const EdgeInsets.only(top: 16),
                    child: SyncProgressIndicator(sync: widget.sync),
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
