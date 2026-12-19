import { readFile, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { describe, expect, test } from 'vitest';
import {
  AssetRef,
  Bundle,
  BundleIdentity,
  Command,
  Dependency,
  InstructionArtifact,
  McpArtifact,
  SupportAsset,
  TreeContent,
  applyLoadout,
  applyLoadoutConfirmation,
  discoverLoadout,
  fileEntry,
  inspectLoadoutActivation,
  previewLoadout,
  previewLoadoutConfirmation,
  recoverLoadout,
  type LoadoutLocation,
  type LoadoutPreview,
  type StateStore,
} from 'flyrail';
import { callNative } from '../src/internal/call.js';
import type { NativeLockHold } from '../src/native/binding.js';
import { native } from '../src/native/loader.js';
import { exists } from './helpers/files.js';
import { holdLock, storeUnder } from './helpers/lifecycle.js';
import { fixtureRoot, writeFiles } from './helpers/loadout.js';

const timeout = 30_000;
const original = "# keep me\n[[source]]\nname='local'\npath='.'\n[claude]\ninstructions=[]\n";

const prepare = async (
  locked: boolean,
): Promise<{
  root: string;
  store: StateStore;
  location: LoadoutLocation;
  proposal: LoadoutPreview;
  lock: () => Promise<NativeLockHold>;
  hold: NativeLockHold | null;
}> => {
  const root = await fixtureRoot();
  await writeFiles(root, {
    'home/.config/loadout/config.toml': "source='{root}/source'\n",
    'source/loadout.toml': original,
  });
  const found = await discoverLoadout({ home: join(root, 'home'), environment: {} });
  if (found.status !== 'available') {
    throw new Error(`discovery was ${found.status}`);
  }
  const store = await storeUnder(root);
  const bundle = Bundle.fromArtifacts(new BundleIdentity('loadout-probe', 'autumn'), [
    new InstructionArtifact('guide', 'Read the diff.\n'),
  ]);
  const destination = found.setup.select('local', ['claude']);
  const { location } = destination;
  const { contextDigest } = location.installation(store);
  const lock = (): Promise<NativeLockHold> =>
    holdLock(store, `index/loadout-probe/${contextDigest}`);
  const hold = locked ? await lock() : null;
  const proposal = await previewLoadout(bundle, destination, store, { platform: 'macos' });
  return { root, store, location, proposal, lock, hold };
};

const held = async (): Promise<{
  root: string;
  proposal: LoadoutPreview;
  hold: NativeLockHold;
}> => {
  const { root, proposal, hold } = await prepare(true);
  if (hold === null) {
    throw new Error('lock was not held');
  }
  return { root, proposal, hold };
};

const sourceText = (root: string): Promise<string> =>
  readFile(join(root, 'source/loadout.toml'), 'utf8');

const abortAfter = (controller: AbortController, reason: Error): void => {
  setTimeout(() => {
    controller.abort(reason);
  }, 100);
};

const releaseAfter = (hold: NativeLockHold): void => {
  setTimeout(() => {
    hold.release();
  }, 150);
};

describe('loadout apply cancellation', () => {
  test(
    'an abort during a blocked applyLoadout rejects with the reason and writes nothing',
    async () => {
      const { root, proposal, hold } = await held();
      try {
        const controller = new AbortController();
        const reason = new Error('stop');
        abortAfter(controller, reason);
        await expect(
          applyLoadout(proposal, { lockTimeoutMs: 10_000, signal: controller.signal }),
        ).rejects.toBe(reason);
      } finally {
        hold.release();
      }
      expect(await sourceText(root)).toBe(original);
    },
    timeout,
  );

  test(
    'a short lock timeout fails applyLoadout as busy and writes nothing',
    async () => {
      const { root, proposal, hold } = await held();
      try {
        const result = await applyLoadout(proposal, { lockTimeoutMs: 100 });
        expect(result.lifecycle.status).toBe('failed');
        expect(result.lifecycle.error?.code).toBe('busy');
      } finally {
        hold.release();
      }
      expect(await sourceText(root)).toBe(original);
    },
    timeout,
  );

  test(
    'applyLoadout waits within its lock timeout for a lock released meanwhile',
    async () => {
      const { proposal, hold } = await held();
      try {
        releaseAfter(hold);
        const result = await applyLoadout(proposal, { lockTimeoutMs: 10_000 });
        expect(result.lifecycle.status).toBe('applied');
      } finally {
        hold.release();
      }
    },
    timeout,
  );
});

describe('loadout recover cancellation', () => {
  const installed = async (): Promise<{
    root: string;
    store: StateStore;
    location: LoadoutLocation;
    lock: () => Promise<NativeLockHold>;
    applied: string;
  }> => {
    const { root, store, location, proposal, lock } = await prepare(false);
    const result = await applyLoadout(proposal);
    if (result.lifecycle.status !== 'applied') {
      throw new Error(`setup apply was ${result.lifecycle.status}`);
    }
    return { root, store, location, lock, applied: await sourceText(root) };
  };

  test(
    'an abort during a blocked recoverLoadout rejects with the reason and writes nothing',
    async () => {
      const { root, store, location, lock, applied } = await installed();
      const hold = await lock();
      try {
        const controller = new AbortController();
        const reason = new Error('stop');
        abortAfter(controller, reason);
        await expect(
          recoverLoadout('loadout-probe', location, store, {
            lockTimeoutMs: 10_000,
            signal: controller.signal,
          }),
        ).rejects.toBe(reason);
      } finally {
        hold.release();
      }
      expect(await sourceText(root)).toBe(applied);
    },
    timeout,
  );

  test(
    'a short lock timeout fails recoverLoadout as busy',
    async () => {
      const { store, location, lock } = await installed();
      const hold = await lock();
      try {
        const result = await recoverLoadout('loadout-probe', location, store, {
          lockTimeoutMs: 100,
        });
        expect(result.lifecycle.status).toBe('failed');
        expect(result.lifecycle.error?.code).toBe('busy');
      } finally {
        hold.release();
      }
    },
    timeout,
  );

  test(
    'recoverLoadout waits within its lock timeout for a lock released meanwhile',
    async () => {
      const { store, location, lock } = await installed();
      const hold = await lock();
      try {
        releaseAfter(hold);
        const result = await recoverLoadout('loadout-probe', location, store, {
          lockTimeoutMs: 10_000,
        });
        expect(result.lifecycle.status).toBe('unchanged');
      } finally {
        hold.release();
      }
    },
    timeout,
  );
});

const runtime = (version: string): Bundle =>
  Bundle.fromArtifacts(
    new BundleIdentity('loadout-probe', version),
    [
      new McpArtifact(
        'review',
        'fixture-review',
        new Command(['fixture', new AssetRef('runtime', 'input')]),
      ),
    ],
    [
      new SupportAsset(
        'runtime',
        'mcp',
        new TreeContent([fileEntry('input', new TextEncoder().encode(version))]),
      ),
    ],
    [new Dependency('review', 'runtime')],
  );

async function runtimeUpdate() {
  const { root, store } = await prepare(false);
  const plan = async (version: string) => {
    const found = await discoverLoadout({ home: join(root, 'home'), environment: {} });
    if (found.status !== 'available') {
      throw new Error(`discovery was ${found.status}`);
    }
    return previewLoadout(runtime(version), found.setup.select('local', ['claude']), store, {
      platform: 'macos',
    });
  };
  const initial = await plan('A');
  expect((await applyLoadout(initial)).lifecycle.status).toBe('applied');
  const observe = () => inspectLoadoutActivation('loadout-probe', initial.location, store);
  return { root, store, location: initial.location, upgrade: await plan('B'), observe };
}

async function abortAtBarrier<T>(
  root: string,
  boundary: string,
  run: (signal: AbortSignal) => Promise<T>,
): Promise<T> {
  const ready = join(root, 'ready');
  const release = join(root, 'release');
  const controller = new AbortController();
  callNative(() => native.internalSetTransactionBarrier(boundary, ready, release, 10_000));
  const [result] = await Promise.all([
    run(controller.signal),
    (async () => {
      try {
        const deadline = performance.now() + 8000;
        while (!(await exists(ready)) && performance.now() < deadline) {
          await delay(5);
        }
        expect(await exists(ready)).toBe(true);
        controller.abort(new Error('stop after admission'));
      } finally {
        await writeFile(release, 'release\n');
      }
    })(),
  ]);
  return result;
}

describe('activation cancellation', () => {
  test('an already aborted source apply leaves activation untracked', async () => {
    const { root, store, location, proposal } = await prepare(false);
    const reason = new Error('stop before admission');
    const controller = new AbortController();
    controller.abort(reason);
    await expect(applyLoadout(proposal, { signal: controller.signal })).rejects.toBe(reason);
    expect(await store.keys('index/')).toEqual([]);
    expect(await sourceText(root)).toBe(original);
    expect(await inspectLoadoutActivation('loadout-probe', location, store)).toEqual({
      phase: 'untracked',
      token: null,
      retainedAssets: [],
      error: null,
    });
  });

  test('abort after update admission returns the settled generation with its old runtime retained', async () => {
    const { root, upgrade, observe } = await runtimeUpdate();
    const before = await observe();
    const result = await abortAtBarrier(root, 'resource-precondition', (signal) =>
      applyLoadout(upgrade, { signal }),
    );
    expect(result.lifecycle.status).toBe('applied');
    expect(result.lifecycle.observation.version).toBe('B');
    const observation = await observe();
    expect(observation.phase).toBe('pending');
    expect(observation.token?.activationId).toMatch(/^[0-9a-f]{32}$/);
    expect(observation.token).not.toEqual(before.token);
    const [retained] = observation.retainedAssets;
    if (retained === undefined) {
      throw new Error('expected a retained runtime');
    }
    expect(await readFile(join(retained, 'input'), 'utf8')).toBe('A');
  });

  test('an abort after confirmation dispatch cancels the native index lock wait', async () => {
    const { store, location, upgrade, observe } = await runtimeUpdate();
    expect((await applyLoadout(upgrade)).lifecycle.status).toBe('applied');
    const before = await observe();
    if (before.token === null || before.retainedAssets[0] === undefined) {
      throw new Error('expected pending activation with a retained runtime');
    }
    const plan = await previewLoadoutConfirmation(before.token, location, store);
    expect(plan.applicable).toBe(true);
    const hold = await holdLock(store, `index/loadout-probe/${before.token.contextDigest}`);
    try {
      const controller = new AbortController();
      const reason = new Error('stop while waiting for the index lock');
      const pending = applyLoadoutConfirmation(plan, {
        lockTimeoutMs: 2_000,
        signal: controller.signal,
      });
      abortAfter(controller, reason);
      await expect(pending).rejects.toBe(reason);
    } finally {
      hold.release();
    }
    expect(await observe()).toEqual(before);
    expect(await readFile(join(before.retainedAssets[0], 'input'), 'utf8')).toBe('A');
  });

  test('confirmation keeps the locked phase and freezes retirement failure diagnostics', async () => {
    const { store, location, upgrade, observe } = await runtimeUpdate();
    expect((await applyLoadout(upgrade)).lifecycle.status).toBe('applied');
    const { token, retainedAssets } = await observe();
    const [retained] = retainedAssets;
    if (token === null || retained === undefined) {
      throw new Error('expected pending activation with a retained runtime');
    }
    const keys = (await store.keys('resource/')).filter((key) => key.endsWith('/authority'));
    const authorities = await Promise.all(
      keys.map(async (key) => ({ key, value: await store.read(key) })),
    );
    const authority = authorities.find(
      ({ value }) => value !== null && Buffer.from(value).includes(JSON.stringify(retained)),
    );
    if (authority === undefined) {
      throw new Error('expected an authority for the retained runtime');
    }
    const lockKey = authority.key.slice(0, -'/authority'.length);
    const assertBusyPhase = async (phase: 'pending' | 'cleanup-pending') => {
      const plan = await previewLoadoutConfirmation(token, location, store);
      const hold = await holdLock(store, lockKey);
      try {
        const result = await applyLoadoutConfirmation(plan);
        expect(result.lifecycle.status).toBe('failed');
        expect(result.lifecycle.error?.code).toBe('busy');
        expect(result.activation).toEqual({
          phase,
          token: null,
          retainedAssets,
          error: result.lifecycle.error,
        });
      } finally {
        hold.release();
      }
    };
    await assertBusyPhase('pending');
    const plan = await previewLoadoutConfirmation(token, location, store);
    callNative(() => native.internalSetCasFault(lockKey, '/preparation', 0));
    const interrupted = await applyLoadoutConfirmation(plan);
    expect(interrupted.lifecycle.status).toBe('failed');
    const error = interrupted.lifecycle.resources.find(({ error }) => error !== null)?.error;
    expect(error).toMatchObject({
      code: 'concurrent_change',
      message: `${lockKey}/preparation: state changed`,
    });
    if (error == null) {
      throw new Error('expected a resource diagnostic');
    }
    expect(Reflect.set(error, 'message', 'caller edit')).toBe(false);
    expect(interrupted.lifecycle.error?.message).toBe(error.message);
    expect(interrupted.activation.token).toEqual(token);
    await assertBusyPhase('cleanup-pending');
  });

  test('abort after cleanup commits a receipt returns the full confirmation result', async () => {
    const { root, store, location, upgrade, observe } = await runtimeUpdate();
    expect((await applyLoadout(upgrade)).lifecycle.status).toBe('applied');
    const { token, retainedAssets } = await observe();
    if (token === null || retainedAssets[0] === undefined) {
      throw new Error('expected pending activation with a retained runtime');
    }
    const plan = await previewLoadoutConfirmation(token, location, store);
    const reason = new Error('stop before cleanup admission');
    const controller = new AbortController();
    controller.abort(reason);
    await expect(applyLoadoutConfirmation(plan, { signal: controller.signal })).rejects.toBe(
      reason,
    );
    expect((await observe()).token).toEqual(token);
    expect(await readFile(join(retainedAssets[0], 'input'), 'utf8')).toBe('A');
    const result = await abortAtBarrier(root, 'receipt-committed', (signal) =>
      applyLoadoutConfirmation(plan, { signal }),
    );
    expect(result.lifecycle.status).toBe('applied');
    expect(result.lifecycle.observation.version).toBe('B');
    expect(result.activation).toEqual({
      phase: 'confirmed',
      token,
      retainedAssets: [],
      error: null,
    });
    expect(await exists(retainedAssets[0])).toBe(false);
  });
});
