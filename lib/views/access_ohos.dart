import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/features/form/form.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

final _packageNamePattern = RegExp(r'^[a-zA-Z]\w*(\.[a-zA-Z]\w*)+$');

List<Package> definedPackagesToList(Map<String, String> definedPackages) {
  return definedPackages.entries
      .map(
        (entry) => Package(
          packageName: entry.key,
          label: entry.value.isNotEmpty ? entry.value : entry.key,
          system: false,
          internet: true,
          lastUpdateTime: 0,
        ),
      )
      .toList();
}

({List<String> valid, int invalidCount}) parseAccessPackageNames(String text) {
  final valid = <String>{};
  var invalidCount = 0;
  for (final rawLine in text.split(RegExp(r'\r?\n'))) {
    final line = rawLine.trim();
    if (line.isEmpty || line.startsWith('#')) {
      continue;
    }
    for (final token in line.split(RegExp(r'[,;\s]+'))) {
      final candidate = token.trim();
      if (candidate.isEmpty) continue;
      if (_packageNamePattern.hasMatch(candidate)) {
        valid.add(candidate);
      } else {
        invalidCount++;
      }
    }
  }
  return (valid: valid.toList(), invalidCount: invalidCount);
}

Future<bool> pickOhosPackagesFromSystem(WidgetRef ref) async {
  final picked = await ref
      .read(systemActionProvider.notifier)
      .pickPackagesByAntifraudPicker();
  if (picked.isEmpty) {
    return false;
  }
  final currentDefined = Map<String, String>.from(
    ref.read(definedPackagesProvider),
  );
  for (final package in picked) {
    // Preserve custom labels already saved by the user; never drop old items.
    currentDefined.putIfAbsent(
      package.packageName,
      () => package.label.isNotEmpty ? package.label : package.packageName,
    );
  }
  ref.read(definedPackagesProvider.notifier).value = currentDefined;
  ref.read(accessControlStateProvider.notifier).update((state) {
    final merged = Set<String>.from(state.currentList)
      ..addAll(picked.map((package) => package.packageName));
    return state.copyWithNewList(merged.toList());
  });
  return true;
}

Future<bool> editOhosDefinedPackages(
  BuildContext context,
  WidgetRef ref,
) async {
  final appLocalizations = context.appLocalizations;
  final currentList = ref.read(accessControlStateProvider).currentList;
  final entries = Map<String, String>.from(ref.read(definedPackagesProvider));
  for (final bundleName in currentList) {
    final trimmed = bundleName.trim();
    if (trimmed.isNotEmpty) {
      entries.putIfAbsent(trimmed, () => trimmed);
    }
  }
  final result = await showFormSheet<Map<String, String>>(
    context: context,
    builder: (_) => MapEditView(
      title: appLocalizations.manualEditPackages,
      description: appLocalizations.manualEditPackagesHint,
      entries: entries,
      titleBuilder: (item) =>
          Text(item.value.isNotEmpty ? item.value : item.key),
      subtitleBuilder: (item) => Text(item.key),
    ),
  );
  if (result == null) {
    return false;
  }
  final cleaned = <String, String>{};
  for (final entry in result.entries) {
    final key = entry.key.trim();
    if (key.isEmpty) continue;
    final value = entry.value.trim();
    cleaned[key] = value.isNotEmpty ? value : key;
  }
  final removed = entries.keys.toSet().difference(cleaned.keys.toSet());
  ref.read(definedPackagesProvider.notifier).value = cleaned;
  if (removed.isNotEmpty) {
    ref.read(accessControlStateProvider.notifier).update(
      (props) => props.copyWith(
        acceptList: props.acceptList
            .where((item) => !removed.contains(item))
            .toList(),
        rejectList: props.rejectList
            .where((item) => !removed.contains(item))
            .toList(),
      ),
    );
  }
  return true;
}

Future<({int imported, int invalidCount})?> importPackagesFromClipboard(
  WidgetRef ref, {
  required String emptyMessage,
}) async {
  final data = await Clipboard.getData('text/plain');
  final text = data?.text;
  if (text == null || text.trim().isEmpty) {
    throw MessageException(emptyMessage);
  }
  final parsed = parseAccessPackageNames(text);
  if (parsed.valid.isEmpty) {
    throw MessageException(emptyMessage);
  }
  if (system.isOhos) {
    final defined = Map<String, String>.from(ref.read(definedPackagesProvider));
    for (final bundleName in parsed.valid) {
      defined.putIfAbsent(bundleName, () => bundleName);
    }
    ref.read(definedPackagesProvider.notifier).value = defined;
    ref.read(accessControlStateProvider.notifier).update((state) {
      final merged = Set<String>.from(state.currentList)..addAll(parsed.valid);
      return state.copyWithNewList(merged.toList());
    });
  } else {
    ref
        .read(accessControlStateProvider.notifier)
        .update((state) => state.copyWithNewList(parsed.valid));
  }
  return (imported: parsed.valid.length, invalidCount: parsed.invalidCount);
}

Future<void> promptRestartOhosVpnIfRunning(
  BuildContext context,
  WidgetRef ref,
) async {
  if (!system.isOhos) {
    return;
  }
  final running = await ref.read(ohosVpnRunningProvider.future);
  if (!running || !context.mounted) {
    return;
  }
  final freshOptions = await ref.read(vpnOptionsProvider.future);
  if (!context.mounted) {
    return;
  }
  final appLocalizations = context.appLocalizations;
  final shouldRestart = await dialogs.showMessage(
    context: context,
    title: appLocalizations.restart,
    message: TextSpan(text: appLocalizations.vpnConfigChangeDetected),
    confirmText: appLocalizations.restart,
    cancelText: appLocalizations.cancel,
  );
  if (shouldRestart != true || !context.mounted) {
    return;
  }
  final setup = ref.read(setupActionProvider.notifier);
  final observedRun = ref.read(androidServiceViewProvider).last?.run;
  if (observedRun != null) {
    await setup.restartVpn((options: freshOptions.effective, id: observedRun));
    return;
  }
  await setup.setRunning(false);
  await setup.setRunning(true);
}

