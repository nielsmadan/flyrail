#![allow(clippy::expect_used, clippy::indexing_slicing, clippy::panic)]

use super::{
    AnyJournal, Journal, ResourceLockGuard, SubtreeChange, SubtreeJournal, preparation_key,
    read_record, receipt_key, recover, touch, transaction_ancestors, write_record,
};
use crate::artifacts::{Artifact, Family, InstructionArtifact};
use crate::authority::{ResourceAuthority, transaction_path};
use crate::bundle::Bundle;
use crate::codec::{decode, encode};
use crate::configuration::InstallationTarget;
use crate::content::{Content, TreeContent};
use crate::editors::{Acquisition, DocumentProvenance};
use crate::json::Json;
use crate::lifecycle::{inspect_installation, remove, sync};
use crate::models::{BundleEntry, BundleIdentity};
use crate::observations::ErrorCode;
use crate::rendered::{RenderedArtifact, RenderedBundle};
use crate::resource_io::{observe, resource_path};
use crate::resource_models::{Node, Preparation, Receipt, ResourceKind, ResourceRef, Revision};
use crate::resource_plan::rebase_node;
use crate::state::resource_key;
use crate::stores::{DirectoryStore, StateStore as _};
use crate::test_support::{TempRoot, checkout_temp_dir, fixture};
use std::collections::BTreeMap;
use std::fs;
use std::os::unix::fs::{DirBuilderExt as _, MetadataExt as _, PermissionsExt as _, symlink};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

#[derive(Debug, Eq, PartialEq)]
enum Entry {
    Text(String),
    Link(String),
    Empty,
}

type Tree = BTreeMap<String, Entry>;
type Identity = (u64, u64, Option<(i64, i64)>);

fn run_cases(section: &str, run: fn(&Json)) {
    let Some(vectors) = fixture("containers.json") else {
        eprintln!("skipping: shared fixtures are unavailable");
        return;
    };
    let cases = array(&vectors, section);
    assert!(!cases.is_empty(), "{section} has no cases");
    let failed = cases
        .iter()
        .filter(|case| {
            let passed = catch_unwind(AssertUnwindSafe(|| run(case))).is_ok();
            println!(
                "{section}/{}: {}",
                text(case, "name"),
                if passed { "ok" } else { "FAILED" }
            );
            !passed
        })
        .map(|case| text(case, "name"))
        .collect::<Vec<_>>();
    assert!(failed.is_empty(), "failed {section} cases: {failed:?}");
}

fn array<'a>(value: &'a Json, key: &str) -> &'a [Json] {
    value.get(key).and_then(Json::as_array).expect(key)
}

fn text<'a>(value: &'a Json, key: &str) -> &'a str {
    value.get(key).and_then(Json::as_str).expect(key)
}

fn names<'a>(value: &'a Json, key: &str) -> Vec<&'a str> {
    value
        .get(key)
        .and_then(Json::as_array)
        .unwrap_or_default()
        .iter()
        .map(|name| name.as_str().expect(key))
        .collect()
}

fn flag(value: &Json, key: &str) -> bool {
    value.get(key).and_then(Json::as_bool).expect(key)
}

fn entries(value: Option<&Json>) -> Tree {
    value
        .and_then(Json::as_object)
        .unwrap_or_default()
        .iter()
        .map(|(name, entry)| {
            let entry = match entry {
                Json::Null => Entry::Empty,
                Json::Str(content) => Entry::Text(content.clone()),
                link => Entry::Link(text(link, "link").to_owned()),
            };
            (name.clone(), entry)
        })
        .collect()
}

fn entry_path(root: &Path, name: &str) -> PathBuf {
    resource_path(root, if name == "." { "" } else { name })
}

fn plant(root: &Path, entries: &Tree) {
    for (name, entry) in entries {
        let path = entry_path(root, name);
        fs::create_dir_all(path.parent().expect("parent")).expect("parents");
        match entry {
            Entry::Empty => fs::create_dir_all(&path).expect("directory"),
            Entry::Link(target) => symlink(target, &path).expect("link"),
            Entry::Text(content) => fs::write(&path, content).expect("file"),
        }
    }
}

fn set_mode(path: &Path, mode: u32) {
    fs::set_permissions(path, fs::Permissions::from_mode(mode)).expect("permissions");
}

fn lock(root: &Path, entry: &Json) {
    for name in names(entry, "unreadable") {
        set_mode(&root.join(name), 0o000);
    }
}

