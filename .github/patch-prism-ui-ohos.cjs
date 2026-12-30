#!/usr/bin/env node
'use strict';

const fs = require('node:fs');
const path = require('node:path');

// Complete manifest of all 15 files under plugins/prism_ui/lib/ referencing
// TargetPlatform at prism_ui@c661c8040033daac613f12e8bedae0f4d061e69f.
const PATCHED_FILES = [
  {
    path: 'lib/theme_data.dart',
    edits: [
      {
        from: '  TargetPlatform.android ||\n  TargetPlatform.fuchsia => (family: \'Roboto\', fallback: null),',
        to: '  TargetPlatform.ohos ||\n  TargetPlatform.android ||\n  TargetPlatform.fuchsia => (family: \'Roboto\', fallback: null),',
        label: 'systemFontOf exhaustive switch',
      },
    ],
  },
  {
    path: 'lib/side_sheet.dart',
    edits: [
      {
        from: '      case TargetPlatform.android:\n      case TargetPlatform.fuchsia:',
        to: '      case TargetPlatform.ohos:\n      case TargetPlatform.android:\n      case TargetPlatform.fuchsia:',
        label: '_getRouteLabel exhaustive switch',
      },
    ],
  },
  {
    path: 'lib/scroll_behavior.dart',
    edits: [
      {
        from: '  TargetPlatform.android ||\n  TargetPlatform.iOS ||\n  TargetPlatform.fuchsia => true,',
        to: '  TargetPlatform.ohos ||\n  TargetPlatform.android ||\n  TargetPlatform.iOS ||\n  TargetPlatform.fuchsia => true,',
        label: 'isTouchPlatform exhaustive switch',
      },
      {
        from: '      TargetPlatform.android => StretchingOverscrollIndicator(',
        to: '      TargetPlatform.ohos ||\n      TargetPlatform.android => StretchingOverscrollIndicator(',
        label: 'buildOverscrollIndicator exhaustive switch',
      },
    ],
  },
  {
    path: 'lib/text_selection_controls.dart',
    edits: [
      {
        from: '  TargetPlatform.android ||\n  TargetPlatform.iOS ||\n  TargetPlatform.fuchsia => false,',
        to: '  TargetPlatform.ohos ||\n  TargetPlatform.android ||\n  TargetPlatform.iOS ||\n  TargetPlatform.fuchsia => false,',
        label: 'isDesktopPlatform exhaustive switch',
      },
      {
        from: '      TargetPlatform.android ||\n      TargetPlatform.iOS ||\n      TargetPlatform.fuchsia => _touchTextSelectionControls,',
        to: '      TargetPlatform.ohos ||\n      TargetPlatform.android ||\n      TargetPlatform.iOS ||\n      TargetPlatform.fuchsia => _touchTextSelectionControls,',
        label: 'textSelectionControlsFor exhaustive switch',
      },
    ],
  },
  {
    path: 'lib/tooltip.dart',
    edits: [
      {
        from: '      TargetPlatform.android ||\n      TargetPlatform.fuchsia ||\n      TargetPlatform.iOS => false,',
        to: '      TargetPlatform.ohos ||\n      TargetPlatform.android ||\n      TargetPlatform.fuchsia ||\n      TargetPlatform.iOS => false,',
        label: 'tooltip desktop exhaustive switch',
      },
    ],
  },
  {
    path: 'lib/text_field.dart',
    edits: [
      {
        from: '        defaultTargetPlatform == TargetPlatform.android &&\n            _effectiveController.text.isEmpty',
        to: '        (defaultTargetPlatform == TargetPlatform.android ||\n                defaultTargetPlatform == TargetPlatform.ohos) &&\n            _effectiveController.text.isEmpty',
        label: 'empty field loupe guard',
      },
    ],
  },
  {
    path: 'lib/liquid_glass.dart',
    introducesTargetPlatform: true,
    edits: [
      {
        from: '  static bool of(BuildContext context) => _of(context)?.enabled ?? false;',
        to: '  static bool of(BuildContext context) =>\n      defaultTargetPlatform != TargetPlatform.ohos &&\n      (_of(context)?.enabled ?? false);',
        label: 'disable LiquidGlassScope on OHOS',
      },
      {
        from: '    if (_program != null ||\n        _failed ||\n        !ui.ImageFilter.isShaderFilterSupported) {',
        to: '    if (defaultTargetPlatform == TargetPlatform.ohos ||\n        _program != null ||\n        _failed ||\n        !ui.ImageFilter.isShaderFilterSupported) {',
        label: 'skip liquid_glass FragmentProgram load on OHOS',
      },
    ],
  },
  {
    path: 'lib/liquid_glass_capture.dart',
    introducesTargetPlatform: true,
    edits: [
      {
        from: '  void _capture() {\n    _pass++;',
        to: '  void _capture() {\n    if (defaultTargetPlatform == TargetPlatform.ohos) {\n      return;\n    }\n    _pass++;',
        label: 'skip offscreen glass atlas snapshot and contrast bake on OHOS',
      },
    ],
  },
  {
    path: 'lib/bar_item_presence.dart',
    introducesTargetPlatform: true,
    edits: [
      {
        from: 'Widget _blurAbsent(double shown, Widget child) {\n  final sigma = _absentBlur * clampDouble(1 - shown, 0, 1);',
        to: 'Widget _blurAbsent(double shown, Widget child) {\n  if (defaultTargetPlatform == TargetPlatform.ohos) {\n    return child;\n  }\n  final sigma = _absentBlur * clampDouble(1 - shown, 0, 1);',
        label: 'skip ImageFilter.blur during bar item transitions on OHOS',
      },
    ],
  },
];

