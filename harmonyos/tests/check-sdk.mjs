import { readdirSync } from 'node:fs';
import { createRequire } from 'node:module';
import { join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const sdkPath = process.argv[2];
const publicSdk = process.argv[3] === '--without-scan-kit';
if (sdkPath === undefined) {
  console.error('Usage: node harmonyos/tests/check-sdk.mjs <ets SDK directory> [--without-scan-kit]');
  process.exit(2);
}

const sdk = resolve(sdkPath);
const loader = join(sdk, 'build-tools/ets-loader');
const require = createRequire(import.meta.url);
const ts = require(join(loader, 'node_modules/typescript'));
const sdkConfig = ts.readConfigFile(join(loader, 'tsconfig.esm.json'), ts.sys.readFile);
const project = fileURLToPath(new URL('..', import.meta.url));
const scanner = join(project, 'entry/src/main/ets/pages/CameraScanner.ets');
const componentDirectory = join(sdk, 'component');
const files = readdirSync(componentDirectory).filter(name => name.endsWith('.d.ts'))
  .map(name => join(componentDirectory, name));
const globals = join(project, 'sdk-timer-globals.d.ts');
files.push(globals, join(project, 'entry/src/main/ets/pages/Index.ets'),
  join(project, 'entry/src/main/ets/entryability/EntryAbility.ets'));

const config = ts.parseJsonConfigFileContent({
  compilerOptions: {
    target: 'es2022',
    lib: ['es2022'],
    module: 'es2022',
    moduleResolution: 'node',
    strict: true,
    strictPropertyInitialization: false,
    skipLibCheck: true,
    noEmit: true,
    experimentalDecorators: true,
    ets: sdkConfig.config?.compilerOptions?.ets,
    baseUrl: project,
    paths: {
      '@kit.*': [join(sdk, 'kits/@kit.*.d.ts')],
      '@ohos.*': [join(sdk, 'api/@ohos.*.d.ts')],
      'libmemolight_tls.so': ['entry/src/main/cpp/types/libmemolight_tls/index.d.ts']
    }
  },
  files
}, ts.sys, project);
const host = ts.createCompilerHost(config.options);
const originalSourceFile = host.getSourceFile;
const sdkGlobals = JSON.stringify(join(sdk, 'api/@internal/full/global'));
host.getSourceFile = (name, ...args) => {
  if (publicSdk && name === scanner) {
    // The public OpenHarmony SDK does not ship Huawei Scan Kit.
    return ts.createSourceFile(name, `
      import type { common } from '@kit.AbilityKit';
      export function canScanInvitations(): boolean { return false; }
      export async function scanInvitation(context: common.UIAbilityContext): Promise<string> {
        throw new Error('Scan Kit unavailable in the public SDK');
      }
    `, ts.ScriptTarget.ES2022);
  }
  if (name !== globals) {
    return originalSourceFile(name, ...args);
  }
  // Hvigor normally exposes these exported SDK functions as ArkTS runtime globals.
  const declarations = ['setTimeout', 'clearTimeout', 'canIUse']
    .map(name => `declare const ${name}: typeof import(${sdkGlobals}).${name};`).join('\n');
  return ts.createSourceFile(name, declarations, ts.ScriptTarget.ES2022);
};
const program = ts.createProgram(config.fileNames, config.options, host);
const diagnostics = [...config.errors, ...ts.getPreEmitDiagnostics(program)];
if (sdkConfig.error) {
  diagnostics.unshift(sdkConfig.error);
}
if (diagnostics.length > 0) {
  console.error(ts.formatDiagnostics(diagnostics, {
    getCanonicalFileName: name => name,
    getCurrentDirectory: () => project,
    getNewLine: () => '\n'
  }));
}
if (diagnostics.some(diagnostic => diagnostic.category === ts.DiagnosticCategory.Error)) {
  process.exitCode = 1;
} else {
  console.log(publicSdk ? 'HarmonyOS sources passed the public SDK type checker with Scan Kit excluded.' :
    'HarmonyOS app sources passed the SDK type checker.');
}
