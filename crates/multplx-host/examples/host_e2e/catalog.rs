//! Optional stress controls for the disposable app-server peer.
use super::*;

impl Peer {
    pub(super) fn directory_with_update(&self, id: &Value) {
        let mut apps = (0..5120)
            .map(|i| {
                json!({"id":format!("fixture-{i}"),"name":format!("Directory {i}"),
                "isInstalled":false, "isAccessible":false})
            })
            .collect::<Vec<_>>();
        let response = json!({"id":id,"result":{"data":apps, "nextCursor":null}});
        for app in &mut apps {
            app["icon"] = json!("x".repeat(384));
        }
        // Send the final RPC and an unsolicited directory notification in
        // one write. The normal frame reader stops at the RPC boundary.
        let update = json!({"method":"app/list/updated","params":{"data":apps}});
        let wire = format!("{response}\n{update}\n");
        io::stdout().lock().write_all(wire.as_bytes()).unwrap();
        self.record("directory-tail-written", Value::Null);
    }

    pub(super) fn mcp_page(&self, params: &Value) -> Value {
        if self.controls.join("managed-mixed").exists() && params["threadId"].is_string() {
            assert_eq!(params["threadId"], self.session);
            assert_eq!(params["detail"], "toolsAndAuthOnly");
            if params["serverName"] == "offline" {
                return json!({"data":[{"name":"offline","runtimeStatus":"failed",
                    "toolsError":"fixture-private-error"}],"nextCursor":null});
            }
            assert_eq!(params["serverName"], "docs");
            let (range, next) = if params["cursor"].is_null() {
                (0..500, Some("more"))
            } else {
                assert_eq!(params["cursor"], "more");
                (500..1250, None)
            };
            let mut tools = json!({});
            for i in range {
                let name = format!("lookup_{i}");
                tools[&name] = json!({"name":name});
            }
            return json!({"data":[{"name":"docs","runtimeStatus":"connected","httpOrigin":"https://example.invalid",
                "authStatus":"unsupported","toolsError":null,"tools":tools}],"nextCursor":next});
        }
        let Ok(count) = fs::read_to_string(self.controls.join("catalog-size")) else {
            return json!({"data":[{"name":"docs","runtimeStatus":"connected","httpOrigin":"https://example.invalid","authStatus":"unsupported","toolsError":null,
                "tools":{"lookup":{"name":"lookup"}}}],"nextCursor":null});
        };
        assert!(params["limit"].as_u64().unwrap() > 1);
        if params["cursor"].is_null() {
            let count = count.trim().parse::<usize>().unwrap();
            assert!((1..=2048).contains(&count));
            let mut tools = json!({});
            for i in 0..count {
                let name = format!("query_{i}");
                tools[&name] = json!({"name":name});
            }
            return json!({"data":[
                {"name":"reports","source":"organization","runtimeStatus":"connected","tools":tools},
                {"name":"offline","runtimeStatus":"failed","toolsError":"fixture-private-error"},
                {"name":"signin","runtimeStatus":"authenticationRequired"},
                {"name":"guide","runtimeStatus":"connected","pluginId":"handbook@enterprise",
                    "tools":{"read":{"name":"read"}}}
            ],"nextCursor":"next-page"});
        }
        assert_eq!(params["cursor"], "next-page");
        if self.controls.join("hold-mcp-page").exists() {
            fs::write(self.controls.join("mcp-page-waiting"), []).unwrap();
            let start = std::time::Instant::now();
            while !self.controls.join("release-mcp-page").exists() {
                assert!(start.elapsed() < Duration::from_secs(90));
                thread::sleep(Duration::from_millis(10));
            }
        }
        if self.controls.join("malformed-mcp-page").exists() {
            return json!({"data":"fixture-private-error","nextCursor":null});
        }
        json!({"data":[{"name":"archive","runtimeStatus":"connected",
            "tools":{"lookup":{"name":"lookup"}}}],"nextCursor":null})
    }

    pub(super) fn stream(&mut self, id: &Value, text: &str) -> bool {
        let delay = match self.text.as_str() {
            "soak-delay-1" => 1,
            "soak-delay-5" => 5,
            "soak-delay-15" => 15,
            "soak-delay-60" => 60,
            _ => 0,
        };
        let chunks = if delay > 0 && self.controls.join("soak-delay").exists() {
            text.len() // All four delayed replies consist solely of ASCII.
        } else {
            1
        };
        let start = std::time::Instant::now();
        for i in 0..chunks {
            notify(
                "item/agentMessage/delta",
                json!({"threadId":self.session,"turnId":self.turn,
                    "itemId":id,"delta":&text[i*text.len()/chunks..(i+1)*text.len()/chunks]}),
            );
            if chunks > 1 {
                let until = Duration::from_secs(delay) * (i + 1) as u32 / chunks as u32;
                match self
                    .incoming
                    .recv_timeout(until.saturating_sub(start.elapsed()))
                {
                    Ok(request) => {
                        assert_eq!(request["method"], "turn/interrupt");
                        self.handle(request);
                        return false;
                    }
                    Err(mpsc::RecvTimeoutError::Disconnected) => return false,
                    Err(mpsc::RecvTimeoutError::Timeout) => {}
                }
            }
        }
        true
    }
}
