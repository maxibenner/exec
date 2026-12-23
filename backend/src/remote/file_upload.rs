//! Raw paired uploads. Only the authenticated transport frames are base64;
//! the service receives the same streaming request as a local client.
use super::*;
use std::fmt::Write;

const CHUNK: usize = UPLOAD_CHUNK / 4 * 3;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct FileStart {
    pub id: String,
    file_path: String,
    name: String,
    size: usize,
}

pub(super) struct FileUpload {
    pub id: String,
    pub received: usize,
    pub deadline: tokio::time::Instant,
    size: usize,
    chunks: mpsc::Sender<bytes::Bytes>,
    response: tokio::task::JoinHandle<axum::response::Response>,
}

impl FileStart {
    fn request(&self) -> Result<(Request<Body>, mpsc::Sender<bytes::Bytes>)> {
        if !valid_id(&self.id)
            || !upload_route("POST", &self.file_path)
            || !self.file_path.ends_with("/files")
            || self.name.is_empty()
            || self.name.len() > 1024
        {
            return Err(Error::Internal);
        }
        let mut path = format!("{}?name=", self.file_path);
        for byte in self.name.bytes() {
            write!(path, "%{byte:02X}").unwrap();
        }
        let (tx, mut rx) = mpsc::channel::<bytes::Bytes>(1);
        let mut remaining = self.size;
        let stream = async_stream::stream! {
            loop {
                // Even an empty file needs its final frame. Dropping a client,
                // aborting or revoking must never look like a successful EOF.
                let Some(chunk) = rx.recv().await else {
                    yield Err(std::io::Error::from(std::io::ErrorKind::UnexpectedEof));
                    break;
                };
                remaining -= chunk.len();
                yield Ok(chunk);
                if remaining == 0 { break; }
            }
        };
        let request = Request::post(path)
            .header("content-type", "application/octet-stream")
            .header("content-length", self.size)
            .body(Body::from_stream(stream))
            .map_err(|_| Error::Internal)?;
        Ok((request, tx))
    }

    pub fn begin(
        self,
        host: Arc<Host>,
        slot: tokio::sync::OwnedSemaphorePermit,
    ) -> Result<FileUpload> {
        let (request, chunks) = self.request()?;
        let response = tokio::spawn(crate::service::remote_request_with_upload(
            host,
            request,
            Some(slot),
        ));
        Ok(FileUpload {
            id: self.id,
            size: self.size,
            received: 0,
            deadline: tokio::time::Instant::now() + UPLOAD_TIMEOUT,
            chunks,
            response,
        })
    }
}

impl FileUpload {
    /// Acknowledge only after the bounded body channel accepts this chunk.
    /// A closed channel means the service already has an error to forward.
    pub async fn append(&mut self, frame: &[u8]) -> Result<bool> {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase", deny_unknown_fields)]
        struct Abort {
            abort_upload: String,
        }
        if let Ok(abort) = serde_json::from_slice::<Abort>(frame) {
            return if abort.abort_upload == self.id {
                Ok(true)
            } else {
                Err(Error::Internal)
            };
        }
        let chunk: UploadChunk = serde_json::from_slice(frame).map_err(|_| Error::Internal)?;
        if chunk.id != self.id
            || chunk.offset != self.received
            || chunk.upload_data.len() > UPLOAD_CHUNK
        {
            return Err(Error::Internal);
        }
        let bytes = crypto::decode(&chunk.upload_data)?;
        if bytes.len() != (self.size - self.received).min(CHUNK) {
            return Err(Error::Internal);
        }
        self.received += bytes.len();
        self.deadline = tokio::time::Instant::now() + UPLOAD_TIMEOUT;
        Ok(self.chunks.send(bytes.into()).await.is_err() || self.received == self.size)
    }

    pub async fn finish(self) -> Result<(String, u16, bytes::Bytes)> {
        drop(self.chunks);
        let response = self.response.await.map_err(|_| Error::Internal)?;
        let status = response.status().as_u16();
        let bytes = to_bytes(response.into_body(), reply_byte_limit("POST", ""))
            .await
            .map_err(|_| Error::Internal)?;
        Ok((self.id, status, bytes))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn only_complete_uploads_end_cleanly() {
        let id = crate::core::new_id();
        let start = FileStart {
            id: id.clone(),
            file_path: format!("/v1/conversations/{id}/files"),
            name: "a +&🦀".into(),
            size: 2,
        };
        for complete in [true, false] {
            let (request, tx) = start.request().unwrap();
            let route = request.uri().path_and_query().unwrap().as_str();
            assert!(permits("POST", route));
            assert!(route.ends_with("?name=%61%20%2B%26%F0%9F%A6%80"));
            assert!(!permits("POST", &format!("{route}&x=1")));
            let body = tokio::spawn(to_bytes(request.into_body(), 2));
            tx.send(bytes::Bytes::from_static(b"a")).await.unwrap();
            if complete {
                tx.send(bytes::Bytes::from_static(b"b")).await.unwrap();
            }
            drop(tx);
            let result = body.await.unwrap();
            if complete {
                assert_eq!(result.unwrap(), "ab");
            } else {
                assert!(result.is_err());
            }
        }
    }
}
