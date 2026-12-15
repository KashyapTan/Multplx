//! CI fills one worker slot, keeps a second worker queued and exercises Chat.
//! Larger workloads require explicit selection through host_capacity.sh.
//! One disposable root per process. Print a machine-readable sample only
//! after identities, effect counts, parent routing and rehydration agree.

use super::*;
use std::{
    collections::{BTreeMap, BTreeSet},
    time::{SystemTime, UNIX_EPOCH},
};

fn wall_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_millis() as u64
}

fn distribution(mut ms: Vec<f64>) -> Value {
    if ms.is_empty() {
        return Value::Null;
    }
    ms.sort_by(f64::total_cmp);
    let percentile = |p: usize| ms[(p * ms.len()).div_ceil(100) - 1];
    json!({"samples":ms.len(),"p50":percentile(50),"p95":percentile(95),"max":ms.last(),"ms":ms})
}

fn elapsed(t: Instant) -> f64 {
    t.elapsed().as_secs_f64() * 1000.
}

fn rows(s: &Value) -> &[Value] {
    s["agents"].as_array().unwrap()
}

fn groups(s: &Value) -> BTreeMap<String, Vec<String>> {
    let mut groups: BTreeMap<String, Vec<String>> = BTreeMap::new();
    for a in rows(s) {
        let id = a["target"]["task_id"].as_str().unwrap().to_owned();
        let group = match a["state"].as_str().unwrap() {
            "busy" if a["target"]["turn_id"].is_string() => "active",
            "idle" | "completed" if a["queue"] == json!([]) => "parked",
            other => other,
        };
        groups.entry(group.into()).or_default().push(id.clone());
        if !a["queue"].as_array().unwrap().is_empty() {
            groups.entry("queued".into()).or_default().push(id);
        }
    }
    groups
}

fn limit(host: &mut Host, s: &Value) -> Value {
    let reply =
        host.ask(json!({"op":"settings","target":main_target(s),"action":{"kind":"concurrency"}}));
    assert_eq!(reply["type"], "settings", "{reply}");
    reply["value"].clone()
}

fn configure(host: &mut Host, cap: usize) {
    let s = host.read("snapshot");
    let original = limit(host, &s);
    assert_eq!(original["active"], 0);
    let previous = original["limit"].as_u64().unwrap() as usize;
    if previous != cap {
        let change = json!({"op":"settings","target":main_target(&s),
            "action":{"kind":"save_concurrency","expected":previous,"limit":cap}});
        host.accept(change.clone());
        host.reject(change);
    }
    assert_eq!(limit(host, &s)["limit"], cap);
}

fn sample(host: &mut Host, times: &mut Vec<f64>, predicate: impl Fn(&Value) -> bool) -> Value {
    let start = Instant::now();
    loop {
        let before = Instant::now();
        let s = host.read("snapshot");
        times.push(elapsed(before));
        if predicate(&s) {
            return s;
        }
        assert!(
            start.elapsed() < Duration::from_secs(240),
            "stalled workload: {:?}",
            groups(&s)
        );
        thread::sleep(Duration::from_millis(75));
    }
}

fn item(i: usize, scenario: &str) -> Value {
    let id = format!("r{i}");
    let text = match scenario {
        "independent" => format!("capacity-item-{i}"),
        "faults" if i == 0 => "no-ack".into(),
        _ => format!("capacity-stall-{i}"),
    };
    json!({"id":id,"name":id,"text":text,"role":"researcher","provider":"codex","model":"fixture"})
}

