import { callNative } from '../../src/internal/call.js';
import { native } from '../../src/native/loader.js';

export type StateRecordType =
  | 'Index'
  | 'LoadoutIndex'
  | 'Journal'
  | 'Preparation'
  | 'Receipt'
  | 'ResourceRef'
  | 'SubtreeJournal';

export const canonicalState = (type: StateRecordType, bytes: Uint8Array): Uint8Array =>
  callNative(() => native.internalCanonicalState(type, bytes));