fn modes(root: &Path, case: &Json) -> Vec<(PathBuf, u32)> {
    case.get("modes")
        .and_then(Json::as_object)
        .unwrap_or_default()
        .iter()
        .map(|(name, mode)| {
            let mode = mode.as_str().expect("mode");
            (
                entry_path(root, name),
                u32::from_str_radix(mode, 8).expect("octal mode"),
            )
        })
        .collect()
}

fn tree(root: &Path) -> Tree {
    let mut found = Tree::new();
    walk(root, "", &mut found);
    found
}

fn walk(path: &Path, relative: &str, found: &mut Tree) {
    let Ok(metadata) = fs::symlink_metadata(path) else {
        return;
    };
    let name = if relative.is_empty() { "." } else { relative };
    if metadata.is_symlink() {
        let target = fs::read_link(path).expect("link target");
        found.insert(name.to_owned(), Entry::Link(target.display().to_string()));
    } else if metadata.is_file() {
        let content = fs::read_to_string(path).expect("text");
        found.insert(name.to_owned(), Entry::Text(content));
    } else {
        let children = fs::read_dir(path)
            .expect("listing")
            .map(|entry| entry.expect("entry").file_name().into_string())
            .collect::<Result<Vec<_>, _>>()
            .expect("portable names");
        if children.is_empty() {
            found.insert(name.to_owned(), Entry::Empty);
        }
        for child in children {
            let below = if relative.is_empty() {
                child.clone()
            } else {
                format!("{relative}/{child}")
            };
            walk(&path.join(child), &below, found);
        }
    }
}

fn check_record(case: &Json) {
    let data = text(case, "utf8").as_bytes();
    let decoded = decode::<SubtreeJournal>(data);
    if flag(case, "valid") {
        assert_eq!(encode(&decoded.expect("valid record")), data);
    } else {
        assert!(decoded.is_err(), "the record was accepted");
    }
}

fn identities(root: &Path, case: &Json) -> Vec<Identity> {
    let read = |key: &str, timed: bool| {
        array(case, key)
            .iter()
            .map(|name| {
                let path = root.join(name.as_str().expect("path"));
                let metadata = fs::symlink_metadata(path).expect("retained entry");
                (
                    metadata.dev(),
                    metadata.ino(),
                    timed.then(|| (metadata.mtime(), metadata.mtime_nsec())),
                )
            })
            .collect::<Vec<_>>()
    };
    [read("kept", true), read("identity", false)].concat()
}

fn skills(root: &Path, request: &Json) -> (Bundle, RenderedBundle) {
    let bundle = Bundle::from_artifacts(
        BundleIdentity::new(text(request, "bundle"), text(request, "version")).expect("identity"),
        [Artifact::Instruction(
            InstructionArtifact::new("guide", "text").expect("instruction"),
        )],
        [],
        [],
    )
    .expect("bundle");
    let artifacts = request
        .get("skills")
        .and_then(Json::as_object)
        .expect("skills")
        .iter()
        .map(|(selector, content)| {
            let data = content.as_str().expect("skill text").as_bytes().to_vec();
            RenderedArtifact::new(
                selector.replace('/', "-").to_lowercase(),
                Family::Skills,
                root.to_path_buf(),
                Content::Tree(
                    TreeContent::new([BundleEntry::file("SKILL.md", data).expect("entry")])
                        .expect("tree"),
                ),
                Some(selector.clone()),
                false,
                Vec::new(),
            )
            .expect("artifact")
        })
        .collect::<Vec<_>>();
    let rendered = RenderedBundle::new(artifacts, [], []).expect("rendered");
    (bundle, rendered)
}

