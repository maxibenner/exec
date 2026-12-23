use super::{LocalSite, Origin};
use futures_util::{StreamExt, stream};
use std::{fs, os::unix::fs::symlink, time::Duration};

#[tokio::test]
async fn media_seeks_and_many_dependencies_use_normal_http() {
    let folder = tempfile::tempdir().unwrap();
    let root = folder.path().canonicalize().unwrap();
    let file = root.join("demo.mp4");
    fs::write(&file, b"0123456789").unwrap();
    for i in 0..1_000u16 {
        fs::write(root.join(format!("{i}.webp")), i.to_le_bytes()).unwrap();
    }
    let origin = Origin::bind(LocalSite::new(root, file).unwrap())
        .await
        .unwrap();
    let url = reqwest::Url::parse(&origin.url()).unwrap();
    let server = tokio::spawn(origin.serve());
    let client = reqwest::Client::builder()
        .no_proxy()
        .timeout(Duration::from_secs(5))
        .build()
        .unwrap();
    let head = client.head(url.clone()).send().await.unwrap();
    assert_eq!(head.headers()["accept-ranges"], "bytes");
    assert_eq!(head.headers()["content-type"], "video/mp4");
    assert_eq!(head.headers()["content-length"], "10");
    assert!(head.bytes().await.unwrap().is_empty());
    for (range, bytes, expected) in [
        ("2-4", "234", "2-4"),
        ("7-", "789", "7-9"),
        ("-2", "89", "8-9"),
        ("9-99", "9", "9-9"),
    ] {
        let response = client
            .get(url.clone())
            .header("Range", format!("bytes={range}"))
            .send()
            .await
            .unwrap();
        assert_eq!(response.status(), 206);
        assert_eq!(
            response.headers()["content-range"],
            format!("bytes {expected}/10")
        );
        assert_eq!(response.text().await.unwrap(), bytes);
    }
    let unsatisfied = client
        .get(url.clone())
        .header("Range", "bytes=10-")
        .send()
        .await
        .unwrap();
    assert_eq!(unsatisfied.status(), 416);
    assert_eq!(unsatisfied.headers()["content-range"], "bytes */10");
    stream::iter(0..1_000u16)
        .for_each_concurrent(100, |i| {
            let request = client.get(url.join(&format!("{i}.webp")).unwrap());
            async move {
                let response = request.send().await.unwrap();
                assert_eq!(response.headers()["content-type"], "image/webp");
                assert_eq!(response.bytes().await.unwrap().as_ref(), i.to_le_bytes());
            }
        })
        .await;
    server.abort();
}

#[tokio::test]
async fn unrelated_sites_and_rebound_hosts_cannot_read_the_directory() {
    let folder = tempfile::tempdir().unwrap();
    let root = folder.path().canonicalize().unwrap();
    let file = root.join("page.html");
    fs::write(&file, "page").unwrap();
    let origin = Origin::bind(LocalSite::new(root, file).unwrap())
        .await
        .unwrap();
    let url = origin.url();
    let server = tokio::spawn(origin.serve());
    let client = reqwest::Client::builder().no_proxy().build().unwrap();
    for (name, value) in [
        ("Host", "attacker.invalid"),
        ("Sec-Fetch-Site", "same-site"),
        ("Sec-Fetch-Site", "cross-site"),
        ("Origin", "https://attacker.invalid"),
        ("Referer", "https://attacker.invalid/"),
    ] {
        let response = client.get(&url).header(name, value).send().await.unwrap();
        assert_eq!(response.status(), 403, "{name}: {value}");
    }
    let local = client
        .get(&url)
        .header("Sec-Fetch-Site", "same-origin")
        .send()
        .await
        .unwrap();
    assert_eq!(local.status(), 200);
    assert_eq!(
        local.headers()["cross-origin-resource-policy"],
        "same-origin"
    );
    assert_eq!(client.post(&url).send().await.unwrap().status(), 405);
    server.abort();
}

#[test]
fn a_replaced_ancestor_or_link_cannot_expand_an_existing_site() {
    let folder = tempfile::tempdir().unwrap();
    let parent = folder.path().canonicalize().unwrap();
    let root = parent.join("work/site");
    fs::create_dir_all(&root).unwrap();
    let entry = root.join("# + %.html");
    fs::write(&entry, b"page").unwrap();
    let site = LocalSite::new(root, entry).unwrap();
    assert_eq!(site.pathname(), "/%23%20%2B%20%25.html");
    assert_eq!(site.open(Some(&site.pathname())).unwrap().size, 4);
    for path in [
        "/../x", "/%2e./x", "/%ff", "/x%00", "/%2Fetc", "/%5Cx", "/a%2", "//x", "x",
    ] {
        assert!(site.open(Some(path)).is_err(), "{path}");
    }
    let moved = parent.join("moved");
    fs::rename(parent.join("work"), &moved).unwrap();
    symlink(moved, parent.join("work")).unwrap();
    assert!(site.open(None).is_err());
}
