use super::*;

const ACTION: &str = "illustration-image";

impl Fixture {
    // The tunnel calls remote_request without desktop bearer or loopback privileges.
    async fn paired(&self, method: &str, action: &str, body: Value) -> Response<Body> {
        let req = Request::builder()
            .method(method)
            .uri(format!(
                "/v1/conversations/{}/{action}",
                self.conversation.id
            ))
            .header("content-type", "application/json")
            .body(Body::from(body.to_string()))
            .unwrap();
        remote_request(self.host.clone(), req).await
    }

    async fn image(&self, name: &str) -> Response<Body> {
        self.paired("POST", ACTION, self.input(name)).await
    }
}

#[tokio::test]
async fn paired_images_return_only_verified_pixels_under_current_read_permissions() {
    let mut web = entry("web", "image", URL);
    web["refresh"] = json!(true);
    let f = Fixture::new(
        json!([web, entry("plot", "image", "chart.png")]),
        true,
        true,
    )
    .await;
    for (name, mime, format) in [
        ("web", "image/jpeg", image::ImageFormat::Jpeg),
        ("plot", "image/png", image::ImageFormat::Png),
    ] {
        let mut pixels = Cursor::new(Vec::new());
        image::DynamicImage::new_rgb8(2, 1)
            .write_to(&mut pixels, format)
            .unwrap();
        if name == "web" {
            f.queue(response(200, mime, None, pixels.get_ref().clone()));
        } else {
            fs::write(f.temp.path().join("chart.png"), pixels.get_ref()).unwrap();
        }
        assert_eq!(
            value(f.image(name).await).await,
            json!({"value":format!("data:{mime};base64,{}", STANDARD.encode(pixels.get_ref()))})
        );
    }
    fs::write(f.temp.path().join("chart.png"), "not image bytes").unwrap();
    assert_eq!(f.image("plot").await.status(), 400);
    f.conversation
        .update_disabled_tools(vec!["read_file".into(), "fetch_content".into()])
        .await
        .unwrap();
    assert_eq!(f.image("web").await.status(), 404);
    assert_eq!(f.image("plot").await.status(), 404);
    assert_eq!(*f.public.requested.lock().unwrap(), [URL]);
}

#[tokio::test]
async fn paired_image_rejects_non_image_keys_injected_locations_and_route_variants_before_io() {
    let f = Fixture::new(
        json!([
            entry("img", "image", URL),
            entry("notes", "text", URL),
            entry("library", "script", URL),
            entry("events", "stream", URL)
        ]),
        false,
        false,
    )
    .await;
    for key in ["notes", "library", "events", "missing", "chart.png", URL] {
        assert_eq!(f.image(key).await.status(), 404, "{key}");
    }
    for body in [
        json!([f.publication, "img"]),
        json!({"publicationID":f.publication,"name":"img","path":"chart.png"}),
    ] {
        assert_eq!(f.paired("POST", ACTION, body).await.status(), 400);
    }
    assert_eq!(
        f.paired(
            "POST",
            ACTION,
            json!({"publicationID":new_id(),"name":"img"})
        )
        .await
        .status(),
        404
    );
    for (method, action) in [
        ("GET", ACTION),
        ("POST", "illustration-image/extra"),
        ("POST", "illustration-image?name=img"),
        ("POST", "illustration-source"),
        ("POST", "illustration-stream"),
    ] {
        assert_eq!(
            f.paired(method, action, f.input("img")).await.status(),
            403,
            "{method} {action}"
        );
    }
    assert!(f.public.resolved.lock().unwrap().is_empty());
}
