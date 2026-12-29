#!/usr/bin/env node
'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { fileURLToPath, pathToFileURL } = require('node:url');

const TARGET_PACKAGES = ['material_ui', 'cupertino_ui'];

function walkDartFiles(dir, out = []) {
  if (!fs.existsSync(dir)) return out;
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) walkDartFiles(full, out);
    else if (entry.name.endsWith('.dart')) out.push(full);
  }
  return out;
}

function collectPackageRoots({ cwd = process.cwd(), env = process.env } = {}) {
  const roots = new Map();
  const addRoot = (name, dir) => {
    if (!dir || !fs.existsSync(path.join(dir, 'lib'))) return;
    const real = fs.realpathSync(dir);
    if (!roots.has(real)) roots.set(real, { name, root: real });
  };

  const configPath = path.resolve(cwd, '.dart_tool/package_config.json');
  if (fs.existsSync(configPath)) {
    const config = JSON.parse(fs.readFileSync(configPath, 'utf8'));
    const baseUrl = pathToFileURL(configPath);
    for (const pkg of config.packages ?? []) {
      if (TARGET_PACKAGES.includes(pkg.name) && pkg.rootUri) {
        addRoot(pkg.name, fileURLToPath(new URL(pkg.rootUri, baseUrl)));
      }
    }
  }

  const pubCache = env.PUB_CACHE || path.join(os.homedir(), '.pub-cache');
  const hostedDir = path.join(pubCache, 'hosted/pub.dev');
  if (fs.existsSync(hostedDir)) {
    for (const entry of fs.readdirSync(hostedDir, { withFileTypes: true })) {
      if (!entry.isDirectory()) continue;
      for (const pkgName of TARGET_PACKAGES) {
        if (entry.name.startsWith(`${pkgName}-`)) {
          addRoot(pkgName, path.join(hostedDir, entry.name));
        }
      }
    }
  }

  return [...roots.values()].sort((a, b) => a.root.localeCompare(b.root));
}

function armHasOhos(lines, index) {
  // Check the contiguous `||`-joined arm or stacked `case` labels.
  let start = index;
  while (start > 0) {
    const prev = lines[start - 1].trim();
    if (prev.length === 0 || prev.startsWith('//')) {
      start--;
      continue;
    }
    if (prev.endsWith('||') || /^case\s+TargetPlatform\.\w+\s*:/.test(prev)) {
      start--;
      continue;
    }
    break;
  }

  let end = index;
  while (end + 1 < lines.length) {
    const curr = lines[end].trim();
    const next = lines[end + 1].trim();
    if (curr.endsWith('||') || next.startsWith('||') || /^case\s+TargetPlatform\.\w+\s*:/.test(curr)) {
      end++;
      continue;
    }
    break;
  }

  for (let i = start; i <= end; i++) {
    if (lines[i].includes('TargetPlatform.ohos')) {
      return true;
    }
  }
  return enclosingSwitchHasOhos(lines, index);
}

function enclosingSwitchHasOhos(lines, index) {
  let depth = 0;
  let openLine = -1;
  for (let i = index; i >= 0; i--) {
    const text = lines[i].replace(/\/\/.*$/, '');
    for (let c = text.length - 1; c >= 0; c--) {
      const ch = text[c];
      if (ch === '}') depth++;
      else if (ch === '{') {
        if (depth === 0) {
          openLine = i;
          break;
        }
        depth--;
      }
    }
    if (openLine !== -1) break;
  }
  if (openLine === -1) return false;

  const headerWindow = lines.slice(Math.max(0, openLine - 2), openLine + 1).join(' ');
  if (!/\bswitch\s*\(/.test(headerWindow)) return false;

  let bodyDepth = 0;
  for (let i = openLine; i < lines.length; i++) {
    const text = lines[i].replace(/\/\/.*$/, '');
    for (let c = 0; c < text.length; c++) {
      const ch = text[c];
      if (ch === '{') bodyDepth++;
      else if (ch === '}') {
        bodyDepth--;
        if (bodyDepth === 0) return false;
      }
    }
    if (bodyDepth === 1 && lines[i].includes('TargetPlatform.ohos')) {
      return true;
    }
  }
  return false;
}

function isBooleanConditionLine(line) {
  return /\b(?:if|else\s+if|while|return|assert)\b|==|!=|&&|\?/.test(line);
}

function patchDartSource(source) {
  const hasCrlf = source.includes('\r\n');
  const lines = source.replace(/\r\n/g, '\n').split('\n');
  const out = [];
  let edits = 0;

  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];

    if (!line.includes('TargetPlatform.android')) {
      out.push(line);
      continue;
    }

    // (a) Statement switch case: `case TargetPlatform.android:`
    const stmtCaseMatch = /^([ \t]*)case\s+TargetPlatform\.android\s*:/.exec(line);
    if (stmtCaseMatch) {
      if (!armHasOhos(lines, i)) {
        out.push(`${stmtCaseMatch[1]}case TargetPlatform.ohos:`);
        edits++;
      }
      out.push(line);
      continue;
    }

    if (isBooleanConditionLine(line)) {
      out.push(line);
      continue;
    }

    if (line.includes('TargetPlatform.ohos') || armHasOhos(lines, i)) {
      out.push(line);
      continue;
    }

    // (b) Switch expression arm without `||`: `TargetPlatform.android =>`
    if (/\bTargetPlatform\.android\s*=>/.test(line) && !line.includes('||')) {
      out.push(
        line.replace(/\bTargetPlatform\.android(\s*=>)/, 'TargetPlatform.ohos || TargetPlatform.android$1'),
      );
      edits++;
      continue;
    }

    // (c) Switch pattern combinations:
    //   - `TargetPlatform.android ||`
    //   - `|| TargetPlatform.android` (followed by `||`, `=>`, `:`, or end of line)
    if (
      /^[ \t]*(?:case\s+)?TargetPlatform\.android\s*\|\|/.test(line) ||
      /\|\|\s*TargetPlatform\.android\s*(?:\|\||=>|:|$)/.test(line)
    ) {
      out.push(line.replace(/\bTargetPlatform\.android\b/, 'TargetPlatform.ohos || TargetPlatform.android'));
      edits++;
      continue;
    }

    out.push(line);
  }

  const next = out.join('\n');
  return {
    content: hasCrlf ? next.replace(/\n/g, '\r\n') : next,
    edits,
  };
}

