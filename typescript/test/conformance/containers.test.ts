import { chmod, rm } from 'node:fs/promises';
import { join } from 'node:path';
import { describe, expect, test } from 'vitest';
import {
  Bundle,
  BundleIdentity,
  InstallationTarget,
  InstructionArtifact,
  MemoryStore,
  RenderedArtifact,
  RenderedBundle,
  TreeContent,
  fileEntry,
  inspectInstallation,
  remove,
  sync,
} from 'flyrail';
import { fixture } from '../helpers/fixtures.js';
import { fixtureRoot } from '../helpers/loadout.js';
import { identity, plant, readTree, signature, type Tree } from '../helpers/tree.js';

interface Installation {
  readonly bundle: string;
  readonly version: string;
  readonly skills: Readonly<Record<string, string>>;
}

interface Outcome {
  readonly status: string;
  readonly code?: string;
  readonly tree?: Tree;
}

type Step =
  | { readonly write: Tree; readonly unreadable?: readonly string[] }
  | { readonly delete: readonly string[] }
  | { readonly inspect: string; readonly current: boolean }
  | (Outcome & { readonly install: Installation })
  | (Outcome & { readonly remove: { readonly bundle: string } });

interface LifecycleVector {
  readonly name: string;
  readonly tree: Tree;
  readonly unreadable?: readonly string[];
  readonly kept: readonly string[];
  readonly identity: readonly string[];
  readonly steps: readonly Step[];
}

const document = fixture('containers.json') as
  { readonly lifecycles: readonly LifecycleVector[] } | undefined;

const install = (root: string, request: Installation, target: InstallationTarget) => {
  const artifacts = Object.entries(request.skills).map(
    ([subtree, text]) =>
      new RenderedArtifact({
        id: subtree.replaceAll('/', '-').toLowerCase(),
        family: 'skills',
        destination: root,
        content: new TreeContent([fileEntry('SKILL.md', Buffer.from(text))]),
        subtree,
      }),
  );
  const bundle = Bundle.fromArtifacts(new BundleIdentity(request.bundle, request.version), [
    new InstructionArtifact('guide', 'text'),
  ]);
  return sync(bundle, new RenderedBundle(artifacts), target);
};

const lock = async (root: string, unreadable: readonly string[] = []): Promise<void> => {
  await Promise.all(unreadable.map((name) => chmod(join(root, name), 0)));
};

describe.skipIf(document === undefined)('containers.json lifecycles', () => {
  test('are present', () => {
    expect(document?.lifecycles.length).toBeGreaterThan(0);
  });

  test.each(document?.lifecycles ?? [])('$name', async (vector) => {
    const root = join(await fixtureRoot(), 'skills');
    await plant(root, vector.tree);
    await lock(root, vector.unreadable);
    const target = new InstallationTarget(new MemoryStore());
    const retained = () =>
      Promise.all([
        ...vector.kept.map((name) => signature(join(root, name))),
        ...vector.identity.map((name) => identity(join(root, name))),
      ]);
    const before = await retained();
    for (const step of vector.steps) {
      if ('write' in step) {
        await plant(root, step.write);
        await lock(root, step.unreadable);
        continue;
      }
      if ('delete' in step) {
        await Promise.all(step.delete.map((name) => rm(join(root, name), { recursive: true })));
        continue;
      }
      if ('inspect' in step) {
        const observed = await inspectInstallation(step.inspect, target);
        expect(observed.isCurrent).toBe(step.current);
        continue;
      }
      const result = await ('install' in step
        ? install(root, step.install, target)
        : remove(step.remove.bundle, target));
      expect([result.status, result.error?.code]).toEqual([step.status, step.code]);
      if (step.tree !== undefined) {
        expect(await readTree(root)).toEqual(step.tree);
      }
      expect(await retained()).toEqual(before);
    }
  });
});