fn run_lifecycle(case: &Json) {
    let tmp = checkout_temp_dir("container-lifecycle");
    let root = tmp.join("skills");
    plant(&root, &entries(case.get("tree")));
    lock(&root, case);
    let store = DirectoryStore::new(tmp.join("state")).expect("store");
    let target = InstallationTarget::without_context(Arc::new(store)).expect("target");
    let retained = identities(&root, case);
    for step in array(case, "steps") {
        if let Some(added) = step.get("write") {
            plant(&root, &entries(Some(added)));
            lock(&root, step);
            continue;
        }
        if step.get("delete").is_some() {
            for name in names(step, "delete") {
                fs::remove_dir_all(root.join(name)).expect("deleted directory");
            }
            continue;
        }
        if let Some(owner) = step.get("inspect").and_then(Json::as_str) {
            let observed = inspect_installation(owner, &target).expect("inspection");
            assert_eq!(observed.is_current(), flag(step, "current"), "{observed:?}");
            continue;
        }
        let result = step
            .get("install")
            .map_or_else(
                || {
                    let owner = text(step.get("remove").expect("remove"), "bundle");
                    remove(owner, &target, false, Duration::ZERO)
                },
                |request| {
                    let (bundle, rendered) = skills(&root, request);
                    sync(
                        &bundle,
                        &rendered,
                        &target,
                        Acquisition::Conflict,
                        false,
                        Duration::ZERO,
                    )
                },
            )
            .expect("lifecycle");
        assert_eq!(
            result.status().as_str(),
            text(step, "status"),
            "{:?}",
            result.error()
        );
        assert_eq!(
            result.error().map(|error| error.code().as_str()),
            step.get("code").and_then(Json::as_str)
        );
        if let Some(expected) = step.get("tree") {
            assert_eq!(tree(&root), entries(Some(expected)));
        }
        assert_eq!(identities(&root, case), retained);
    }
}

struct Workspace {
    tmp: TempRoot,
    root: PathBuf,
    origin: PathBuf,
    store: DirectoryStore,
    reference: ResourceRef,
    previous: Receipt,
    receipt: Receipt,
    directory: PathBuf,
}

impl Workspace {
    fn new() -> Self {
        let tmp = checkout_temp_dir("container-recovery");
        let root = ResourceAuthority::new(tmp.join("skills"))
            .expect("authority")
            .destination()
            .to_path_buf();
        let origin = tmp.join("origin");
        fs::create_dir(&origin).expect("origin");
        let reference =
            ResourceRef::new(root.clone(), ResourceKind::SkillContainer).expect("reference");
        let receipt = |digit: &str| {
            Receipt::new(
                reference.clone(),
                digit.repeat(32),
                Vec::new(),
                DocumentProvenance::default(),
                Vec::new(),
                2,
            )
            .expect("receipt")
        };
        let (previous, receipt) = (receipt("1"), receipt("2"));
        let directory = transaction_path(&root, receipt.transaction_id()).expect("directory");
        for path in [
            directory.clone(),
            directory.join("staging"),
            directory.join("backup"),
        ] {
            fs::DirBuilder::new()
                .mode(0o700)
                .create(path)
                .expect("private directory");
        }
        Self {
            store: DirectoryStore::new(tmp.join("state")).expect("store"),
            tmp,
            root,
            origin,
            reference,
            previous,
            receipt,
            directory,
        }
    }

    fn staging(&self, name: &str) -> PathBuf {
        self.directory.join("staging").join(name)
    }

    fn staging_and_backup(&self, name: &str) -> (PathBuf, PathBuf) {
        (self.staging(name), self.directory.join("backup").join(name))
    }

    fn content(&self, name: &str, entries: &Tree) -> (PathBuf, Revision) {
        let path = self.origin.join(name);
        plant(&path, entries);
        let revision = observe(&path).expect("content");
        (path, revision)
    }

    fn skill(&self, name: &str, content: Option<&str>) -> (PathBuf, Revision) {
        let entries = content
            .map(|content| (String::from("SKILL.md"), Entry::Text(content.to_owned())))
            .into_iter()
            .collect();
        self.content(name, &entries)
    }

    fn directory_node(&self, path: &str) -> Node {
        let observed = observe(&resource_path(&self.root, path)).expect("directory");
        rebase_node(&observed.nodes()[0], path.to_owned()).expect("node")
    }

    fn key(&self, name: &str) -> String {
        resource_key(&self.root, name)
    }

    fn prepared(&self) {
        let preparation = Preparation::new(
            self.reference.clone(),
            self.receipt.transaction_id().to_owned(),
            self.directory.clone(),
        )
        .expect("preparation");
        write_record(&self.store, &self.key("authority"), &self.reference, None)
            .expect("authority");
        write_record(
            &self.store,
            &preparation_key(&self.reference),
            &preparation,
            None,
        )
        .expect("preparation record");
    }

