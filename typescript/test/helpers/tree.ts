import { lstat, mkdir, readFile, readdir, readlink, symlink, writeFile } from 'node:fs/promises';
import { dirname, join } from 'node:path';

export type TreeEntry = string | null | { readonly link: string };
export type Tree = Readonly<Record<string, TreeEntry>>;

export async function plant(root: string, tree: Tree): Promise<void> {
  for (const [name, entry] of Object.entries(tree)) {
    const path = join(root, name);
    await mkdir(dirname(path), { recursive: true });
    if (entry === null) {
      await mkdir(path, { recursive: true });
    } else if (typeof entry === 'string') {
      await writeFile(path, entry);
    } else {
      await symlink(entry.link, path);
    }
  }
}

export async function readTree(root: string, name = '.'): Promise<Tree> {
  const path = join(root, name);
  const stats = await lstat(path).catch(() => null);
  if (stats === null) {
    return {};
  }
  if (stats.isSymbolicLink()) {
    return { [name]: { link: await readlink(path) } };
  }
  if (stats.isFile()) {
    return { [name]: await readFile(path, 'utf8') };
  }
  const children = await readdir(path);
  if (children.length === 0) {
    return { [name]: null };
  }
  const below = await Promise.all(children.map((child) => readTree(root, join(name, child))));
  return Object.fromEntries(below.flatMap((tree) => Object.entries(tree)));
}

export async function identity(path: string): Promise<readonly bigint[]> {
  const { dev, ino } = await lstat(path, { bigint: true });
  return [dev, ino];
}

export async function signature(path: string): Promise<readonly bigint[]> {
  const { dev, ino, mtimeNs } = await lstat(path, { bigint: true });
  return [dev, ino, mtimeNs];
}
