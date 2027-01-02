import { mkdir, readFile, realpath, rename, rm, stat, symlink, writeFile } from 'node:fs/promises';
import { dirname, relative } from 'node:path';
import { describe, expect, test } from 'vitest';
import {
  Bundle,
  BundleIdentity,
  Command,
  DirectoryStore,
  EnvRef,
  McpArtifact,
  MemoryStore,
  SkillArtifact,
  TreeContent,
  ValueError,
  applyLoadout,
  discoverLoadout,
  fileEntry,
  inspectLoadoutRemoval,
  previewLoadout,
  previewLoadoutGuardedRemoval,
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

interface GuardRetainedVector {
  readonly skill: string;
  readonly manifest: string;
  readonly profile: string;
  readonly profile_manifest: string;
  readonly source_name: string;
  readonly skill_path: string;
}

interface GuardMutations {
  readonly delete?: readonly string[];
  readonly move?: readonly { readonly from: string; readonly to: string }[];
  readonly write?: Readonly<Record<string, string>>;
  readonly symlink?: Readonly<Record<string, string>>;
}

interface SkillRemovalGuardVector {
  readonly name: string;
  readonly files: Readonly<Record<string, string>>;
  readonly source: string;
  readonly harnesses: readonly Agent[];
  readonly after_install?: GuardMutations;
  readonly replace_modified: boolean;
  readonly code: string | null;
  readonly retained: readonly GuardRetainedVector[];
  readonly policy_kept: boolean;
  readonly policy_manifest?: string;
}

const document = fixture('loadout.json') as
  | {
      readonly discovery: readonly DiscoveryVector[];
      readonly mcp_previews: readonly PreviewVector[];
      readonly skill_lifecycles: readonly SkillVector[];
      readonly skill_removal_guards: readonly SkillRemovalGuardVector[];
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

async function applyGuardMutations(root: string, mutations: GuardMutations | undefined) {
  if (mutations === undefined) {
    return;
  }
  for (const path of mutations.delete ?? []) {
    await rm(`${root}/${path}`, { recursive: true, force: true });
  }
  for (const move of mutations.move ?? []) {
    const to = `${root}/${move.to}`;
    await mkdir(dirname(to), { recursive: true });
    await rename(`${root}/${move.from}`, to);
  }
  for (const [path, contents] of Object.entries(mutations.write ?? {})) {
    const target = `${root}/${path}`;
    await mkdir(dirname(target), { recursive: true });
    await writeFile(target, substitute(contents, root), 'utf8');
  }
  for (const [path, target] of Object.entries(mutations.symlink ?? {})) {
    const link = `${root}/${path}`;
    await mkdir(dirname(link), { recursive: true });
    await symlink(`${root}/${target}`, link);
  }
}

describe('loadout.json skill_removal_guards', () => {
  test.each(document?.skill_removal_guards ?? [])('$name', async (vector) => {
    const root = await realpath(await fixtureRoot());
    await writeFiles(root, vector.files);
    const home = `${root}/home`;
    const store = new MemoryStore();
    const text = '---\nname: review\ndescription: Review\n---\n';
    const tree = new TreeContent([fileEntry('SKILL.md', Buffer.from(text))]);
    const bundle = Bundle.fromArtifacts(new BundleIdentity('toolbox', '1'), [
      new SkillArtifact('skill', 'review', tree),
    ]);
    const found = await discoverLoadout({ home, environment: {} });
    if (found.status !== 'available') {
      throw new Error(`discovery was ${found.status}`);
    }
    const destination = found.setup.select(vector.source, vector.harnesses);
    const first = await previewLoadout(bundle, destination, store, { platform: 'macos' });
    expect((await applyLoadout(first)).lifecycle.status).toBe('applied');
    await applyGuardMutations(root, vector.after_install);
    const inspection = await inspectLoadoutRemoval('toolbox', first.location, store, { home });
    expect(Object.isFrozen(inspection)).toBe(true);
    expect(Object.isFrozen(inspection.retainedPolicies)).toBe(true);
    for (const entry of inspection.retainedPolicies) {
      expect(Object.isFrozen(entry)).toBe(true);
    }
    const expectedRetained = await Promise.all(
      vector.retained.map(async (item) => ({
        skill: item.skill,
        manifest: await realpath(`${root}/${item.manifest}`),
        profile: item.profile,
        profileManifest: await realpath(`${root}/${item.profile_manifest}`),
        sourceName: item.source_name,
        skillPath: await realpath(`${root}/${item.skill_path}`),
      })),
    );
    expect(inspection.retainedPolicies).toEqual(expectedRetained);
    expect(inspection.diagnostic?.code ?? null).toBe(
      vector.code === 'skill-policy-retained' ? null : vector.code,
    );
    const plan = await previewLoadoutGuardedRemoval('toolbox', first.location, store, {
      home,
      replaceModified: vector.replace_modified,
    });
    expect(plan.diagnostic?.code ?? null).toBe(vector.code);
    const policyRel = vector.policy_manifest ?? 'setup/loadout.toml';
    if (vector.code !== null) {
      expect(plan.applicable).toBe(false);
      if (vector.code === 'skill-policy-retained') {
        const firstRetained = expectedRetained[0];
        if (!firstRetained) {
          throw new Error(`expected retained policy for ${vector.name}`);
        }
        expect(plan.diagnostic?.message).toBe(
          `Skill policy for '${firstRetained.skill}' is still used by source '${firstRetained.sourceName}' in profile '${firstRetained.profile}'`,
        );
        expect(plan.diagnostic?.path).toBe(firstRetained.skillPath);
        expect(plan.lifecycle.error?.code).toBe('conflict');
      } else {
        expect(plan.lifecycle.error?.code).toBe(
          vector.code === 'concurrent-change' ? 'concurrent_change' : 'unsupported',
        );
      }
      expect((await applyLoadout(plan)).lifecycle.status).toBe('failed');
    } else {
      expect(plan.applicable).toBe(true);
      expect((await applyLoadout(plan)).lifecycle.status).toBe('applied');
      await expect(stat(`${first.location.sourcePath}/skills/review/SKILL.md`)).rejects.toThrow();
    }
    const manifest = await readFile(`${root}/${policyRel}`, 'utf8');
    expect(manifest.includes('skills.review')).toBe(vector.policy_kept);
  });

  test('detects concurrent profile and skill changes and checks wrapper contracts', async () => {
    const root = await realpath(await fixtureRoot());
    await writeFiles(root, {
      'home/.config/loadout/config.toml': "source = '{root}/setup'\n",
      'setup/loadout.toml':
        "[[source]]\nname = 'local'\npath = '.'\n[[source]]\nname = 'shared'\npath = '../shared'\n[claude]\n",
    });
    await mkdir(`${root}/shared`, { recursive: true });
    const home = `${root}/home`;
    const store = await DirectoryStore.open(`${root}/state`);
    const text = '---\nname: review\ndescription: Review\n---\n';
    const tree = new TreeContent([fileEntry('SKILL.md', Buffer.from(text))]);
    const bundle = Bundle.fromArtifacts(new BundleIdentity('toolbox', '1'), [
      new SkillArtifact('skill', 'review', tree),
    ]);
    const found = await discoverLoadout({ home, environment: {} });
    if (found.status !== 'available') {
      throw new Error(`discovery was ${found.status}`);
    }
    const first = await previewLoadout(bundle, found.setup.select('local', ['claude']), store, {
      platform: 'macos',
    });
    expect((await applyLoadout(first)).lifecycle.status).toBe('applied');

    await expect(
      inspectLoadoutRemoval('toolbox', first.location, store, { home: 'relative/home' }),
    ).rejects.toBeInstanceOf(ValueError);
    await expect(
      previewLoadoutGuardedRemoval('toolbox', first.location, store, { home: 'relative/home' }),
    ).rejects.toBeInstanceOf(ValueError);

    const aborted = new AbortController();
    aborted.abort(new Error('cancelled'));
    await expect(
      inspectLoadoutRemoval('toolbox', first.location, store, { home, signal: aborted.signal }),
    ).rejects.toThrow('cancelled');

    const planProfile = await previewLoadoutGuardedRemoval('toolbox', first.location, store, {
      home,
    });
    expect(planProfile.applicable).toBe(true);
    await writeFiles(root, {
      'work-ext/skills/review/SKILL.md': '# review\n',
      'setup/work.toml':
        "extends = 'default'\n[[source]]\nname = 'work-ext'\npath = '../work-ext'\n",
    });
    const resProfile = (await applyLoadout(planProfile)).lifecycle;
    expect(resProfile.status).toBe('failed');
    expect(resProfile.error?.code).toBe('concurrent_change');
    expect(await readFile(`${root}/setup/loadout.toml`, 'utf8')).toContain('skills.review');

    await rm(`${root}/setup/work.toml`);
    const planSkill = await previewLoadoutGuardedRemoval('toolbox', first.location, store, {
      home,
    });
    expect(planSkill.applicable).toBe(true);
    await writeFiles(root, { 'shared/skills/review/SKILL.md': '# review\n' });
    const resSkill = (await applyLoadout(planSkill)).lifecycle;
    expect(resSkill.status).toBe('failed');
    expect(resSkill.error?.code).toBe('concurrent_change');
    expect(await readFile(`${root}/setup/loadout.toml`, 'utf8')).toContain('skills.review');
  });
});