class OhosAccessControlBar extends StatelessWidget {
  const OhosAccessControlBar({
    super.key,
    required this.accessControl,
    required this.topPadding,
    required this.onModeChanged,
    required this.onPickFromSystem,
    required this.onManualEdit,
  });

  final AccessControlProps accessControl;
  final double topPadding;
  final ValueChanged<AccessControlMode> onModeChanged;
  final VoidCallback onPickFromSystem;
  final VoidCallback onManualEdit;

  @override
  Widget build(BuildContext context) {
    final l10n = context.appLocalizations;
    final colorScheme = context.colorScheme;
    final isWhitelist = accessControl.mode == AccessControlMode.acceptSelected;
    return Padding(
      padding: EdgeInsets.fromLTRB(16, topPadding, 16, 8),
      child: DecoratedBox(
        decoration: ShapeDecoration(
          color: colorScheme.surfaceContainerLow,
          shape: AppShape.all(12),
        ),
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Column(
            spacing: 8,
            children: [
              Row(
                spacing: 8,
                children: [
                  Expanded(
                    child: _OhosModeChip(
                      label: l10n.whitelistMode,
                      selected: isWhitelist,
                      onPressed: () {
                        if (!isWhitelist) {
                          onModeChanged(AccessControlMode.acceptSelected);
                        }
                      },
                    ),
                  ),
                  Expanded(
                    child: _OhosModeChip(
                      label: l10n.blacklistMode,
                      selected: !isWhitelist,
                      onPressed: () {
                        if (isWhitelist) {
                          onModeChanged(AccessControlMode.rejectSelected);
                        }
                      },
                    ),
                  ),
                ],
              ),
              Row(
                spacing: 8,
                children: [
                  Expanded(
                    child: _OhosActionChip(
                      glyph: AppGlyphs.appsList,
                      label: l10n.pickAppsFromSystem,
                      onPressed: onPickFromSystem,
                    ),
                  ),
                  Expanded(
                    child: _OhosActionChip(
                      glyph: AppGlyphs.edit,
                      label: l10n.manualEditPackages,
                      onPressed: onManualEdit,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _OhosModeChip extends StatelessWidget {
  const _OhosModeChip({
    required this.label,
    required this.selected,
    required this.onPressed,
  });

  final String label;
  final bool selected;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final colorScheme = context.colorScheme;
    return PressSurface(
      fill: selected
          ? colorScheme.primaryContainer
          : colorScheme.surfaceContainerHigh,
      foreground: selected
          ? colorScheme.onPrimaryContainer
          : colorScheme.onSurfaceVariant,
      shape: AppShape.all(10),
      selected: selected,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
      onPressed: onPressed,
      child: Center(
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: AppTextStyle.footnote.of(context, emphasized: selected),
        ),
      ),
    );
  }
}

class _OhosActionChip extends StatelessWidget {
  const _OhosActionChip({
    required this.glyph,
    required this.label,
    required this.onPressed,
  });

  final Glyph glyph;
  final String label;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final colorScheme = context.colorScheme;
    return PressSurface(
      fill: colorScheme.surfaceContainerHigh,
      foreground: colorScheme.onSurface,
      shape: AppShape.all(10),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
      onPressed: onPressed,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        spacing: 6,
        children: [
          GlyphIcon(glyph, size: 16),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppTextStyle.footnote.of(context, emphasized: true),
            ),
          ),
        ],
      ),
    );
  }
}

class OhosPackageLeading extends StatelessWidget {
  const OhosPackageLeading({super.key, required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final colorScheme = context.colorScheme;
    final trimmed = label.trim();
    final initial = trimmed.isNotEmpty
        ? String.fromCharCode(trimmed.runes.first).toUpperCase()
        : '';
    return SizedBox.square(
      dimension: 40,
      child: DecoratedBox(
        decoration: ShapeDecoration(
          color: colorScheme.primaryContainer,
          shape: AppShape.all(10),
        ),
        child: Center(
          child: initial.isNotEmpty
              ? Text(
                  initial,
                  maxLines: 1,
                  style: AppTextStyle.headline
                      .of(context, emphasized: true)
                      .copyWith(color: colorScheme.onPrimaryContainer),
                )
              : GlyphIcon(
                  AppGlyphs.appsList,
                  size: 20,
                  color: colorScheme.onPrimaryContainer,
                ),
        ),
      ),
    );
  }
}

class EasyTierConflictBanner extends StatelessWidget {
  const EasyTierConflictBanner({super.key, this.topPadding});

  final double? topPadding;

  @override
  Widget build(BuildContext context) {
    final colorScheme = context.colorScheme;
    return Padding(
      padding: EdgeInsets.fromLTRB(
        16,
        topPadding ?? context.contentTopPadding,
        16,
        8,
      ),
      child: DecoratedBox(
        decoration: ShapeDecoration(
          color: colorScheme.errorContainer.opacity60,
          shape: AppShape.all(12),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 10,
            children: [
              GlyphIcon(
                AppGlyphs.warning,
                size: 18,
                color: colorScheme.onErrorContainer,
              ),
              Expanded(
                child: Text(
                  context.appLocalizations.accessControlEasyTierWarning,
                  style: AppTextStyle.footnote
                      .of(context)
                      .copyWith(color: colorScheme.onErrorContainer),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
