//! Answer-side, non-trickle WebRTC transport. Signaling and authentication live above this layer.
use crate::{Error, Result};
use bytes::Bytes;
use std::{sync::Arc, time::Duration};
use tokio::{
    sync::{Mutex, mpsc, watch},
    time::{Instant, sleep, timeout, timeout_at},
};
use tokio_util::sync::CancellationToken;
use webrtc::{
    api::APIBuilder,
    data_channel::RTCDataChannel,
    peer_connection::{
        peer_connection_state::RTCPeerConnectionState,
        sdp::session_description::RTCSessionDescription,
    },
};

const LABEL: &str = "exec-v1";
const CHUNK: usize = 16_384;
const LIMIT: usize = 1 << 20;
const DEADLINE: Duration = Duration::from_secs(15);

pub(super) struct DirectPeer {
    stopped: CancellationToken,
    opened: watch::Receiver<Option<Arc<RTCDataChannel>>>,
    writer: Mutex<()>,
    incoming: mpsc::Receiver<Bytes>,
    // Kept between receive calls: a caller may select away midway through a message.
    partial: Vec<u8>,
    expires: Option<Instant>,
}

impl DirectPeer {
    pub(super) async fn answer(offer: &str) -> Result<(Self, String)> {
        if offer.len() > 64 * 1024 {
            return Err(Error::Invalid("Direct offer too large."));
        }
        let offer = RTCSessionDescription::offer(offer.into())
            .map_err(|_| Error::Invalid("Invalid direct offer."))?;
        let api = APIBuilder::new().build();
        // Default RTCConfiguration has no STUN/TURN servers.
        let pc = Arc::new(
            timeout(DEADLINE, api.new_peer_connection(Default::default()))
                .await
                .map_err(|_| Error::Closed)?
                .map_err(|_| Error::Closed)?,
        );
        let (ready, opened) = watch::channel(None);
        let (tx, incoming) = mpsc::channel(8);
        let stopped = CancellationToken::new();
        let peer = Self {
            opened,
            incoming,
            writer: Mutex::new(()),
            partial: Vec::new(),
            expires: None,
            stopped: stopped.clone(),
        };
        let closing = pc.clone();
        let stop = stopped.clone();
        tokio::spawn(async move {
            stop.cancelled().await;
            let _ = closing.close().await;
        });
        let stop = stopped.clone();
        pc.on_peer_connection_state_change(Box::new(move |state| {
            if matches!(
                state,
                RTCPeerConnectionState::Failed | RTCPeerConnectionState::Closed
            ) {
                stop.cancel();
            }
            Box::pin(async {})
        }));
        let mut accepted = false;
        pc.on_data_channel(Box::new(move |dc| {
            if accepted || dc.label() != LABEL || !dc.ordered() || dc.max_packet_lifetime().is_some() || dc.max_retransmits().is_some() {
                stopped.cancel();
                return Box::pin(async {});
            }
            accepted = true;
            let stop = stopped.clone();
            dc.on_close(Box::new(move || { stop.cancel(); Box::pin(async {}) }));
            let stop = stopped.clone();
            let tx = tx.clone();
            dc.on_message(Box::new(move |msg| {
                let (stop, tx) = (stop.clone(), tx.clone());
                Box::pin(async move {
                    if msg.is_string || msg.data.len() > CHUNK + 1 || !matches!(msg.data.first(), Some(0 | 1)) || msg.data.as_ref() == [0] {
                        stop.cancel(); return;
                    }
                    tokio::select! {
                        _ = stop.cancelled() => (),
                        result = timeout(DEADLINE, tx.send(msg.data)) => if !matches!(result, Ok(Ok(()))) { stop.cancel(); },
                    }
                })
            }));
            let weak = Arc::downgrade(&dc);
            let ready = ready.clone();
            dc.on_open(Box::new(move || { ready.send_replace(weak.upgrade()); Box::pin(async {}) }));
            Box::pin(async {})
        }));
        let sdp = timeout(DEADLINE, async {
            pc.set_remote_description(offer)
                .await
                .map_err(|_| Error::Invalid("Unsupported direct offer."))?;
            let answer = pc.create_answer(None).await.map_err(|_| Error::Closed)?;
            let mut gathered = pc.gathering_complete_promise().await;
            pc.set_local_description(answer)
                .await
                .map_err(|_| Error::Closed)?;
            gathered.recv().await;
            pc.local_description()
                .await
                .map(|s| s.sdp)
                .ok_or(Error::Closed)
        })
        .await
        .map_err(|_| Error::Closed)??;
        Ok((peer, sdp))
    }

    async fn channel(&self) -> Result<Arc<RTCDataChannel>> {
        let mut opened = self.opened.clone();
        tokio::select! { biased;
            _ = self.stopped.cancelled() => Err(Error::Closed),
            r = timeout(DEADLINE, opened.wait_for(Option::is_some)) => r.ok().and_then(|r| r.ok()).and_then(|v| v.clone()).ok_or(Error::Closed),
        }
    }