    fn disturb(&self, case: &Json) {
        let outside = self.tmp.join("elsewhere");
        fs::create_dir_all(outside.join("namespace")).expect("outside");
        for (index, (path, entry)) in entries(case.get("replaced")).into_iter().enumerate() {
            let moved = self.origin.join(format!("replaced-{index}"));
            fs::rename(resource_path(&self.root, &path), moved).expect("replaced directory");
            plant(&self.root, &Tree::from([(path, entry)]));
        }
        for (index, path) in names(case, "removed").into_iter().enumerate() {
            let moved = self.origin.join(format!("removed-{index}"));
            fs::rename(resource_path(&self.root, path), moved).expect("removed directory");
        }
        plant(&self.root, &entries(case.get("disturbance")));
        let boundary = fs::symlink_metadata(&self.directory)
            .and_then(|metadata| metadata.modified())
            .expect("boundary");
        for path in names(case, "touched") {
            let later = fs::FileTimes::new().set_modified(boundary + Duration::from_secs(1));
            fs::File::options()
                .write(true)
                .open(self.root.join(path))
                .and_then(|file| file.set_times(later))
                .expect("touched file");
        }
        let cleaning = case.get("cleaning").and_then(Json::as_str);
        if cleaning.is_some() {
            fs::remove_dir(self.directory.join("backup")).expect("backup");
        }
        if cleaning == Some("finished") {
            fs::remove_dir(self.directory.join("staging")).expect("staging");
            fs::remove_dir(&self.directory).expect("transaction directory");
        }
        plant(&self.directory, &entries(case.get("unknown")));
    }

    fn recover(&self, journal: &AnyJournal, case: &Json) {
        let receipt = if flag(case, "committed") {
            &self.receipt
        } else {
            &self.previous
        };
        self.prepared();
        write_record(&self.store, &receipt_key(&self.reference), receipt, None).expect("receipt");
        write_record(&self.store, &self.key("journal"), journal, None).expect("journal");
        touch(&self.directory).expect("boundary");
        self.disturb(case);
        let expected = case.get("expected").expect("expected");
        let modes = modes(&self.root, case);
        for (path, mode) in &modes {
            set_mode(path, *mode);
        }
        self.check(expected);
        for (path, _) in &modes {
            set_mode(path, 0o700);
        }
        assert_eq!(tree(&self.root), entries(expected.get("tree")));
        assert_eq!(
            tree(&self.tmp.join("elsewhere")),
            Tree::from([(String::from("namespace"), Entry::Empty)])
        );
        assert_eq!(
            read_record::<Receipt>(&self.store, &receipt_key(&self.reference), "Receipt"),
            Ok(Some(receipt.clone()))
        );
    }

    fn check(&self, expected: &Json) {
        let records = || {
            ["journal", "preparation"].map(|name| self.store.read(&self.key(name)).expect("record"))
        };
        let before = (tree(&self.directory), records());
        let origin = tree(&self.origin);
        let guard = ResourceLockGuard::acquire(&self.store, &self.reference, Duration::ZERO)
            .expect("resource lock");
        if text(expected, "status") == "recovered" {
            recover(&self.store, &guard).expect("recovery");
            recover(&self.store, &guard).expect("repeated recovery");
            assert!(!self.directory.exists());
            assert_eq!(records(), [None, None]);
        } else {
            let error = recover(&self.store, &guard).expect_err("retained evidence");
            assert_eq!(error.code().as_str(), text(expected, "code"), "{error:?}");
            assert_eq!((tree(&self.directory), records()), before);
        }
        assert_eq!(tree(&self.origin), origin);
    }
}

fn place(
    state: &str,
    destination: &Path,
    (staging, backup): &(PathBuf, PathBuf),
    before: (PathBuf, Revision),
    after: (PathBuf, Revision),
) -> (Revision, Revision) {
    if before.1.content_digest() == after.1.content_digest() {
        if !before.1.nodes().is_empty() {
            fs::rename(before.0, destination).expect("unchanged content");
        }
        return (before.1.clone(), before.1);
    }
    if !before.1.nodes().is_empty() && state != "lost" {
        let place = if state == "prepared" {
            destination
        } else {
            backup
        };
        fs::rename(before.0, place).expect("previous content");
    }
    if !after.1.nodes().is_empty() && state != "cleaned" {
        let place = if matches!(state, "published" | "lost") {
            destination
        } else {
            staging
        };
        fs::rename(after.0, place).expect("intended content");
    }
    (before.1, after.1)
}

