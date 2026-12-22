//! Catalog work stays on the provider thread. The owner reads immutable,
//! bounded display pages and only promotes a verified terminal result.
use super::*;
use crate::providers::{Error, Event, Observation};
use serde_json::{Value, json};
use std::sync::{Mutex, OnceLock};

const SLOW: Duration = Duration::from_secs(5);

#[derive(Clone)]
pub(super) struct Failure {
    owner: String,
    binding: String,
    state: &'static str,
    pages: Vec<Arc<Scan>>,
}

impl Scan {
    pub(super) fn retain_labels(
        &mut self,
        prior: &Scan,
        ambiguous: &BTreeSet<String>,
        limit: usize,
        mut room: usize,
    ) {
        let mut fallback = Self {
            owner: self.owner.clone(),
            binding: self.binding.clone(),
            observed: prior.observed,
            unconfirmed: true,
            ..Default::default()
        };
        let historical = prior.fallback.iter().flat_map(|s| &s.items);
        for (id, old) in prior.items.iter().chain(historical) {
            if self.items.contains_key(id)
                || self.offers.contains_key(id)
                || ambiguous.contains(id)
                || old.requires_installation() == Some(true)
                || old.restricted
            {
                continue;
            }
            let label = old.unconfirmed();
            let size = label.metadata_bytes();
            if self.items.len() + self.offers.len() + fallback.items.len() >= limit || size > room {
                self.omitted += 1;
                continue;
            }
            room -= size;
            fallback.items.insert(id.clone(), label);
        }
        if !fallback.items.is_empty() {
            self.fallback = Some(Arc::new(fallback));
        }
    }

    pub(super) fn partial_warning(&self, provider: &str) -> String {
        let categories = self
            .incomplete
            .iter()
            .map(|category| match *category {
                "apps" => "app directory",
                "installed" => "installed apps",
                "plugins" => "plugins",
                "mcp" => "MCP servers",
                _ => "skills",
            })
            .collect::<Vec<_>>();
        if categories.is_empty() {
            format!(
                "{provider} returned a partial inventory. Refresh to retry unavailable sources."
            )
        } else {
            format!(
                "{provider} returned a partial inventory. Refresh to retry {}.",
                categories.join(", ")
            )
        }
    }
}

#[derive(Default)]
struct Preview {
    pages: Vec<Arc<Scan>>,
    bytes: usize,
    items: usize,
}

pub(in crate::host) struct Discovery {
    started: Instant,
    provider: String,
    context: ScanContext,
    installed_only: bool,
    preview: Mutex<Preview>,
    pending: Mutex<Option<Vec<NativeCapability>>>,
    ready: OnceLock<Arc<Scan>>,
}

impl Discovery {
    pub(in crate::host) fn new(state: &State, provider: &str, installed_only: bool) -> Arc<Self> {
        Arc::new(Self {
            started: Instant::now(),
            provider: provider.to_owned(),
            context: ScanContext::capture(&state.native, provider, &state.providers[provider]),
            installed_only,
            preview: Mutex::default(),
            pending: Mutex::default(),
            ready: OnceLock::new(),
        })
    }

    // The driver's account guard runs before this callback. The owner
    // separately checks the active connection before showing any labels.
    pub(in crate::host) fn observe(&self, event: Observation) -> Option<Observation> {
        match event {
            Observation::Event(Event::NativePreview(entries)) => {
                self.preview(entries);
                None
            }
            Observation::Event(Event::NativeInventory(entries)) => {
                if let Ok(mut pending) = self.pending.lock() {
                    accumulate(&mut pending, entries);
                }
                None
            }
            Observation::Event(Event::Probed) => {
                if let Some(entries) = self.pending.lock().ok()?.take() {
                    let scan = prepare(
                        &self.context,
                        entries,
                        self.installed_only,
                        NativeCapability::MAX_ITEMS,
                        MAX_METADATA_BYTES,
                    );
                    let _ = self.ready.set(Arc::new(scan));
                }
                Some(event)
            }
            _ => Some(event),
        }
    }

    fn preview(&self, entries: Vec<NativeCapability>) {
        let Ok(preview) = self.preview.lock() else {
            return;
        };
        let mut bytes = MAX_METADATA_BYTES - preview.bytes;
        let mut slots = NativeCapability::MAX_ITEMS - preview.items;
        drop(preview);
        let mut page = Scan {
            owner: self.context.owner.clone(),
            binding: self.context.binding.clone(),
            observed: now(),
            ..Default::default()
        };
        for mut item in entries {
            if slots == 0 || bytes == 0 {
                break;
            }
            if !item.sanitize() {
                continue;
            }
            let key = digest(&(&page.owner, &item.kind, &item.id));
            item.resolve_parents(&page.owner);
            let row = item.unconfirmed();
            let size = row.metadata_bytes();
            if size > bytes {
                continue;
            }
            bytes -= size;
            slots -= 1;
            page.items.insert(key, row);
        }
        if !page.items.is_empty()
            && let Ok(mut preview) = self.preview.lock()
        {
            preview.items = NativeCapability::MAX_ITEMS - slots;
            preview.bytes = MAX_METADATA_BYTES - bytes;
            preview.pages.push(Arc::new(page));
        }
    }

    pub(in crate::host) fn has_result(&self) -> bool {
        self.ready.get().is_some()
    }

