//! One source/navigation job lease with bounded mailboxes. Source-private
//! handlers return immutable data; only the main-thread owner applies results.
//! This is NOT a HID transport actor and owns no device lifetime.
use std::{
    sync::mpsc::{self, Receiver, SyncSender, TryRecvError},
    time::Instant,
};

struct Work<J> {
    id: u64,
    deadline: Instant,
    job: J,
}
struct Completion<R> {
    id: u64,
    finished_at: Instant,
    result: Option<R>,
}
struct Active {
    id: u64,
    deadline: Instant,
    timed_out: bool,
}
pub enum JobOutcome<R> {
    Completed { id: u64, result: R },
    TimedOut { id: u64 },
    WorkerStopped { id: u64 },
}
pub struct SourceJobs<J, R> {
    requests: SyncSender<Work<J>>,
    results: Receiver<Completion<R>>,
    active: Option<Active>,
    next_id: u64,
}

impl<J: Send + 'static, R: Send + 'static> SourceJobs<J, R> {
    /// Factory runs ON the worker so a source set with RefCell/private caches
    /// need not become shared or Send. No core/config/binding writes in handler.
    pub fn spawn<F, H>(factory: F) -> std::io::Result<Self>
    where
        F: FnOnce() -> H + Send + 'static,
        H: FnMut(J, Instant) -> R + 'static,
    {
        let (tx, rx) = mpsc::sync_channel::<Work<J>>(1);
        let (done, out) = mpsc::sync_channel(1);
        std::thread::Builder::new()
            .name("beckon-source-jobs".into())
            .spawn(move || {
                let mut handler = factory();
                while let Ok(work) = rx.recv() {
                    let result =
                        (Instant::now() < work.deadline).then(|| handler(work.job, work.deadline));
                    if done
                        .try_send(Completion {
                            id: work.id,
                            finished_at: Instant::now(),
                            result,
                        })
                        .is_err()
                    {
                        break;
                    }
                }
            })?;
        Ok(Self {
            requests: tx,
            results: out,
            active: None,
            next_id: 0,
        })
    }
    pub fn is_busy(&self) -> bool {
        self.active.is_some()
    }
    pub fn submit(&mut self, job: J, deadline: Instant) -> Result<u64, &'static str> {
        if self.active.is_some() {
            return Err("source worker busy");
        }
        let id = self
            .next_id
            .checked_add(1)
            .ok_or("source job id exhausted")?;
        self.requests
            .try_send(Work { id, deadline, job })
            .map_err(|_| "source worker unavailable")?;
        self.next_id = id;
        self.active = Some(Active {
            id,
            deadline,
            timed_out: false,
        });
        Ok(id)
    }
    pub fn poll(&mut self, now: Instant) -> Option<JobOutcome<R>> {
        let active = self.active.as_mut()?;
        match self.results.try_recv() {
            Ok(done) => {
                if done.id != active.id {
                    return None;
                }
                let active = self.active.take().expect("active job");
                if active.timed_out {
                    return None;
                }
                if now >= active.deadline
                    || done.finished_at >= active.deadline
                    || done.result.is_none()
                {
                    return Some(JobOutcome::TimedOut { id: active.id });
                }
                Some(JobOutcome::Completed {
                    id: done.id,
                    result: done.result.expect("unexpired command result"),
                })
            }
            Err(TryRecvError::Disconnected) => {
                let active = self.active.take().expect("active job");
                if active.timed_out {
                    None
                } else {
                    Some(JobOutcome::WorkerStopped { id: active.id })
                }
            }
            Err(TryRecvError::Empty) => {
                if now >= active.deadline && !active.timed_out {
                    // AIDEV-NOTE: a timed-out job must not wedge the worker forever.
                    // Take `active` now so is_busy() clears and the next job can run;
                    // if the stale result arrives later it is dropped by id check.
                    let expired = self.active.take().expect("active job");
                    Some(JobOutcome::TimedOut { id: expired.id })
                } else {
                    None
                }
            }
        }
    }
}
// Dropping the request sender retires the worker after its current bounded job.
// There is deliberately no main-thread join, replay or replacement worker.

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    // A job whose worker never answers must clear `active` once its deadline
    // passes, so is_busy() stops blocking every later navigation/refresh.
    #[test]
    fn timed_out_job_clears_busy_so_the_next_job_can_run() {
        struct Never(std::sync::mpsc::Receiver<()>);
        let (ignore_tx, ignore_rx) = mpsc::channel::<()>();
        let mut jobs: SourceJobs<Never, ()> = SourceJobs::spawn(move || {
            move |job: Never, _deadline: Instant| {
                // Hang forever: the worker thread blocks on this job.
                let _ = job.0.recv();
            }
        })
        .unwrap();

        let deadline = Instant::now() + Duration::from_millis(50);
        let id = jobs.submit(Never(ignore_rx), deadline).unwrap();
        assert!(jobs.is_busy());

        // Drain poll until the timeout is observed.
        let mut observed_timeout = false;
        let limit = Instant::now() + Duration::from_secs(5);
        while Instant::now() < limit {
            if let Some(JobOutcome::TimedOut { id: timed }) =
                jobs.poll(Instant::now() + Duration::from_secs(1))
            {
                assert_eq!(timed, id);
                observed_timeout = true;
                break;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        assert!(observed_timeout, "expected the hung job to time out");
        assert!(!jobs.is_busy(), "a timed-out job must clear busy");

        // The hung worker must return to its recv loop before the next submit
        // can be queued (the request mailbox has capacity 1). Release the gate
        // and wait for the worker to finish job 1, then submit job 2, which
        // hangs on a channel the test keeps open.
        drop(ignore_tx);
        let drained = Instant::now() + Duration::from_secs(5);
        let second = loop {
            let (keep_tx, hang_rx) = mpsc::channel::<()>();
            match jobs.submit(Never(hang_rx), Instant::now() + Duration::from_secs(30)) {
                Ok(id) => break (id, keep_tx),
                Err(_) => {
                    drop(keep_tx);
                    let _ = jobs.poll(Instant::now());
                    assert!(Instant::now() < drained, "worker never drained its mailbox");
                    std::thread::sleep(Duration::from_millis(5));
                }
            }
        };
        assert!(second.0 > id, "the second job must get a fresh id");
        assert!(jobs.is_busy());
        drop(second.1);
    }
}