// These are actual receipt round trips from the first write, including
// backpressure. Keep at most eight unacknowledged writes on the client.
fn burst(host: &mut Host, requests: &[Value]) -> Vec<f64> {
    let mut samples = vec![];
    for part in requests.chunks(8) {
        let mut waiting = BTreeMap::new();
        for req in part {
            waiting.insert(req["id"].as_str().unwrap(), Instant::now());
            writeln!(host.child.stdin.as_mut().unwrap(), "{req}").unwrap();
        }
        while !waiting.is_empty() {
            let line = host.rx.recv_timeout(LIMIT).unwrap();
            let reply: Value = serde_json::from_str(&line).unwrap();
            if reply["type"] == "event" {
                continue;
            }
            assert_eq!(reply["v"], VERSION);
            assert_eq!(reply["type"], "receipt", "{reply}");
            let t = waiting
                .remove(reply["id"].as_str().unwrap())
                .expect("duplicate or wrong receipt");
            samples.push(elapsed(t));
        }
    }
    samples
}

fn background_slots(cap: usize) -> usize {
    // At one the primary and workers take turns. Otherwise the last slot
    // belongs to Chat and still counts against the same global limit.
    (cap - 1).max(1)
}

fn parent_answered(s: &Value) -> bool {
    agent(s, "main")["messages"]
        .as_array()
        .unwrap()
        .iter()
        .any(|m| m["role"] == "assistant" && m["text"] == "Received: check parent")
}

fn measurements(lab: &Lab, s: &Value, scenario: &str, n: usize, cap: usize, started: u64) -> Value {
    let trace = lab.events();
    let mut live = BTreeSet::new();
    let mut peak = 0;
    let mut workers = 0;
    let mut worker_peak = 0;
    let mut input = BTreeMap::new();
    let mut terminals = BTreeMap::new();
    let mut delays = vec![];
    let mut main_notices = vec![];
    let main = main_target(s)["session_id"].as_str();
    for e in &trace {
        let session = e["session"].as_str().unwrap();
        let turn = e["turn"].as_str().unwrap();
        if e["event"] == "input" {
            assert!(live.insert(session), "overlapping execution: {e}");
            peak = peak.max(live.len());
            assert!(peak <= cap, "controlled active turns exceed shared cap");
            if Some(session) == main {
                let text = e["data"].as_str().unwrap();
                if text.starts_with("Task ") {
                    main_notices.push(text);
                }
            } else {
                workers += 1;
                assert!(
                    workers <= background_slots(cap),
                    "worker consumed Chat's slot"
                );
                worker_peak = worker_peak.max(workers);
                assert!(
                    input.insert(session, (turn, &e["data"])).is_none(),
                    "duplicate worker input"
                );
                delays.push(e["timestamp_ms"].as_u64().unwrap().saturating_sub(started) as f64);
            }
        } else if e["event"] == "terminal" {
            assert!(live.remove(session), "terminal with no request");
            assert_eq!(e["data"], "completed");
            if Some(session) != main {
                workers -= 1;
                assert_eq!(input[session].0, turn);
                terminals.insert(session, turn);
            }
        }
    }
    let fault = scenario == "faults";
    let reports = matches!(scenario, "independent" | "chain");
    assert_eq!(input.len(), n);
    assert_eq!(terminals.len(), n - usize::from(fault));
    assert_eq!(live.len(), usize::from(fault));
    assert_eq!(main_notices.len(), if reports { n } else { 0 });
    let parent_inputs: Vec<_> = trace
        .iter()
        .filter(|e| e["event"] == "input" && e["session"].as_str() == main)
        .collect();
    assert_eq!(
        parent_inputs.len(),
        main_notices.len() + usize::from(!fault) + usize::from(scenario == "chain")
    );
    assert_eq!(
        parent_inputs
            .iter()
            .filter(|e| e["data"] == "check parent")
            .count(),
        usize::from(!fault)
    );
    let mut homes = BTreeSet::new();
    for i in 0..n {
        let id = format!("r{i}");
        let a = agent(s, &id);
        let t = &a["target"];
        assert_eq!(a["parent_id"], main_target(s)["conversation_id"]);
        assert_ne!(t["home_id"], s["home_id"]);
        assert!(homes.insert(t["home_id"].as_str().unwrap()));
        let session = t["session_id"].as_str().unwrap();
        let (turn, text) = input[session];
        let expected = item(
            i,
            if scenario == "chain" {
                "independent"
            } else {
                scenario
            },
        );
        assert_eq!(text, &expected["text"], "wrong recipient {id}");
        if reports {
            assert_eq!(a["state"], "completed");
            let evidence = s["evidence"]
                .as_array()
                .unwrap()
                .iter()
                .find(|e| {
                    e["verified"] == true
                        && e["target"]["session_id"] == session
                        && e["target"]["turn_id"] == turn
                })
                .unwrap();
            assert_eq!(evidence["target"]["conversation_id"], t["conversation_id"]);
            let message = format!(
                "Task {id} in {} reported done. Evidence {}.",
                t["conversation_id"].as_str().unwrap(),
                evidence["id"].as_str().unwrap()
            );
            assert_eq!(
                main_notices
                    .iter()
                    .filter(|m| m.starts_with(&message))
                    .count(),
                1
            );
        }
    }
    if scenario == "chain" {
        let order: Vec<_> = trace
            .iter()
            .filter(|e| {
                e["event"] == "input" && e["data"].as_str().unwrap().starts_with("capacity-item-")
            })
            .map(|e| e["data"].as_str().unwrap())
            .collect();
        assert_eq!(
            order,
            (0..n)
                .map(|i| format!("capacity-item-{i}"))
                .collect::<Vec<_>>()
        );
        assert_eq!(
            worker_peak, 1,
            "dependency released before predecessor settled"
        );
    }
    if matches!(scenario, "active" | "burst" | "idle") {
        assert_eq!(worker_peak, background_slots(cap));
        assert_eq!(peak, cap, "Chat and workers never filled the shared limit");
    }
    json!({"peak_turns":peak,"peak_worker_turns":worker_peak,"unique_worker_inputs":input.len(),
        "worker_terminals":terminals.len(),"parent_reports":main_notices.len(),
        "peer_input_since_intake_ms":distribution(delays)})
}