// Audited files referencing TargetPlatform that are already safe on OHOS
// (default wildcard branches, Map lookups, TargetPlatform.values, or intentionally
// Android-only sparkle ink).
const AUDITED_NOOP_FILES = [
  'lib/drag_back.dart',
  'lib/font.dart',
  'lib/icons/glyphs.dart',
  'lib/paged_sheet.dart',
  'lib/press_surface.dart',
  'lib/scaffold.dart',
  'lib/scroll.dart',
  'lib/selectable_text.dart',
  'lib/snap_sheet.dart',
];

function walkDartFiles(dir, out = []) {
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) walkDartFiles(full, out);
    else if (entry.name.endsWith('.dart')) out.push(full);
  }
  return out;
}

function normalizeEol(text) {
  return text.replace(/\r\n/g, '\n');
}

function patchPrismUi({
  rootDir = path.resolve(process.cwd(), 'plugins/prism_ui'),
  check = false,
  revert = false,
  log = console.log,
} = {}) {
  const libDir = path.join(rootDir, 'lib');
  if (!fs.existsSync(libDir)) {
    throw new Error(`prism_ui lib directory not found at ${libDir}`);
  }

  const found = walkDartFiles(libDir)
    .filter((file) => fs.readFileSync(file, 'utf8').includes('TargetPlatform'))
    .map((file) => path.relative(rootDir, file).split(path.sep).join('/'))
    .sort();

  const known = [
    ...PATCHED_FILES.map((item) => item.path),
    ...AUDITED_NOOP_FILES,
  ].sort();
  const requiredBeforePatch = [
    ...PATCHED_FILES.filter((item) => !item.introducesTargetPlatform).map((item) => item.path),
    ...AUDITED_NOOP_FILES,
  ].sort();

  const unexpected = found.filter((item) => !known.includes(item));
  const missing = requiredBeforePatch.filter((item) => !found.includes(item));
  if (unexpected.length > 0 || missing.length > 0) {
    throw new Error(
      `prism_ui TargetPlatform inventory drift: unexpected=[${unexpected.join(', ')}] missing=[${missing.join(', ')}]`,
    );
  }

  let changedFiles = 0;
  let totalEdits = 0;
  let alreadyTarget = 0;

  for (const fileSpec of PATCHED_FILES) {
    const fullPath = path.join(rootDir, fileSpec.path);
    const raw = fs.readFileSync(fullPath, 'utf8');
    const hasCrlf = raw.includes('\r\n');
    let content = normalizeEol(raw);
    const original = content;

    for (const edit of fileSpec.edits) {
      const source = revert ? edit.to : edit.from;
      const target = revert ? edit.from : edit.to;
      const patchedCount = content.split(edit.to).length - 1;
      const baseCount = content.split(edit.from).length - 1;
      if (!revert && patchedCount === 1) {
        alreadyTarget++;
        continue;
      }
      if (revert && patchedCount === 0 && baseCount === 1) {
        alreadyTarget++;
        continue;
      }
      const sourceCount = content.split(source).length - 1;
      if (sourceCount !== 1) {
        throw new Error(
          `Patch context mismatch in ${fileSpec.path} (${edit.label}): expected 1 occurrence, found ${sourceCount} (patchedCount: ${patchedCount}, baseCount: ${baseCount})`,
        );
      }
      content = content.replace(source, target);
      totalEdits++;
    }

    if (content !== original) {
      changedFiles++;
      if (!check) {
        fs.writeFileSync(fullPath, hasCrlf ? content.replace(/\n/g, '\r\n') : content, 'utf8');
      }
    }
  }

  const mode = check ? 'checked' : revert ? 'reverted' : 'applied';
  log(
    `prism_ui OHOS patch ${mode}: ${found.length}/${known.length} TargetPlatform files verified (${PATCHED_FILES.length} patchable, ${AUDITED_NOOP_FILES.length} audited no-op), ${changedFiles} file(s) with ${totalEdits} edit(s), ${alreadyTarget} edit(s) already in target state.`,
  );
  return {
    verifiedCount: found.length,
    patchedFileCount: PATCHED_FILES.length,
    noopFileCount: AUDITED_NOOP_FILES.length,
    changedFiles,
    totalEdits,
    alreadyTarget,
  };
}

module.exports = { patchPrismUi, PATCHED_FILES, AUDITED_NOOP_FILES };

if (require.main === module) {
  const args = process.argv.slice(2);
  const check = args.includes('--check');
  const revert = args.includes('--revert');
  try {
    patchPrismUi({ check, revert });
  } catch (error) {
    console.error(`prism_ui OHOS patch failed: ${error.message}`);
    process.exitCode = 1;
  }
}
