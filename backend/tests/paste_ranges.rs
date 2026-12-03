mod support;

use exec_agent::{Error, core::*, service::start_persistent_service};
use serde_json::{Value, json};
use std::time::Duration;
use support::{FakeProvider, client::AgentClient};
use tokio_util::sync::CancellationToken;

#[tokio::test]
async fn paste_ranges_validate_on_restore_for_history_and_pending_input() {
    let c = support::conversation(FakeProvider::new(vec![support::answer()]), vec![]);
    support::complete(c.submit("a🦀éz".into()).unwrap()).await;
    let mut record = serde_json::to_value(c.record()).unwrap();
    let user = record["messages"][0].clone();
    assert!(user.get("pasteRanges").is_none());
    record["pendingInput"] = json!([{ "id": new_id(), "role": "user", "text": user["text"] }]);
    for key in ["messages", "pendingInput"] {
        let decode = |value| serde_json::from_value::<ConversationRecord>(value).unwrap();
        let mut candidate = record.clone();
        candidate[key][0]["pasteRanges"] = json!([]);
        let empty = decode(candidate.clone());
        empty.validate().unwrap();
        assert!(
            serde_json::to_value(empty).unwrap()[key][0]
                .get("pasteRanges")
                .is_none()
        );
        for invalid in [
            json!([{"start":0,"length":0}]),
            json!([{"start":5,"length":2},{"start":1,"length":4}]),
            json!([{"start":0,"length":5},{"start":1,"length":4}]),
            json!([{"start":2,"length":3}]), // starts inside 🦀
            json!([{"start":1,"length":3}]), // ends inside 🦀
            json!([{"start":7,"length":2}]),
            json!([{"start":usize::MAX,"length":1}]),
        ] {
            candidate[key][0]["pasteRanges"] = invalid;
            assert!(
                decode(candidate.clone()).validate().is_err(),
                "{key}: {candidate}"
            );
        }
        for malformed in [
            json!(null),
            json!([[0, 1]]),
            json!([{"start":-1,"length":1}]),
            json!([{"start":0,"length":1.5}]),
        ] {
            candidate[key][0]["pasteRanges"] = malformed;
            assert!(serde_json::from_value::<ConversationRecord>(candidate.clone()).is_err());
        }
    }
}

async fn settled(client: &AgentClient, id: &str) {
    tokio::time::timeout(Duration::from_secs(5), async {
        while client
            .get(id)
            .await
            .unwrap()
            .operation
            .unwrap()
            .state
            .active()
        {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn paste_ranges_survive_pending_restart_promotion_sync_and_fork_but_not_inference() {
    let profile = support::directory();
    let workspace = support::directory();
    let entered = CancellationToken::new();
    let provider = FakeProvider::new(vec![support::waiting(entered.clone()), support::answer()]);
    let start = || {
        start_persistent_service(
            profile.path(),
            provider.clone(),
            false,
            "127.0.0.1:0".parse().unwrap(),
            support::http_access(),
        )
    };
    let service = start().await.unwrap();
    let client = AgentClient::new(service.address).unwrap();
    let mut library = client.library().await.unwrap();
    library.automatic_titles = false;
    client.update_library(library).await.unwrap();
    let c = client
        .create("fake", workspace.path().to_str().unwrap())
        .await
        .unwrap();
    let path = format!("/v1/conversations/{}", c.id);
    let turns = format!("{path}/turns");
    let steer = format!("{path}/steer");
    let text = " 🦀é\r\n ";
    let ranges = json!([{"start":1,"length":4},{"start":5,"length":4}]);
    let queued = "e\u{301} and 🦀";
    let queued_ranges = json!([{"start":1,"length":2}]); // scalar, not grapheme boundaries
    let invalid = json!([{"start":1,"length":1}]);
    assert_eq!(
        client
            .call(
                "POST",
                &turns,
                Some(json!({"text":text,"pasteRanges":invalid}))
            )
            .await
            .unwrap_err(),
        Error::Api(400)
    );
    let run = client
        .call(
            "POST",
            &turns,
            Some(json!({"text":text,"pasteRanges":ranges})),
        )
        .await
        .unwrap();
    let op = run["operationID"].as_str().unwrap();
    tokio::time::timeout(Duration::from_secs(5), entered.cancelled())
        .await
        .unwrap();
    assert_eq!(
        client
            .call(
                "POST",
                &steer,
                Some(json!({"operationID":op,"text":queued,"pasteRanges":invalid}))
            )
            .await
            .unwrap_err(),
        Error::Api(400)
    );
    let accepted = client
        .call(
            "POST",
            &steer,
            Some(json!({"operationID":op,"text":queued,"pasteRanges":queued_ranges})),
        )
        .await
        .unwrap();
    let first = json!({"role":"user","id":run["messageID"],"text":text,"pasteRanges":ranges});
    let second =
        json!({"role":"user","id":accepted["messageID"],"text":queued,"pasteRanges":queued_ranges});
    let assert_queued = |snapshot: Value| {
        assert_eq!(snapshot["messages"][0], first);
        assert_eq!(snapshot["pendingInput"], json!([second]));
    };
    assert_queued(client.call("GET", &path, None).await.unwrap());
    client.cancel(&c.id, op).await.unwrap();
    settled(&client, &c.id).await;
    service.close().await.unwrap();

    let service = start().await.unwrap();
    let client = AgentClient::new(service.address).unwrap();
    assert_queued(client.call("GET", &path, None).await.unwrap());
    client.submit(&c.id, "resume").await.unwrap(); // legacy client promotes pending input
    settled(&client, &c.id).await;
    let page = client
        .call("GET", &format!("{path}/sync"), None)
        .await
        .unwrap();
    let history = &page["snapshot"]["messages"];
    assert_eq!(page["snapshot"]["pendingInput"], json!([]));
    assert_eq!(history[0], first);
    assert!(history.as_array().unwrap().contains(&second));
    let fork = client.fork(&c.id).await.unwrap();
    assert_eq!(serde_json::to_value(fork.messages).unwrap(), *history);
    service.close().await.unwrap();

    let requests = provider.requests.lock().unwrap();
    assert_eq!(requests.len(), 2);
    let users: Vec<_> = requests[1]
        .messages
        .iter()
        .filter(|m| matches!(m, ContextMessage::User { .. }))
        .map(|m| serde_json::to_value(m).unwrap())
        .collect();
    assert_eq!(
        users,
        [text, queued, "resume"].map(|s| json!({"role":"user","text":s}))
    );
}