fn owner_usage(host: &Host) -> (f64, u64) {
    let pid = host.child.id().to_string();
    let ps = Command::new("ps")
        .env_clear()
        .env("PATH", "/bin:/usr/bin")
        .args(["-p", &pid, "-o", "time=", "-o", "rss="])
        .output()
        .unwrap();
    assert!(ps.status.success());
    let line = std::str::from_utf8(&ps.stdout).unwrap();
    let mut parts = line.split_whitespace();
    let cpu = parts
        .next()
        .unwrap()
        .split(':')
        .fold(0., |v, n| 60. * v + n.parse::<f64>().unwrap());
    (cpu, parts.next().unwrap().parse().unwrap())
}

// No snapshot traffic between the samples. A foreground host necessarily
// retains its stdio client, even though the client is idle and there is no UI.
fn idle(host: &Host, lab: &Lab) -> Value {
    let seconds =
        std::env::var("MX_CAPACITY_IDLE_SECONDS").map_or(600, |s| s.parse::<u64>().unwrap());
    assert!((1..=600).contains(&seconds));
    let start = Instant::now();
    let (before, rss) = owner_usage(host);
    let mut samples = vec![rss];
    let duration = Duration::from_secs(seconds);
    loop {
        let children = Command::new("pgrep")
            .env_clear()
            .env("PATH", "/bin:/usr/bin")
            .args(["-P", &host.child.id().to_string()])
            .output()
            .unwrap();
        assert_eq!(
            children.status.code(),
            Some(1),
            "retained helper or failed process check"
        );
        lab.no_children();
        samples.push(owner_usage(host).1);
        if start.elapsed() >= duration {
            break;
        }
        thread::sleep(Duration::from_secs(15).min(duration.saturating_sub(start.elapsed())));
    }
    let (after, _) = owner_usage(host);
    let wall = start.elapsed().as_secs_f64();
    json!({"duration_s":wall,"cpu_one_core_percent":(after-before)*100./wall,
        "rss_kib":samples,"owner_only":true,"requested_s":seconds})
}

