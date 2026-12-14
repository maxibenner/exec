//! Opt-in measurement, not a timing threshold. No HTTP, real provider, tools or profile.
mod support;
use async_trait::async_trait;
use exec_agent::{
    Result,
    core::*,
    storage::{ConversationStore, JsonConversationStore},
};
use std::{
    path::PathBuf,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use support::{FakeProvider, complete, directory, options, script};

// Forward to the actual durable writer. Stat the committed file rather than
// serializing the record a second time; these are payload bytes, not NAND writes.
struct CountedStore {
    root: PathBuf,
    inner: Arc<JsonConversationStore>,
    sizes: Mutex<Vec<u64>>,
}
#[async_trait]
impl Checkpoint for CountedStore {
    async fn save(&self, record: ConversationRecord) -> Result<()> {
        let path = self.root.join(format!("{}.json", record.id));
        self.inner.save(record).await?;
        let bytes = std::fs::metadata(path)?.len();
        self.sizes.lock().unwrap().push(bytes);
        Ok(())
    }
    async fn diagnostic(&self, entry: SessionDiagnostic) -> Result<()> {
        self.inner.diagnostic(entry).await
    }
}

// Whole-process counters around just the turn (including all fsyncs), not
// checkpoint payload lengths, write(2) counts, or physical NAND traffic.
#[cfg(target_os = "macos")]
fn disk_bytes_written() -> u64 {
    let mut usage = std::mem::MaybeUninit::<libc::rusage_info_v2>::uninit();
    // proc_pid_rusage takes a caller-allocated struct matching the flavor.
    let rc = unsafe {
        libc::proc_pid_rusage(
            libc::getpid(),
            libc::RUSAGE_INFO_V2,
            usage.as_mut_ptr().cast(),
        )
    };
    assert_eq!(
        rc,
        0,
        "proc_pid_rusage: {}",
        std::io::Error::last_os_error()
    );
    unsafe { usage.assume_init() }.ri_diskio_byteswritten
}

#[tokio::test]
#[ignore = "local release performance probe: creates, syncs and removes disposable files"]
async fn measure_turn_checkpoints() {
    for count in [32, 2000] {
        for delay_ms in [0, 50] {
            let root = directory();
            let inner = JsonConversationStore::open(root.path()).await.unwrap();
            let store = Arc::new(CountedStore {
                root: root.path().to_owned(),
                inner: inner.clone(),
                sizes: Default::default(),
            });
            let provider = FakeProvider::new(vec![script(move |_| {
                Box::pin(async_stream::stream! {
                    for _ in 0..64 {
                        if delay_ms != 0 { tokio::time::sleep(Duration::from_millis(delay_ms)).await; }
                        yield Ok(ProviderEvent::Text("a".repeat(64)));
                    }
                    yield Ok(ProviderEvent::Done);
                })
            })]);
            let mut opts = options(provider.clone(), vec![]);
            opts.workspace = root.path().display().to_string();
            opts.checkpoint = Some(store.clone());
            let mut record = Conversation::new(options(provider.clone(), vec![]), None)
                .unwrap()
                .record();
            record.workspace.clone_from(&opts.workspace);
            record.configuration.as_mut().unwrap().instructions_frozen = true;
            record.operation = Some(Operation {
                id: new_id(),
                state: OperationState::Completed,
                kind: Some(OperationKind::Turn),
                error: None,
            });
            record.messages = (0..count)
                .map(|i| {
                    let id = new_id();
                    let text = "0123456789abcdef".repeat(32);
                    if i % 2 == 0 {
                        Message::User {
                            id,
                            text,
                            images: vec![],
                            files: vec![],
                            audio_account: None,
                            audio: vec![],
                            paste_ranges: vec![],
                        }
                    } else {
                        Message::Assistant {
                            id,
                            text,
                            calls: vec![],
                            status: MessageStatus::Completed,
                        }
                    }
                })
                .collect();
            inner.save(record.clone()).await.unwrap(); // fixture setup excluded
            let conversation = Conversation::new(opts, Some(record)).unwrap();
            #[cfg(target_os = "macos")]
            let before = disk_bytes_written();
            let start = Instant::now();
            let result = complete(conversation.submit("Synthetic question".into()).unwrap()).await;
            let wall = start.elapsed().as_secs_f64();
            #[cfg(target_os = "macos")]
            let io = format!(" process_disk_write_B={}", disk_bytes_written() - before);
            #[cfg(not(target_os = "macos"))]
            let io = "";
            assert_eq!(result.state, OperationState::Completed);
            assert_eq!(provider.count(), 1);
            let saved = inner.load().await.unwrap().pop().unwrap();
            assert_eq!(saved.messages.len(), count + 2);
            assert_eq!(saved.messages.last().unwrap().text(), "a".repeat(4096));
            assert_eq!(saved.operation.unwrap().state, OperationState::Completed);
            let sizes = store.sizes.lock().unwrap().clone();
            println!(
                "messages={count} chunks=64 delay_ms={delay_ms} wall_s={wall:.3} checkpoints={} record_payload_B={} last_record_B={}{io}",
                sizes.len(),
                sizes.iter().sum::<u64>(),
                sizes.last().unwrap()
            );
            inner.close().await.unwrap();
        }
    }
}