function patchPubUiPackages({ cwd = process.cwd(), env = process.env, check = false, log = console.log } = {}) {
  const roots = collectPackageRoots({ cwd, env });
  let scannedFiles = 0;
  let changedFiles = 0;
  let totalEdits = 0;

  for (const { root } of roots) {
    for (const file of walkDartFiles(path.join(root, 'lib'))) {
      scannedFiles++;
      const original = fs.readFileSync(file, 'utf8');
      if (!original.includes('TargetPlatform.android')) continue;
      const result = patchDartSource(original);
      if (result.edits > 0 && result.content !== original) {
        changedFiles++;
        totalEdits += result.edits;
        if (!check) {
          fs.writeFileSync(file, result.content, 'utf8');
        }
      }
    }
  }

  const mode = check ? 'checked' : 'applied';
  log(
    `pub UI OHOS patch ${mode}: ${roots.length} package root(s), ${scannedFiles} Dart file(s) scanned, ${changedFiles} file(s) with ${totalEdits} edit(s).`,
  );
  return { packageCount: roots.length, scannedFiles, changedFiles, totalEdits };
}

function runSelfTest() {
  const samples = [
    {
      name: 'statement case (a)',
      input: [
        'switch (platform) {',
        '  case TargetPlatform.android:',
        '    return 1;',
        '  case TargetPlatform.iOS:',
        '    return 2;',
        '}',
      ].join('\n'),
      expected: [
        'switch (platform) {',
        '  case TargetPlatform.ohos:',
        '  case TargetPlatform.android:',
        '    return 1;',
        '  case TargetPlatform.iOS:',
        '    return 2;',
        '}',
      ].join('\n'),
    },
    {
      name: 'switch expression arm (b)',
      input: [
        'final ok = switch (platform) {',
        '  TargetPlatform.android => true,',
        '  _ => false,',
        '};',
      ].join('\n'),
      expected: [
        'final ok = switch (platform) {',
        '  TargetPlatform.ohos || TargetPlatform.android => true,',
        '  _ => false,',
        '};',
      ].join('\n'),
    },
    {
      name: 'pattern combinations (c) single & multi-line',
      input: [
        'final a = switch (platform) {',
        '  TargetPlatform.iOS || TargetPlatform.android || TargetPlatform.fuchsia => false,',
        '  TargetPlatform.android ||',
        '  TargetPlatform.linux => true,',
        '  _ => false,',
        '};',
      ].join('\n'),
      expected: [
        'final a = switch (platform) {',
        '  TargetPlatform.iOS || TargetPlatform.ohos || TargetPlatform.android || TargetPlatform.fuchsia => false,',
        '  TargetPlatform.ohos || TargetPlatform.android ||',
        '  TargetPlatform.linux => true,',
        '  _ => false,',
        '};',
      ].join('\n'),
    },
    {
      name: 'nullable TargetPlatform? typography style + multi-line tail',
      input: [
        'switch (platform) {',
        '  case TargetPlatform.fuchsia:',
        '  case TargetPlatform.android:',
        '  case null:',
        '    return base;',
        '  case TargetPlatform.iOS:',
        '    return ios;',
        '}',
        'final b = switch (platform) {',
        '  TargetPlatform.iOS ||',
        '  TargetPlatform.android => 14.0,',
        '  _ => 12.0,',
        '};',
      ].join('\n'),
      expected: [
        'switch (platform) {',
        '  case TargetPlatform.fuchsia:',
        '  case TargetPlatform.ohos:',
        '  case TargetPlatform.android:',
        '  case null:',
        '    return base;',
        '  case TargetPlatform.iOS:',
        '    return ios;',
        '}',
        'final b = switch (platform) {',
        '  TargetPlatform.iOS ||',
        '  TargetPlatform.ohos || TargetPlatform.android => 14.0,',
        '  _ => 12.0,',
        '};',
      ].join('\n'),
    },
    {
      name: 'leaves boolean conditions and already-patched arms untouched',
      input: [
        'if (platform == TargetPlatform.android || kIsWeb) {}',
        'switch (platform) {',
        '  case TargetPlatform.ohos:',
        '  case TargetPlatform.android:',
        '    break;',
        '}',
        'final c = switch (platform) {',
        '  TargetPlatform.ohos ||',
        '  TargetPlatform.android => true,',
        '  _ => false,',
        '};',
      ].join('\n'),
      expected: [
        'if (platform == TargetPlatform.android || kIsWeb) {}',
        'switch (platform) {',
        '  case TargetPlatform.ohos:',
        '  case TargetPlatform.android:',
        '    break;',
        '}',
        'final c = switch (platform) {',
        '  TargetPlatform.ohos ||',
        '  TargetPlatform.android => true,',
        '  _ => false,',
        '};',
      ].join('\n'),
    },
    {
      name: 'skips switch that already has a separate TargetPlatform.ohos arm',
      input: [
        'switch (platform) {',
        '  case TargetPlatform.ohos:',
        '    return 10;',
        '  case TargetPlatform.android:',
        '    return 20;',
        '}',
      ].join('\n'),
      expected: [
        'switch (platform) {',
        '  case TargetPlatform.ohos:',
        '    return 10;',
        '  case TargetPlatform.android:',
        '    return 20;',
        '}',
      ].join('\n'),
    },
  ];

  for (const sample of samples) {
    const first = patchDartSource(sample.input);
    assert.equal(first.content, sample.expected, `first pass mismatch: ${sample.name}`);
    const second = patchDartSource(first.content);
    assert.equal(second.edits, 0, `not idempotent: ${sample.name}`);
    assert.equal(second.content, sample.expected, `second pass mismatch: ${sample.name}`);
  }

  // Test real filesystem scan & idempotence against a temp PUB_CACHE.
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'patch-pub-ui-ohos-'));
  try {
    const fileA = path.join(tmpDir, 'hosted/pub.dev/material_ui-1.12.0/lib/src/a.dart');
    const fileB = path.join(tmpDir, 'hosted/pub.dev/cupertino_ui-1.1.7/lib/src/b.dart');
    fs.mkdirSync(path.dirname(fileA), { recursive: true });
    fs.mkdirSync(path.dirname(fileB), { recursive: true });
    fs.writeFileSync(fileA, 'switch (p) {\n  case TargetPlatform.android:\n    break;\n}\n', 'utf8');
    fs.writeFileSync(fileB, 'final x = switch (p) {\n  TargetPlatform.android => 1,\n  _ => 0,\n};\n', 'utf8');
    const pass1 = patchPubUiPackages({ cwd: tmpDir, env: { PUB_CACHE: tmpDir }, log: () => {} });
    assert.equal(pass1.packageCount, 2);
    assert.equal(pass1.changedFiles, 2);
    assert.equal(pass1.totalEdits, 2);
    const pass2 = patchPubUiPackages({ cwd: tmpDir, env: { PUB_CACHE: tmpDir }, log: () => {} });
    assert.equal(pass2.changedFiles, 0);
    assert.equal(pass2.totalEdits, 0);
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }

  console.log(`pub UI OHOS patch self-test PASSED (${samples.length} syntax cases + temp PUB_CACHE idempotence).`);
}

module.exports = { patchPubUiPackages, patchDartSource, collectPackageRoots };

if (require.main === module) {
  const args = process.argv.slice(2);
  try {
    if (args.includes('--self-test')) {
      runSelfTest();
    } else {
      patchPubUiPackages({ check: args.includes('--check') });
    }
  } catch (error) {
    console.error(`pub UI OHOS patch failed: ${error.message}`);
    process.exitCode = 1;
  }
}