fn task_targets(s: &Value) -> BTreeMap<String, Value> {
    rows(s)
        .iter()
        .map(|a| {
            let mut t = a["target"].clone();
            let key = t["task_id"].as_str().unwrap().to_string();
            t.as_object_mut().unwrap().remove("owner_id");
            t.as_object_mut().unwrap().remove("epoch");
            (key, t)
        })
        .collect()
}

#[test]
#[ignore = "requires the controlled host fixture and pinned peer"]
fn probe() {
    let (scenario, n): (String, usize) = match (
        std::env::var_os("MX_CAPACITY_CASE"),
        std::env::var_os("MX_CAPACITY_COUNT"),
    ) {
        (None, None) => ("active".into(), 2),
        (Some(case), Some(count)) => (
            case.into_string().unwrap(),
            count.to_str().unwrap().parse().unwrap(),
        ),
        _ => panic!("set both MX_CAPACITY_CASE and MX_CAPACITY_COUNT"),
    };
    let scenario = scenario.as_str();
    let cap = match scenario {
        "active" if matches!(n, 1 | 2 | 5 | 10 | 20) => n,
        "independent" | "chain" if matches!(n, 1 | 5 | 10 | 20) => 8,
        "idle" | "burst" if n == 50 => 4,
        // One unacknowledged input, one healthy worker and the Chat reserve.
        "faults" if n == 5 => 3,
        _ => panic!("unknown workload or tier"),
    };
    let lab = Lab::new();
    let mut host = lab.connected();
    configure(&mut host, cap);
    let mut items: Vec<_> = (0..n).map(|i| item(i, scenario)).collect();
    if scenario == "independent" {
        for (i, item) in items.iter_mut().enumerate() {
            let path = lab.path.join(format!("sample-{i}"));
            fs::rename(project(&lab), &path).unwrap();
            host.main(json!({"op":"add_project","path":path}));
            let s = host.read("snapshot");
            let project = s["projects"]
                .as_array()
                .unwrap()
                .iter()
                .find(|p| p["path"] == json!(path))
                .unwrap();
            item["project_id"] = project["id"].clone();
        }
    }
    let initial = host.read("snapshot");
    let target = main_target(&initial);
    let mut snapshots = vec![];
    let chain = scenario == "chain";
    let reports = chain || scenario == "independent";
    let fault = scenario == "faults";
    let flood = scenario == "burst";
    if chain {
        lab.mark("finish-scope");
    }
    let intake = if chain {
        json!({"v":VERSION,"op":"send","mode":"queue","id":"intake","text":format!("capacity-chain-{n}"),"target":target})
    } else {
        json!({"v":VERSION,"op":"batch","id":"intake","items":if flood || fault{&items[..1]}else{&items[..]},"target":target})
    };
    let started = wall_ms();
    let start = Instant::now();
    let receipt = host.accept(intake.clone());
    let mut intake_times = vec![elapsed(start)];
    if fault {
        sample(&mut host, &mut snapshots, |_| lab.inputs() == ["no-ack"]);
        let more = json!({"op":"batch","id":"healthy","items":&items[1..],"target":target});
        let t = Instant::now();
        host.accept(more);
        intake_times.push(elapsed(t));
    }
    if flood {
        let requests:Vec<_>=items[1..].iter().enumerate().map(|(i,item)|
            json!({"v":VERSION,"op":"batch","id":format!("burst-{i}"),"items":[item],"target":target})).collect();
        intake_times.extend(burst(&mut host, &requests));
        assert_eq!(intake_times.len(), 50);
    }
    assert_eq!(host.accept(intake.clone()), receipt);
    let mut different = intake.clone();
    if chain {
        different["text"] = json!("capacity-chain-2-changed");
    } else {
        different["items"][0]["text"] = json!("changed");
    }
    let conflict = host.reject(different);
    assert_eq!(conflict["code"], "conflict");
    let accepted = sample(&mut host, &mut snapshots, |s| rows(s).len() == n + 1);
    let accepted_ms = elapsed(start);
    let expected = if chain || fault {
        1
    } else {
        background_slots(cap).min(n)
    };
    let peak = sample(&mut host, &mut snapshots, |s| {
        let workers = rows(s)
            .iter()
            .filter(|a| a["target"]["task_id"] != "main" && a["state"] == "busy")
            .count();
        assert!(
            workers <= expected,
            "background limit exceeded: {:?}",
            groups(s)
        );
        workers == expected
            && (!fault || lab.inputs().contains(&"no-ack".to_owned()))
            && (!chain || agent(s, "main")["state"] == "idle")
    });
    let plateau = groups(&peak);
    let plateau_rss = owner_usage(&host).1;
    assert_eq!(rows(&accepted).len(), n + 1);
    let reservations = limit(&mut host, &peak);
    assert_eq!(reservations["active"], expected + usize::from(fault));
    if !chain && cap > 1 && n > background_slots(cap) {
        let waiting = rows(&peak)
            .iter()
            .filter(|a| !a["queue"].as_array().unwrap().is_empty())
            .collect::<Vec<_>>();
        assert_eq!(waiting.len(), n - background_slots(cap));
        for worker in waiting {
            assert_eq!(worker["state"], "blocked");
            assert!(
                worker["reason"]
                    .as_str()
                    .is_some_and(|r| r.contains("reserved for main Chat")),
                "missing capacity explanation: {worker}"
            );
        }
    }
    println!(
        "MX_CAPACITY_PLATEAU {}",
        json!({"scenario":scenario,"tier":n,"reservations":reservations,"groups":plateau})
    );
    let mut stale = agent(&peak, "r0")["target"].clone();
    stale["owner_id"] = json!("stale");
    stale_actions(&mut host, &stale);
    let mut queue_ms = Value::Null;
    let mut held_response_ms = None;
    if !fault {
        let send = json!({"op":"send","mode":"queue","target":main_target(&peak),"text":"check parent","id":"parent"});
        let started = Instant::now();
        let saved = host.accept(send.clone());
        queue_ms = json!(elapsed(started));
        assert_eq!(host.accept(send), saved);
        if cap == 1 {
            let snapshot = host.read("snapshot");
            let main = agent(&snapshot, "main");
            assert_eq!(main["state"], "blocked");
            assert_eq!(main["queue"][0]["text"], "check parent");
            assert!(
                main["reason"]
                    .as_str()
                    .is_some_and(|r| r.contains("Waiting for an active turn slot"))
            );
            assert_eq!(limit(&mut host, &snapshot)["active"], 1);
            assert!(!parent_answered(&snapshot));
        } else if expected == background_slots(cap) {
            // Never unlock the workers to help the primary succeed. The
            // answer must arrive while the same background turns are held.
            sample(&mut host, &mut snapshots, |s| {
                for worker in rows(&peak).iter().filter(|a| a["state"] == "busy") {
                    let current = agent(s, worker["target"]["task_id"].as_str().unwrap());
                    assert_eq!(current["target"], worker["target"]);
                    assert_eq!(current["state"], "busy");
                }
                parent_answered(s)
            });
            held_response_ms = Some(elapsed(started));
            // The first reply can precede the terminal event. Wait for its
            // final target before making a target-bound settings request.
            let settled = sample(&mut host, &mut snapshots, |s| {
                agent(s, "main")["state"] == "idle"
            });
            assert_eq!(limit(&mut host, &settled)["active"], expected);
        }
    }
    let released = Instant::now();
    lab.mark(if reports {
        "finish-leaf"
    } else {
        "finish-wait"
    });
    let mut parent_response = None;

    let mut final_snapshot;
    loop {
        let before = Instant::now();
        final_snapshot = host.read("snapshot");
        snapshots.push(elapsed(before));
        if held_response_ms.is_none()
            && parent_response.is_none()
            && parent_answered(&final_snapshot)
        {
            parent_response = Some(elapsed(released));
        }
        let done = rows(&final_snapshot).iter().all(|a| {
            if fault && a["target"]["task_id"] == "r0" {
                return a["state"] == "starting";
            }
            let root = a["target"]["task_id"] == "main";
            let expected = if reports && !root {
                "completed"
            } else {
                "idle"
            };
            a["state"] == expected
                && a["queue"] == json!([])
                && (root || a["target"]["session_id"].is_string())
        });
        if done {
            break;
        }
        assert!(
            released.elapsed() < Duration::from_secs(360),
            "failed to drain: {:?}",
            groups(&final_snapshot)
        );
        thread::sleep(Duration::from_millis(100));
    }
    let drain_ms = elapsed(released);
    if !fault {
        assert!(
            held_response_ms.is_some() || parent_response.is_some(),
            "missing parent response"
        );
    }
    let counts = measurements(&lab, &final_snapshot, scenario, n, cap, started);
    let drained_rss = owner_usage(&host).1;
    let parked = if scenario == "idle" {
        idle(&host, &lab)
    } else {
        Value::Null
    };
    let effects = lab.inputs();
    if fault {
        host.child.kill().unwrap();
        assert!(!host.exit().success());
    } else {
        host.quit();
    }
    lab.no_children();
    let reconnect = Instant::now();
    let mut next = lab.launch();
    let recovered = next.read("hello");
    let reconnect_ms = elapsed(reconnect);
    assert_ne!(recovered["owner_id"], final_snapshot["owner_id"]);
    assert_eq!(task_targets(&recovered), task_targets(&final_snapshot));
    assert_eq!(next.accept(intake), receipt);
    stale_actions(&mut next, main_target(&final_snapshot));
    let current = limit(&mut next, &recovered);
    assert_eq!(current["limit"], cap);
    assert_eq!(current["active"], usize::from(fault));
    if fault {
        assert_eq!(agent(&recovered, "r0")["state"], "uncertain");
        next.reject(json!({"op":"resume","target":agent(&recovered,"r0")["target"]}));
    }
    let stable = sample(&mut next, &mut snapshots, |s| rows(s).len() == n + 1);
    assert_eq!(task_targets(&stable), task_targets(&recovered));
    assert_eq!(stable["evidence"], recovered["evidence"]);
    assert_eq!(
        stable["evidence"].as_array().unwrap().len(),
        if reports { n } else { 0 }
    );
    next.quit();
    lab.no_children();
    assert_eq!(effects, lab.inputs(), "replayed effect on recovery");
    if scenario == "independent" {
        for i in 0..n {
            assert_eq!(
                fs::read_to_string(lab.path.join(format!("sample-{i}/file"))).unwrap(),
                "borrowed uncommitted changes"
            );
        }
    }
    println!(
        "MX_CAPACITY_RESULT {}",
        json!({
            "scenario":scenario,"accepted_workers":n,"limit":cap,"receipt_ms":distribution(intake_times),
            "receipt_kind":if chain {"main_request"} else {"batch"},
            "visible_in_host_ms":accepted_ms,"parent_enqueue_ms":queue_ms,
            "parent_response_while_workers_held_ms":held_response_ms,
            "parent_response_after_release_ms":parent_response,"drain_ms":drain_ms,
            "snapshot_ms":distribution(snapshots),"rehydrate_ms":reconnect_ms,
            "accepted_groups":groups(&accepted),"peak_groups":plateau,"recovered_groups":groups(&stable),"idle":parked,
            "plateau_owner_rss_kib":plateau_rss,"after_drain_owner_rss_kib":drained_rss,"counts":counts
        })
    );
}