fn run_recovery(case: &Json) {
    let space = Workspace::new();
    let mut created = Vec::new();
    for (index, item) in array(case, "created").iter().enumerate() {
        let origin = space.origin.join(format!("directory-{index}"));
        fs::create_dir(&origin).expect("created directory");
        let node = observe(&origin).expect("created node").nodes()[0].clone();
        let path = text(item, "path");
        created.push(rebase_node(&node, path.to_owned()).expect("node"));
        let place = if text(item, "state") == "published" {
            resource_path(&space.root, path)
        } else {
            space.staging(&format!("directory-{index}"))
        };
        fs::rename(origin, place).expect("placed directory");
    }
    if created.is_empty() {
        fs::create_dir(&space.root).expect("container");
    }
    let pruned = array(case, "pruned")
        .iter()
        .map(|path| path.as_str().expect("pruned path"))
        .collect::<Vec<_>>();
    for path in &pruned {
        fs::create_dir_all(resource_path(&space.root, path)).expect("pruned directory");
    }
    plant(&space.root, &entries(case.get("neighbors")));
    let changes = array(case, "changes")
        .iter()
        .enumerate()
        .map(|(index, item)| {
            let path = text(item, "path");
            let (old, new) = place(
                text(item, "state"),
                &space.root.join(path),
                &space.staging_and_backup(&format!("subtree-{index}")),
                space.skill(
                    &format!("before-{index}"),
                    item.get("before").and_then(Json::as_str),
                ),
                space.skill(
                    &format!("after-{index}"),
                    item.get("after").and_then(Json::as_str),
                ),
            );
            SubtreeChange::new(path.to_owned(), old.clone(), new.clone(), new, old).expect("change")
        })
        .collect::<Vec<_>>();
    let selected = changes
        .iter()
        .map(|change| space.root.join(change.path()))
        .collect::<Vec<_>>();
    let ancestors = transaction_ancestors(&space.root, &space.directory, &selected)
        .expect("ancestors")
        .into_iter()
        .filter(|item| {
            !created
                .iter()
                .any(|node| resource_path(&space.root, node.path()) == item.path())
        })
        .collect();
    let journal = SubtreeJournal::new(
        space.reference.clone(),
        Some(space.previous.clone()),
        space.receipt.clone(),
        changes,
        created,
        pruned
            .iter()
            .map(|path| space.directory_node(path))
            .collect(),
        ancestors,
        1,
    )
    .expect("journal");
    space.recover(&AnyJournal::Subtrees(journal), case);
}

fn run_whole_recovery(case: &Json) {
    let space = Workspace::new();
    let (old, new) = place(
        text(case, "state"),
        &space.root,
        &space.staging_and_backup("resource"),
        space.content("before", &entries(case.get("before"))),
        space.content("after", &entries(case.get("after"))),
    );
    let journal = Journal::new(
        space.reference.clone(),
        Some(space.previous.clone()),
        space.receipt.clone(),
        old.clone(),
        new.clone(),
        new,
        old,
        transaction_ancestors(&space.root, &space.directory, &[]).expect("ancestors"),
        2,
    )
    .expect("journal");
    space.recover(&AnyJournal::Whole(journal), case);
}

fn run_preparation(case: &Json) {
    let space = Workspace::new();
    for name in ["staging", "backup"] {
        plant(&space.directory.join(name), &entries(case.get(name)));
    }
    space.prepared();
    space.check(case.get("expected").expect("expected"));
}

#[test]
fn subtree_journal_records_use_shared_vectors() {
    run_cases("records", check_record);
}

#[test]
fn container_lifecycles_use_shared_vectors() {
    run_cases("lifecycles", run_lifecycle);
}

#[test]
fn subtree_recoveries_use_shared_vectors() {
    run_cases("recoveries", run_recovery);
}

#[test]
fn whole_container_recoveries_use_shared_vectors() {
    run_cases("whole_recoveries", run_whole_recovery);
}

#[test]
fn container_preparations_use_shared_vectors() {
    run_cases("preparations", run_preparation);
}

#[test]
fn a_document_refuses_a_subtree_journal() {
    let tmp = checkout_temp_dir("document-subtree-journal");
    let space = Workspace::new();
    let journal = SubtreeJournal::new(
        space.reference.clone(),
        None,
        space.receipt.clone(),
        Vec::new(),
        Vec::new(),
        Vec::new(),
        Vec::new(),
        1,
    )
    .expect("journal");
    let document =
        ResourceRef::new(tmp.join("AGENTS.md"), ResourceKind::Document).expect("document");
    write_record(
        &space.store,
        &resource_key(document.destination(), "journal"),
        &journal,
        None,
    )
    .expect("journal record");
    let error = super::pending_recovery(&space.store, &document).expect_err("wrong record");
    assert_eq!(error.code(), ErrorCode::InvalidState);
}
