import 'package:flutter/material.dart';

import '../l10n/gen/app_localizations.dart';
import 'backup_exceptions.dart';

Future<T?> showBackupPasswordDialog<T>(
  BuildContext context, {
  required Future<T> Function(String) submit,
  bool confirm = false,
  bool syncKey = false,
}) => showDialog<T>(
  context: context,
  barrierDismissible: false,
  builder: (context) =>
      _BackupPasswordDialog(submit: submit, confirm: confirm, syncKey: syncKey),
);

class _BackupPasswordDialog<T> extends StatefulWidget {
  final Future<T> Function(String) submit;
  final bool confirm;
  final bool syncKey;

  const _BackupPasswordDialog({
    required this.submit,
    required this.confirm,
    required this.syncKey,
  });

  @override
  State<_BackupPasswordDialog<T>> createState() =>
      _BackupPasswordDialogState<T>();
}

class _BackupPasswordDialogState<T> extends State<_BackupPasswordDialog<T>> {
  final _form = GlobalKey<FormState>();
  final _password = TextEditingController();
  bool _busy = false;
  Object? _error;

  Future<void> _submit() async {
    if (_busy || !_form.currentState!.validate()) return;
    setState(() {
      _error = null;
      _busy = true;
    });
    try {
      final result = await widget.submit(_password.text);
      if (mounted) Navigator.of(context).pop(result);
    } catch (error) {
      if (mounted) {
        setState(() {
          _error = error;
          _busy = false;
        });
      }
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
    return PopScope(
      canPop: !_busy,
      child: AlertDialog(
        title: Text(
          widget.syncKey
              ? l10n.syncKeyBackupTitle
              : widget.confirm
              ? l10n.backupEncrypt
              : l10n.backupUnlock,
        ),
        scrollable: true,
        content: Form(
          key: _form,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (widget.confirm) ...[
                Text(
                  widget.syncKey
                      ? l10n.syncKeyBackupHint
                      : l10n.backupPasswordKeep,
                ),
                const SizedBox(height: 12),
              ],
              TextFormField(
                controller: _password,
                decoration: InputDecoration(
                  labelText: l10n.backupPasswordLabel,
                ),
                obscureText: true,
                autocorrect: false,
                enableSuggestions: false,
                autofocus: true,
                enabled: !_busy,
                validator: (value) {
                  if (value == null || value.trim().isEmpty) {
                    return l10n.backupPasswordRequired;
                  }
                  if (widget.confirm && value.trim().runes.length < 10) {
                    return l10n.backupPasswordTooShort;
                  }
                  return null;
                },
                textInputAction: widget.confirm
                    ? TextInputAction.next
                    : TextInputAction.done,
                onFieldSubmitted: widget.confirm ? null : (_) => _submit(),
              ),
              if (widget.confirm)
                TextFormField(
                  decoration: InputDecoration(
                    labelText: l10n.backupConfirmPassword,
                  ),
                  obscureText: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  enabled: !_busy,
                  validator: (value) => value == _password.text
                      ? null
                      : l10n.backupPasswordMismatch,
                  onFieldSubmitted: (_) => _submit(),
                ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Text(
                    widget.syncKey
                        ? l10n.syncKeyBackupFailed
                        : switch (_error) {
                            BackupPasswordException() =>
                              l10n.backupPasswordFailed,
                            UnsupportedBackupVersionException() =>
                              l10n.backupRestoreVersionRecovery,
                            _ => l10n.backupRestoreInvalidRecovery,
                          },
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
              if (_busy)
                const Padding(
                  padding: EdgeInsets.only(top: 12),
                  child: LinearProgressIndicator(),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: _busy ? null : () => Navigator.pop(context),
            child: Text(l10n.commonCancel),
          ),
          FilledButton(
            onPressed: _busy ? null : _submit,
            child: Text(
              widget.confirm ? l10n.commonContinue : l10n.backupUnlock,
            ),
          ),
        ],
      ),
    );
  }
}
