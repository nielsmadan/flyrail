import { readFileSync } from 'node:fs';
import {
  Bundle,
  DirectoryStore,
  LoadoutLocation,
  applyLoadout,
  applyLoadoutConfirmation,
  discoverLoadout,
  inspectLoadout,
  inspectLoadoutActivation,
  previewLoadout,
  previewLoadoutConfirmation,
  previewLoadoutRemoval,
  recoverLoadout,
  type InstallationResult,
  type LoadoutActivationObservation,
  type TargetError,
} from '../src/index.js';
import { callNative } from '../src/internal/call.js';
import { native } from '../src/native/loader.js';

interface Request {
  readonly action: 'apply' | 'remove' | 'recover' | 'confirm' | 'inspect';
  readonly fault: 'final-index' | 'second-retirement' | null;
  readonly bundle_id: string;
  readonly location: {
    readonly root: string;
    readonly profile: string;
    readonly source_name: string;
    readonly source_path: string;
  };
  readonly store: string;
  readonly home: string;
  readonly bundle: string | null;
  readonly token: {
    readonly bundle_id: string;
    readonly context_digest: string;
    readonly activation_id: string;
  } | null;
}

const diagnostic = (error: TargetError | null) =>
  error === null
    ? null
    : { code: error.code, message: error.message, path: error.path, errno: error.errno };

async function execute(request: Request) {
  const selected = request.location;
  const location = new LoadoutLocation(
    selected.root,
    selected.profile,
    selected.source_name,
    selected.source_path,
  );
  const store = await DirectoryStore.open(request.store);
  const id = request.bundle_id;
  let result: InstallationResult | undefined;
  let activation: LoadoutActivationObservation | undefined;
  if (request.fault === 'final-index') {
    callNative(() => native.internalSetCasFault('index/', '', 1));
  } else if (request.fault === 'second-retirement') {
    callNative(() => native.internalSetCasFault('resource/', '/preparation', 1));
  }
  switch (request.action) {
    case 'apply': {
      if (request.bundle === null) {
        throw new Error('missing bundle path');
      }
      const bundle = await Bundle.fromDirectory(request.bundle);
      const found = await discoverLoadout({ home: request.home, environment: {} });
      if (found.status !== 'available' || bundle.id !== id) {
        throw new Error('Loadout fixture discovery or bundle identity disagrees with request');
      }
      const destination = found.setup.select(location.sourceName, ['claude']);
      const plan = await previewLoadout(bundle, destination, store, {
        platform: process.platform === 'darwin' ? 'macos' : 'linux',
      });
      result = (await applyLoadout(plan)).lifecycle;
      break;
    }
    case 'remove':
      result = (await applyLoadout(await previewLoadoutRemoval(id, location, store))).lifecycle;
      break;
    case 'recover':
      result = (await recoverLoadout(id, location, store)).lifecycle;
      break;
    case 'confirm': {
      if (request.token === null) {
        throw new Error('missing activation token');
      }
      const token = {
        bundleId: request.token.bundle_id,
        contextDigest: request.token.context_digest,
        activationId: request.token.activation_id,
      };
      const confirmed = await applyLoadoutConfirmation(
        await previewLoadoutConfirmation(token, location, store),
      );
      result = confirmed.lifecycle;
      activation = confirmed.activation;
      break;
    }
    case 'inspect':
      break;
  }
  const source = result?.observation ?? (await inspectLoadout(id, location, store));
  activation ??= await inspectLoadoutActivation(id, location, store);
  const token = activation.token;
  return {
    status: result?.status ?? null,
    error: diagnostic(result?.error ?? null),
    source: { current: source.isCurrent, pending: source.pending, version: source.version },
    activation: {
      phase: activation.phase,
      token:
        token === null
          ? null
          : {
              bundle_id: token.bundleId,
              context_digest: token.contextDigest,
              activation_id: token.activationId,
            },
      retained_assets: activation.retainedAssets,
      error: diagnostic(activation.error),
    },
  };
}

const request = JSON.parse(readFileSync(0, 'utf8')) as Request;
process.stdout.write(JSON.stringify(await execute(request)) + '\n');
