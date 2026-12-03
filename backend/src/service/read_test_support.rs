use super::*;
use crate::content_fetch::{PageResponse, PageTransport, Resolver};
use futures_util::stream::{self, BoxStream};
use std::{collections::VecDeque, sync::Mutex};

pub(super) const TOKEN: &str = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";

#[derive(Default)]
pub(super) struct PublicFixture {
    pub(super) resolved: Mutex<Vec<String>>,
    pub(super) requested: Mutex<Vec<String>>,
    pub(super) responses: Mutex<VecDeque<PageResponse>>,
    pub(super) entered: tokio::sync::Notify,
}

#[async_trait::async_trait]
impl Resolver for PublicFixture {
    async fn resolve(&self, host: &str) -> Result<Vec<SocketAddr>> {
        self.resolved.lock().unwrap().push(host.into());
        let mut addresses = vec!["1.1.1.1:443".parse().unwrap()];
        if host == "private.example.com" {
            addresses.push("127.0.0.1:443".parse().unwrap());
        }
        Ok(addresses)
    }
}

#[async_trait::async_trait]
impl PageTransport for PublicFixture {
    async fn get(
        &self,
        url: &reqwest::Url,
        addresses: &[SocketAddr],
        _: CancellationToken,
    ) -> Result<PageResponse> {
        assert_eq!(url.scheme(), "https");
        assert_eq!(addresses, ["1.1.1.1:443".parse().unwrap()]);
        self.requested.lock().unwrap().push(url.to_string());
        self.entered.notify_one();
        self.responses
            .lock()
            .unwrap()
            .pop_front()
            .ok_or(Error::Internal)
    }
}

pub(super) fn response(
    status: u16,
    mime: &str,
    location: Option<&str>,
    bytes: Vec<u8>,
) -> PageResponse {
    PageResponse {
        status,
        content_type: mime.into(),
        location: location.map(str::to_owned),
        body: Box::pin(stream::iter([Ok(bytes::Bytes::from(bytes))])),
    }
}

pub(super) struct NoInference;
impl ChatProvider for NoInference {
    fn stream(&self, _: ProviderRequest) -> BoxStream<'static, Result<ProviderEvent>> {
        panic!("source reads must not invoke the model")
    }
}
