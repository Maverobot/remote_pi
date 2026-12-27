import 'package:app/domain/entities/session_group.dart';
import 'package:app/ui/core/themes/themes.dart';
import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';

import '../states/home_state.dart';
import '../viewmodels/home_viewmodel.dart';
import 'session_drag.dart';

class NewGroupButton extends StatelessWidget {
  const NewGroupButton({super.key});

  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: 'New group',
    icon: Icon(LucideIcons.folderPlus, color: context.colors.muted2),
    onPressed: () async {
      final name = await _promptGroupName(context);
      if (name != null && context.mounted) {
        await context.read<HomeViewModel>().createGroup(name);
      }
    },
  );
}

Future<String?> _promptGroupName(BuildContext context, {String? initial}) {
  var name = initial ?? '';
  return showDialog<String>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setState) => AlertDialog(
        backgroundColor: ctx.colors.bg,
        title: Text(initial == null ? 'Create group' : 'Rename group'),
        content: TextFormField(
          initialValue: initial,
          autofocus: true,
          decoration: const InputDecoration(hintText: 'Group name'),
          onChanged: (value) => setState(() => name = value.trim()),
          onFieldSubmitted: (_) {
            if (name.isNotEmpty) Navigator.pop(ctx, name);
          },
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: name.isEmpty ? null : () => Navigator.pop(ctx, name),
            child: Text(initial == null ? 'Create' : 'Save'),
          ),
        ],
      ),
    ),
  );
}

Future<void> _pickGroup(
  BuildContext context,
  HomeViewModel vm,
  HomeItem item,
  int? currentId,
) async {
  final state = vm.state;
  if (state is! HomeList) return;
  final groups = state.sessionGroups.groups
      .where((g) => g.id != currentId)
      .toList();
  final choice = await showModalBottomSheet<int>(
    context: context,
    backgroundColor: context.colors.bg,
    builder: (ctx) => SafeArea(
      child: ListView.builder(
        shrinkWrap: true,
        itemCount: groups.length + 1,
        itemBuilder: (_, i) {
          if (i == 0) {
            return ListTile(
              leading: const Icon(LucideIcons.plus),
              title: const Text('Create new group…'),
              onTap: () => Navigator.pop(ctx, 0),
            );
          }
          final group = groups[i - 1];
          return ListTile(
            title: Text(group.name),
            onTap: () => Navigator.pop(ctx, group.id),
          );
        },
      ),
    ),
  );
  if (!context.mounted || choice == null) return;
  if (choice != 0) {
    await vm.moveSession(item, choice);
    return;
  }
  final name = await _promptGroupName(context);
  if (name != null && context.mounted) await vm.createGroup(name, item: item);
}

void showSessionMenu(
  BuildContext context,
  HomeItem item, {
  required int? groupId,
  required bool isLive,
  required VoidCallback onRename,
  required VoidCallback onDelete,
}) {
  final vm = context.read<HomeViewModel>();
  showModalBottomSheet<void>(
    context: context,
    backgroundColor: context.colors.bg,
    builder: (sheetCtx) {
      final colors = sheetCtx.colors;
      return SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            ListTile(
              leading: Icon(LucideIcons.folder, color: colors.accent),
              title: Text(groupId == null ? 'Add to group…' : 'Move to group…'),
              onTap: () {
                Navigator.pop(sheetCtx);
                _pickGroup(context, vm, item, groupId);
              },
            ),
            if (groupId != null)
              ListTile(
                leading: const Icon(LucideIcons.minus),
                title: const Text('Remove from group'),
                onTap: () {
                  Navigator.pop(sheetCtx);
                  vm.moveSession(item, null);
                },
              ),
            if (item.placeholder == null) ...[
              ListTile(
                leading: Icon(LucideIcons.pencil, color: colors.accent),
                title: Text(
                  'Rename session',
                  style: TextStyle(color: colors.text),
                ),
                onTap: () {
                  Navigator.pop(sheetCtx);
                  onRename();
                },
              ),
              ListTile(
                leading: Icon(
                  LucideIcons.trash2,
                  color: isLive ? colors.muted : colors.error,
                ),
                enabled: !isLive,
                title: Text(
                  'Delete session (local only)',
                  style: TextStyle(color: isLive ? colors.muted : colors.text),
                ),
                subtitle: isLive
                    ? Text(
                        'Only available when the room is offline',
                        style: TextStyle(color: colors.muted, fontSize: 11),
                      )
                    : null,
                onTap: isLive
                    ? null
                    : () {
                        Navigator.pop(sheetCtx);
                        onDelete();
                      },
              ),
            ],
          ],
        ),
      );
    },
  );
}

class SessionGroupHeader extends StatelessWidget {
  const SessionGroupHeader({
    super.key,
    required this.group,
    required this.count,
  });

  final SessionGroup group;
  final int count;

  @override
  Widget build(BuildContext context) => SessionDropTarget(
    groupId: group.id,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 20, right: 6, top: 6),
          child: Row(
            children: [
              Icon(LucideIcons.folder, size: 16, color: context.colors.accent),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  group.name,
                  style: context.typo.sansBody.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 8),
              Text('$count', style: context.typo.monoSmall),
              PopupMenuButton<String>(
                tooltip: 'Group options',
                itemBuilder: (_) => const [
                  PopupMenuItem(value: 'rename', child: Text('Rename')),
                  PopupMenuItem(value: 'dissolve', child: Text('Dissolve')),
                ],
                onSelected: (action) => _manage(context, action),
              ),
            ],
          ),
        ),
        if (group.members.isEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
            child: Text(
              'Long-press a session to add it to this group.',
              style: context.typo.monoSmall,
            ),
          ),
      ],
    ),
  );

  Future<void> _manage(BuildContext context, String action) async {
    final vm = context.read<HomeViewModel>();
    if (action == 'rename') {
      final name = await _promptGroupName(context, initial: group.name);
      if (name != null && context.mounted) await vm.renameGroup(group.id, name);
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Dissolve group?'),
        content: Text(
          'Dissolve “${group.name}”? Sessions return to their machines and will not be deleted.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text('Dissolve', style: TextStyle(color: ctx.colors.error)),
          ),
        ],
      ),
    );
    if (confirmed == true && context.mounted) await vm.dissolveGroup(group.id);
  }
}

class GroupSuggestionRow extends StatelessWidget {
  const GroupSuggestionRow({super.key, required this.suggestion});

  final GroupSuggestion suggestion;

  @override
  Widget build(BuildContext context) {
    final vm = context.read<HomeViewModel>();
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20),
      child: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text(
            'Group the ${suggestion.members.length} “${suggestion.name}” sessions?',
            style: context.typo.sansBody,
          ),
          TextButton(
            onPressed: () => vm.acceptSuggestion(suggestion),
            child: const Text('Create'),
          ),
          TextButton(
            onPressed: () => vm.dismissSuggestion(suggestion),
            child: const Text('Dismiss'),
          ),
        ],
      ),
    );
  }
}
