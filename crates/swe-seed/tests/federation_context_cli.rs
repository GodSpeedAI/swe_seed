//! `swe-seed federation context`: cited context from the configured Context Kernel, or an error and no output.

use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};

const WORLD: &str =
    "world:cli@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";

/// A repository with a resolved domain model and one collection of documents.
fn repository(name: &str) -> PathBuf {
    let root = std::env::temp_dir().join(format!(
        "swe-seed-context-cli-{name}-{}",
        std::process::id()
    ));
    fs::remove_dir_all(&root).ok();
    fs::create_dir_all(root.join("corpus/policy")).unwrap();
    fs::write(
        root.join("corpus/policy/acl.md"),
        "# Access\nA cited context packet is required before high-risk work.",
    )
    .unwrap();
    let manifest = root.join("manifest.json");
    fs::write(
        &manifest,
        format!(r#"{{"meta":{{"sea_file_hash":"{}"}}}}"#, "a1".repeat(32)),
    )
    .unwrap();
    root
}

fn context(root: &Path, kernel: Option<&str>, corpus: &str) -> Output {
    let mut command = Command::new(env!("CARGO_BIN_EXE_swe-seed"));
    command
        .current_dir(root)
        .env_remove("SWE_SEED_CONTEXT_KERNEL_URL")
        .env_remove("SWE_SEED_CONTEXT_KERNEL_BIN")
        .env_remove("SEA_ROOT")
        .env("SEA_MANIFEST_PATH", root.join("manifest.json"))
        .env("SWE_SEED_CONTEXT_CORPUS_ROOT", root.join("corpus"))
        .args(["federation", "context", "wr-1", "--corpus", corpus])
        .args(["--world-ref", WORLD, "--query", "context packet"]);
    if let Some(bin) = kernel {
        command.env("SWE_SEED_CONTEXT_KERNEL_BIN", bin);
    }
    command.output().unwrap()
}

#[test]
fn without_a_context_kernel_it_fails_and_prints_no_context() {
    let root = repository("none");
    let out = context(&root, None, "policy");
    assert_eq!(out.status.code(), Some(1));
    assert!(out.stdout.is_empty());
    let said = String::from_utf8_lossy(&out.stderr);
    assert!(said.contains("no Context Kernel is configured"), "{said}");
    fs::remove_dir_all(&root).ok();
}

/// Against the real binary; skips, saying so, when SWE_SEED_CONTEXT_KERNEL_BIN is unset.
#[test]
fn the_context_kernel_answers_with_a_cited_bundle_for_the_pinned_world() {
    let Ok(bin) = std::env::var("SWE_SEED_CONTEXT_KERNEL_BIN") else {
        eprintln!("SKIP: SWE_SEED_CONTEXT_KERNEL_BIN is not set");
        return;
    };
    let root = repository("live");
    let out = context(&root, Some(&bin), "policy");
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let answer: serde_json::Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(answer["context_kernel"]["name"], "context-kernel");
    assert!(answer["citations"].as_u64().unwrap() >= 1);
    assert_eq!(answer["context_bundle"]["scope"]["world_ref"], WORLD);
    assert_eq!(
        answer["context_packet"]["payload"]["work_request_id"],
        "wr-1"
    );

    let nothing = context(&root, Some(&bin), "absent");
    assert_eq!(nothing.status.code(), Some(1));
    assert!(nothing.stdout.is_empty());
    fs::remove_dir_all(&root).ok();
}
