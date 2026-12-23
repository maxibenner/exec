use std::{
    io,
    process::ExitStatus,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};
use tokio::{process::Child, time::sleep};

// A command owns its process group until it settles. Only groups with live
// descendants need a watcher after that. The registry lets teardown stop them
// synchronously, including jobs that ignore TERM or redirected their output.
static GROUPS: Mutex<Vec<Arc<Job>>> = Mutex::new(Vec::new());

struct Job {
    session: String,
    pid: libc::pid_t,
    // Once Bash was reaped its PID cannot be reassigned until the whole
    // original group is gone. Never signal a new leader with a recycled PID.
    reaped: AtomicBool,
}

impl Job {
    fn signal(&self, signal: i32) -> bool {
        // SAFETY: kill takes scalars only. Signal 0 probes existence; the
        // negative PID addresses only the group created by process_group(0).
        unsafe {
            if self.reaped.load(Ordering::Relaxed) && libc::kill(self.pid, 0) == 0 {
                return false;
            }
            libc::kill(-self.pid, signal) == 0
        }
    }
}

pub(super) fn stop_session(id: &str) {
    GROUPS.lock().unwrap().retain(|job| {
        if job.session == id {
            job.signal(libc::SIGKILL);
            false
        } else {
            true
        }
    });
}

pub(super) struct ProcessGroup(Arc<Job>);

impl ProcessGroup {
    pub(super) fn new(session: String, pid: u32) -> Self {
        let job = Arc::new(Job {
            session,
            pid: pid as libc::pid_t,
            reaped: Default::default(),
        });
        let mut groups = GROUPS.lock().unwrap();
        groups.retain(|g| g.pid != job.pid);
        groups.push(job.clone());
        Self(job)
    }

    pub(super) async fn terminate(&self, child: &mut Child) -> io::Result<ExitStatus> {
        self.0.signal(libc::SIGTERM);
        // Reap a cooperative leader promptly, but still escalate for resistant children.
        let grace = sleep(Duration::from_millis(250));
        tokio::pin!(grace);
        let status = tokio::select! {
            status = child.wait() => {
                self.0.reaped.store(status.is_ok(), Ordering::Relaxed);
                grace.await;
                Some(status)
            },
            _ = &mut grace => None,
        };
        self.kill();
        match status {
            Some(status) => status,
            None => child.wait().await,
        }
    }

    fn kill(&self) {
        let mut groups = GROUPS.lock().unwrap();
        if let Some(index) = groups.iter().position(|g| Arc::ptr_eq(g, &self.0)) {
            groups.swap_remove(index);
            self.0.signal(libc::SIGKILL);
        }
    }

    fn has_descendants(&self) -> bool {
        let mut groups = GROUPS.lock().unwrap();
        let Some(index) = groups.iter().position(|g| Arc::ptr_eq(g, &self.0)) else {
            return false;
        };
        if self.0.signal(0) {
            true
        } else {
            groups.swap_remove(index);
            false
        }
    }

    pub(super) fn keep_background(self) {
        self.0.reaped.store(true, Ordering::Relaxed);
        if self.has_descendants() {
            tokio::spawn(async move {
                loop {
                    sleep(Duration::from_secs(1)).await;
                    if !self.has_descendants() {
                        break;
                    }
                }
            });
        }
    }
}

impl Drop for ProcessGroup {
    fn drop(&mut self) {
        // Also covers a dropped executor or Tokio runtime shutdown.
        self.kill();
    }
}