    pub(in crate::host) fn publish(
        &self,
        inventory: &mut Inventory,
        provider: &str,
        active: &setup::Account,
    ) -> Result<(), String> {
        let scan = self
            .ready
            .get()
            .ok_or("The CLI did not return its integration catalog. Refresh tools to retry.")?;
        if provider != self.provider
            || scan.owner != owner(provider, active)
            || scan.binding != binding(active)
        {
            return Err(accounts::VERIFY.into());
        }
        publish(inventory, provider, Arc::clone(scan));
        Ok(())
    }

    pub(super) fn display(&self, current: &mut Inventory) {
        let Some((id, pin)) = current.connections.get(&self.provider) else {
            return;
        };
        if *id != self.context.owner || *pin != self.context.binding {
            return;
        }
        let status = if self.started.elapsed() >= SLOW {
            "slow"
        } else {
            "discovering"
        };
        current.discovery.insert(self.provider.clone(), status);
        if let Ok(preview) = self.preview.lock()
            && !preview.pages.is_empty()
        {
            current
                .previews
                .entry(self.provider.clone())
                .or_default()
                .extend(preview.pages.iter().cloned());
        }
    }
}

impl Inventory {
    pub(in crate::host) fn revision(&self) -> u64 {
        self.generation
    }

    pub(in crate::host) fn changed(&mut self) {
        self.generation = self.generation.wrapping_add(1);
    }

    pub(in crate::host) fn failed(
        &mut self,
        provider: &str,
        account: &setup::Account,
        error: Option<&Error>,
    ) {
        self.failed_probe(provider, account, error, None);
    }

    pub(in crate::host) fn failed_probe(
        &mut self,
        provider: &str,
        account: &setup::Account,
        error: Option<&Error>,
        feed: Option<&Discovery>,
    ) {
        let state = match error {
            Some(Error::Auth | Error::InvalidAuth) => "needs_authentication",
            Some(
                Error::Transport
                | Error::Timeout
                | Error::Deadline(_)
                | Error::Outage
                | Error::AccountMetadata,
            ) => "temporarily_unavailable",
            _ => "failed",
        };
        let owner = owner(provider, account);
        let binding = binding(account);
        let mut pages = Vec::new();
        if state == "temporarily_unavailable"
            && !account.verification_required
            && let Some(feed) = feed
            && feed.provider == provider
            && feed.context.owner == owner
            && feed.context.binding == binding
            && let Ok(preview) = feed.preview.lock()
        {
            pages.clone_from(&preview.pages);
        }
        self.failures.insert(
            provider.into(),
            Failure {
                owner,
                binding,
                state,
                pages,
            },
        );
        self.changed();
    }

    pub(super) fn status(&mut self, state: &State) {
        self.failures.retain(|provider, failure| {
            state.providers.get(provider).is_some_and(|account| {
                failure.owner == owner(provider, account) && failure.binding == binding(account)
            })
        });
        for (provider, scan) in &self.scans {
            let status = if scan.partial || scan.omitted != 0 {
                "partial"
            } else {
                "available"
            };
            self.discovery.insert(provider.clone(), status);
        }
        for (provider, failure) in &self.failures {
            self.discovery.insert(provider.clone(), failure.state);
        }
    }

    pub(in crate::host) fn display(host: &Host) -> Self {
        let state = host.store.state();
        let mut current = Self::capture(state);
        current.agents = integrations::Agents::capture(host);
        for (provider, scan) in &current.scans {
            if let Some(labels) = &scan.fallback {
                current
                    .previews
                    .insert(provider.clone(), vec![Arc::clone(labels)]);
            }
        }
        for (provider, failure) in &current.failures {
            if current.connections.contains_key(provider) && !failure.pages.is_empty() {
                current
                    .previews
                    .entry(provider.clone())
                    .or_default()
                    .extend(failure.pages.iter().cloned());
            }
        }
        for run in host.runs.values() {
            if let Some(discovery) = run.probe.as_ref().and_then(|p| p.visible_discovery(state)) {
                discovery.display(&mut current);
            }
        }
        current
    }

    pub(super) fn display_revision(&self, stamp: &str) -> String {
        let pages: Vec<_> = self
            .previews
            .iter()
            .map(|(provider, pages)| {
                (
                    provider,
                    pages.len(),
                    pages.last().map(|page| page.observed),
                )
            })
            .collect();
        digest(&(stamp, pages, self.agents.revision()))
    }

    pub(in crate::host) fn progress(&self) -> Value {
        let stamp = self.stamp();
        json!({
            "native_stamp":stamp,
            "native_revision":self.display_revision(&stamp),
            "native_discovery":self.discovery
        })
    }
}

#[test]
fn slow_status_is_derived_without_a_tick_or_a_new_receipt() {
    let mut state = State::initial(&Lease {
        root_id: "workspace".into(),
        owner_id: "owner".into(),
        epoch: 1,
    });
    state.providers.insert(
        "codex".into(),
        setup::Account {
            identity: "cli:one".into(),
            cli_profile: Some("profile".into()),
            digest: "package".into(),
            ..Default::default()
        },
    );
    let mut feed = Discovery::new(&state, "codex", false);
    Arc::get_mut(&mut feed).unwrap().started -= SLOW;
    let mut current = Inventory::capture(&state);
    let revision = current.revision();
    feed.display(&mut current);
    assert_eq!(current.discovery["codex"], "slow");
    assert_eq!(current.revision(), revision);
}
