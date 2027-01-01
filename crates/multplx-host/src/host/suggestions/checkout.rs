//! A detached suggestion borrows the same directory as its thread. Cancelling
//! a request and closing its CLI are separate events. Keep the worktree's
//! existing occupancy check authoritative, but run it after our reader exits.
use super::*;

pub(super) struct Read {
    workspace: String,
    chat: String,
    closed: mpsc::Receiver<()>,
}

pub(in crate::host) struct Closing(Vec<mpsc::Receiver<()>>);

impl Closing {
    // Called on the existing preparation thread, never the host event loop.
    // A stuck provider must still fail the normal allocation check.
    pub(in crate::host) fn wait(self) {
        let deadline = Instant::now() + Duration::from_secs(3);
        for closed in self.0 {
            let _ = closed.recv_timeout(deadline.saturating_duration_since(Instant::now()));
        }
    }
}

impl Offers {
    pub(super) fn borrow_checkout(&mut self, workspace: &str, chat: &str) -> mpsc::Sender<()> {
        self.checkout_reads
            .retain(|read| matches!(read.closed.try_recv(), Err(mpsc::TryRecvError::Empty)));
        let (guard, closed) = mpsc::channel();
        self.checkout_reads.push(Read {
            workspace: workspace.to_owned(),
            chat: chat.to_owned(),
            closed,
        });
        guard
    }

    pub(in crate::host) fn reclaim_checkout(&mut self, workspace: &str) -> Closing {
        let mut closing = Vec::new();
        for read in self
            .checkout_reads
            .extract_if(.., |r| r.workspace == workspace)
        {
            self.preparing
                .take_if(|(t, _)| t.conversation_id == read.chat);
            self.predicting.remove(&read.chat);
            closing.push(read.closed);
        }
        Closing(closing)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_send_reclaims_only_reads_borrowing_its_checkout() {
        let mut offers = Offers::default();
        let warmup = offers.borrow_checkout("task", "task");
        let prediction = offers.borrow_checkout("task", "sidebar");
        let other = offers.borrow_checkout("other", "other");
        let closing = offers.reclaim_checkout("task");
        assert_eq!(closing.0.len(), 2);
        assert_eq!(offers.checkout_reads.len(), 1);
        let (tx, rx) = mpsc::channel();
        let reader = std::thread::spawn(move || {
            closing.wait();
            tx.send(()).unwrap();
        });
        drop(warmup);
        assert_eq!(
            rx.recv_timeout(Duration::from_millis(30)),
            Err(mpsc::RecvTimeoutError::Timeout)
        );
        drop(prediction);
        rx.recv_timeout(Duration::from_secs(1)).unwrap();
        reader.join().unwrap();
        drop(other);
        let _next = offers.borrow_checkout("next", "next");
        assert_eq!(offers.checkout_reads.len(), 1);
        assert_eq!(offers.checkout_reads[0].workspace, "next");
    }
}
