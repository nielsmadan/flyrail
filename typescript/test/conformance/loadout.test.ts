import { readFile } from 'node:fs/promises';
import { relative } from 'node:path';
import { describe, expect, test } from 'vitest';
import {
  Bundle,
  BundleIdentity,
  Command,
  EnvRef,
  McpArtifact,
  MemoryStore,
  SkillArtifact,
  TreeContent,
  applyLoadout,
  discoverLoadout,
  fileEntry,
  previewLoadout,
  previewLoadoutRemoval,
  type Agent,
} from 'flyrail';
import { fixture } from '../helpers/fixtures.js';
import { fixtureRoot, substitute, writeFiles } from '../helpers/loadout.js';

interface DiscoveryVector {
  readonly name: string;
  readonly files: Readonly<Record<string, string>>;
  readonly env?: Readonly<Record<string, string>>;
  readonly status: 'absent' | 'available' | 'invalid';
  readonly code?: string;
  readonly profile?: string;
  readonly chain?: readonly string[];
  readonly sources?: readonly string[];
  readonly source_paths?: readonly string[];
  readonly harnesses?: readonly Agent[];
  readonly instruction_path?: string;
  readonly instruction_key?: readonly string[];
}

interface PreviewVector {
  readonly name: string;
  readonly files: Readonly<Record<string, string>>;
  readonly harnesses: readonly Agent[];
  readonly code?: string | null;
  readonly env_reference?: boolean;
}

interface SkillVector {
  readonly name: string;
  readonly files: Readonly<Record<string, string>>;
  readonly harnesses: readonly Agent[];
  readonly updated_harnesses: readonly Agent[];
  readonly code: string | null;
  readonly installed?: string;
  readonly updated?: string;
}

const document = fixture('loadout.json') as
  | {
      readonly discovery: readonly DiscoveryVector[];
      readonly mcp_previews: readonly PreviewVector[];
      readonly skill_lifecycles: readonly SkillVector[];
    }
  | undefined;

describe('loadout.json discovery', () => {
  test.each(document?.discovery ?? [])('$name', async (vector) => {
    const root = await fixtureRoot();
    await writeFiles(root, vector.files);
    const environment = Object.fromEntries(
      Object.entries(vector.env ?? {}).map(([key, value]) => [key, substitute(value, root)]),
    );
    const found = await discoverLoadout({ home: `${root}/home`, environment });
    expect(found.status).toBe(vector.status);
    if (found.status === 'invalid') {
      expect(found.diagnostic.code).toBe(vector.code);
    }
    if (found.status !== 'available') {
      return;
    }
    const { setup } = found;
    expect(setup.profile).toBe(vector.profile);
    expect(setup.profileChain.map((path) => relative(root, path))).toEqual(vector.chain);
    expect(setup.sources.map((source) => source.name)).toEqual(vector.sources);
    expect(setup.harnesses.map((harness) => harness.agent)).toEqual(vector.harnesses);
    if (vector.source_paths !== undefined) {
      expect(setup.sources.map((source) => relative(root, source.path))).toEqual(
        vector.source_paths,
      );
    }
    if (vector.instruction_path !== undefined) {
      expect(
        setup.selectors.map((selector) => [relative(root, selector.manifest), selector.key]),
      ).toEqual([[vector.instruction_path, vector.instruction_key]]);
    }
  });
});

describe('loadout.json mcp_previews', () => {
  test.each(document?.mcp_previews ?? [])('$name', async (vector) => {
    const root = await fixtureRoot();
    await writeFiles(root, vector.files);
    const found = await discoverLoadout({ home: `${root}/home`, environment: {} });
    if (found.status !== 'available') {
      throw new Error(`discovery was ${found.status}`);
    }
    const destination = found.setup.select('local', vector.harnesses);
    const environment = vector.env_reference === true ? { TOKEN: new EnvRef('REVIEW_TOKEN') } : {};
    const bundle = Bundle.fromArtifacts(new BundleIdentity('toolbox', '1'), [
      new McpArtifact('server', 'review', new Command(['review'], environment)),
    ]);
    const proposal = await previewLoadout(bundle, destination, new MemoryStore(), {
      platform: 'macos',
    });
    expect(proposal.applicable).toBe(vector.code === null || vector.code === undefined);
    if (vector.code !== null && vector.code !== undefined) {
      expect(proposal.diagnostic?.code).toBe(vector.code);
    }
  });
});

describe('loadout.json skill_lifecycles', () => {
  test.each(document?.skill_lifecycles ?? [])('$name', async (vector) => {
    const root = await fixtureRoot();
    await writeFiles(root, vector.files);
    const store = new MemoryStore();
    const text = '---\nname: review\ndescription: Review\n---\n';
    const tree = new TreeContent([fileEntry('SKILL.md', Buffer.from(text))]);
    const bundle = Bundle.fromArtifacts(new BundleIdentity('toolbox', '1'), [
      new SkillArtifact('skill', 'review', tree),
    ]);
    const plan = async (harnesses: readonly Agent[]) => {
      const found = await discoverLoadout({ home: `${root}/home`, environment: {} });
      if (found.status !== 'available') {
        throw new Error(`discovery was ${found.status}`);
      }
      const destination = found.setup.select('local', harnesses);
      return previewLoadout(bundle, destination, store, { platform: 'macos' });
    };
    const manifest = () => readFile(`${root}/setup/loadout.toml`, 'utf8');
    const first = await plan(vector.harnesses);
    expect(first.diagnostic?.code ?? null).toBe(vector.code);
    if (vector.code !== null) {
      return;
    }
    expect((await applyLoadout(first)).lifecycle.status).toBe('applied');
    expect(await manifest()).toBe(vector.installed);
    const update = await plan(vector.updated_harnesses);
    expect((await applyLoadout(update)).lifecycle.status).toBe('applied');
    expect(await manifest()).toBe(vector.updated);
    const removal = await previewLoadoutRemoval('toolbox', first.location, store);
    expect((await applyLoadout(removal)).lifecycle.status).toBe('applied');
    expect(await manifest()).toBe(vector.files['setup/loadout.toml']);
  });
});