    pub(super) async fn send(&self, text: &str) -> Result<()> {
        if text.len() > LIMIT {
            return Err(Error::Invalid("Direct message too large."));
        }
        let channel = self.channel().await?;
        let _writer = timeout(DEADLINE, self.writer.lock())
            .await
            .map_err(|_| Error::Busy)?;
        // A cancelled or timed-out partial send must never prefix the next message.
        let guard = self.stopped.clone().drop_guard();
        tokio::select! { biased;
            _ = self.stopped.cancelled() => return Err(Error::Closed),
            r = timeout(DEADLINE, async {
                let mut rest = text.as_bytes();
                loop {
                    while channel.buffered_amount().await > 4 * CHUNK { sleep(Duration::from_millis(5)).await; }
                    let (part, next) = rest.split_at(rest.len().min(CHUNK));
                    let mut frame = Vec::with_capacity(part.len() + 1);
                    frame.push(next.is_empty() as u8);
                    frame.extend_from_slice(part);
                    channel.send(&frame.into()).await.map_err(|_| Error::Closed)?;
                    if next.is_empty() { return Ok::<(), Error>(()); }
                    rest = next;
                }
            }) => r.map_err(|_| Error::Closed)??,
        }
        guard.disarm();
        Ok(())
    }

    pub(super) async fn receive(&mut self) -> Result<String> {
        self.channel().await?;
        loop {
            // Idle channels may wait indefinitely; incomplete messages may not.
            let frame = tokio::select! { biased;
                _ = self.stopped.cancelled() => return Err(Error::Closed),
                f = async { match self.expires {
                    Some(t) => timeout_at(t, self.incoming.recv()).await.ok().flatten(),
                    None => self.incoming.recv().await,
                }} => f,
            };
            let Some(frame) = frame else {
                self.stopped.cancel();
                return Err(Error::Closed);
            };
            if self.partial.len() + frame.len() - 1 > LIMIT
                || self.expires.is_some_and(|t| Instant::now() >= t)
            {
                self.stopped.cancel();
                return Err(Error::Invalid("Invalid direct message."));
            }
            self.partial.extend_from_slice(&frame[1..]);
            if frame[0] == 1 {
                self.expires = None;
                return String::from_utf8(std::mem::take(&mut self.partial)).map_err(|_| {
                    self.stopped.cancel();
                    Error::Invalid("Invalid direct text.")
                });
            }
            self.expires
                .get_or_insert_with(|| Instant::now() + DEADLINE);
        }
    }
}

impl Drop for DirectPeer {
    fn drop(&mut self) {
        self.stopped.cancel();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn local_peers_exchange_framed_text() {
        timeout(Duration::from_secs(30), async {
            let pc = APIBuilder::new()
                .build()
                .new_peer_connection(Default::default())
                .await
                .unwrap();
            let dc = pc.create_data_channel(LABEL, None).await.unwrap();
            let (tx, mut rx) = mpsc::channel(4);
            dc.on_message(Box::new(move |msg| {
                let tx = tx.clone();
                Box::pin(async move {
                    assert!(!msg.is_string);
                    tx.send(msg.data).await.unwrap();
                })
            }));
            let offer = pc.create_offer(None).await.unwrap();
            let mut gathered = pc.gathering_complete_promise().await;
            pc.set_local_description(offer).await.unwrap();
            gathered.recv().await;
            let (mut peer, answer) = DirectPeer::answer(&pc.local_description().await.unwrap().sdp)
                .await
                .unwrap();
            assert!(
                answer
                    .lines()
                    .any(|line| line.starts_with("a=candidate:") && line.contains(" typ host"))
            );
            pc.set_remote_description(RTCSessionDescription::answer(answer).unwrap())
                .await
                .unwrap();
            let text = format!("{}é", "a".repeat(CHUNK - 1));
            assert!(peer.send(&"a".repeat(LIMIT + 1)).await.is_err());
            peer.send(&text).await.unwrap();
            let first = rx.recv().await.unwrap();
            let last = rx.recv().await.unwrap();
            assert_eq!(first.len(), CHUNK + 1);
            assert_eq!(first[0], 0);
            assert_eq!(last[0], 1);
            dc.send(&first).await.unwrap();
            dc.send(&last).await.unwrap();
            assert_eq!(peer.receive().await.unwrap(), text);
            dc.send(&Bytes::from_static(&[1])).await.unwrap();
            assert_eq!(peer.receive().await.unwrap(), "");
            dc.send_text("not a binary frame").await.unwrap();
            assert!(peer.receive().await.is_err());
            drop(peer);
            pc.close().await.unwrap();
        })
        .await
        .expect("local peer exchange timed out");
    }
}
