import 'package:flutter/material.dart';

import '../data/backup_envelope.dart';

Future<String?> askBackupPassword(
  BuildContext context, {
  required bool confirm,
  bool includesCredentials = false,
}) => showDialog<String>(
  context: context,
  barrierDismissible: false,
  builder: (_) => BackupPasswordDialog(
    confirm: confirm,
    includesCredentials: includesCredentials,
  ),
);

class BackupPasswordDialog extends StatefulWidget {
  const BackupPasswordDialog({
    super.key,
    required this.confirm,
    this.includesCredentials = false,
  });
  final bool confirm, includesCredentials;
  @override
  State<BackupPasswordDialog> createState() => _BackupPasswordDialogState();
}

class _BackupPasswordDialogState extends State<BackupPasswordDialog> {
  final _password = TextEditingController(), _confirm = TextEditingController();
  bool _visible = false;
  String _error = '';
  void _submit() {
    try {
      validateBackupPassword(_password.text);
      if (widget.confirm && _password.text != _confirm.text) {
        throw const FormatException('两次输入的密码不一致');
      }
      Navigator.pop(context, _password.text);
    } on FormatException catch (e) {
      setState(() => _error = e.message);
    }
  }

  @override
  void dispose() {
    _password.dispose();
    _confirm.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.confirm ? '设置备份密码' : '输入备份密码'),
    content: SingleChildScrollView(
      child: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              widget.confirm
                  ? (widget.includesCredentials
                        ? '此备份包含可用 API 密钥，必须设置密码。密码不会保存，忘记后无法恢复这份备份。'
                        : '密码只用于本次备份，不会保存在软件中。忘记密码将无法恢复这份备份。')
                  : '密码只用于打开这份备份，不会保存。验证通过后才显示恢复预览。',
            ),
            const SizedBox(height: 12),
            TextField(
              key: const ValueKey('backup-password'),
              controller: _password,
              obscureText: !_visible,
              autocorrect: false,
              enableSuggestions: false,
              maxLength: 1024,
              decoration: InputDecoration(
                labelText: '备份密码',
                suffixIcon: IconButton(
                  tooltip: _visible ? '隐藏密码' : '显示密码',
                  onPressed: () => setState(() => _visible = !_visible),
                  icon: Icon(
                    _visible ? Icons.visibility_off : Icons.visibility,
                  ),
                ),
              ),
              onSubmitted: widget.confirm ? null : (_) => _submit(),
            ),
            if (widget.confirm)
              TextField(
                key: const ValueKey('backup-password-confirm'),
                controller: _confirm,
                obscureText: !_visible,
                autocorrect: false,
                enableSuggestions: false,
                maxLength: 1024,
                decoration: const InputDecoration(labelText: '再次输入密码'),
                onSubmitted: (_) => _submit(),
              ),
            if (_error.isNotEmpty)
              Text(
                _error,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        onPressed: _submit,
        child: Text(widget.confirm ? '创建密码备份' : '解锁备份'),
      ),
    ],
  );
}
