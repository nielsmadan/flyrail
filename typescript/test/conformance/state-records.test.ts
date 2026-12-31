import { describe, expect, test } from 'vitest';
import { ValueError } from 'flyrail';
import { canonicalState, type StateRecordType } from '../helpers/conformance.js';
import { fixture } from '../helpers/fixtures.js';
import { encodeRecord, relocated } from '../helpers/state-records.js';
import { tempRoot } from '../helpers/temp.js';

interface NamedRecord {
  readonly name: string;
  readonly record: unknown;
}

interface StateDocument {
  readonly receipts: readonly NamedRecord[];
  readonly journals: readonly NamedRecord[];
  readonly preparations: readonly NamedRecord[];
  readonly transactions: readonly { readonly name: string; readonly journal: string }[];
}

const document = fixture('configurations.json') as StateDocument | undefined;
const activation = fixture('loadout-activation.json') as
  | {
      readonly records: readonly {
        readonly name: string;
        readonly decode: 'Index' | 'LoadoutIndex' | null;
        readonly utf8: string;
      }[];
    }
  | undefined;

describe.skipIf(activation === undefined)('loadout-activation.json state records', () => {
  const decodable =
    activation?.records.flatMap(({ name, decode, utf8 }) =>
      decode === null ? [] : [{ name, decode, utf8 }],
    ) ?? [];
  test.each(decodable)('$name retains the exact canonical bytes', ({ decode, utf8 }) => {
    const input = new TextEncoder().encode(utf8);
    expect(canonicalState(decode, input)).toEqual(input);
  });
  const rejected = activation?.records.filter(({ decode }) => decode === null) ?? [];
  test.each(rejected)('$name is rejected by the wrapper decoder', ({ utf8 }) => {
    const input = new TextEncoder().encode(utf8);
    expect(() => canonicalState('LoadoutIndex', input)).toThrow(ValueError);
  });
});

const containers = fixture('containers.json') as
  | {
      readonly records: readonly {
        readonly name: string;
        readonly valid: boolean;
        readonly utf8: string;
      }[];
    }
  | undefined;

describe.skipIf(containers === undefined)('containers.json records', () => {
  const records = containers?.records ?? [];
  test.each(records.filter(({ valid }) => valid))(
    '$name retains the exact canonical bytes',
    ({ utf8 }) => {
      const input = new TextEncoder().encode(utf8);
      expect(canonicalState('SubtreeJournal', input)).toEqual(input);
    },
  );
  test.each(records.filter(({ valid }) => !valid))('$name is rejected', ({ utf8 }) => {
    const input = new TextEncoder().encode(utf8);
    expect(() => canonicalState('SubtreeJournal', input)).toThrow(ValueError);
  });
  test('are present', () => {
    expect(records.length).toBeGreaterThan(0);
  });
});

describe.skipIf(document === undefined)('configurations.json state records', () => {
  const groups: readonly (readonly [string, StateRecordType, readonly NamedRecord[]])[] = [
    ['receipts', 'Receipt', document?.receipts ?? []],
    ['journals', 'Journal', document?.journals ?? []],
    ['preparations', 'Preparation', document?.preparations ?? []],
  ];

  test.each(groups)('%s are present', (_, __, records) => {
    expect(records.length).toBeGreaterThan(0);
  });

  describe.each(groups)('%s', (_, type, records) => {
    test.each(records.map((entry) => [entry.name, entry] as const))(
      '%s canonicalizes to a fixed point',
      async (__, entry) => {
        const root = await tempRoot();
        const first = canonicalState(type, encodeRecord(await relocated(entry.record, root)));
        expect(canonicalState(type, first)).toEqual(first);
      },
    );
  });

  test.each((document?.transactions ?? []).map((vector) => [vector.name, vector] as const))(
    'transaction %s names a journal that canonicalizes',
    async (_, vector) => {
      const journal = document?.journals.find((entry) => entry.name === vector.journal);
      expect(journal).toBeDefined();
      const root = await tempRoot();
      const canonical = canonicalState(
        'Journal',
        encodeRecord(await relocated(journal?.record, root)),
      );
      expect(canonicalState('Journal', canonical)).toEqual(canonical);
    },
  );
});
