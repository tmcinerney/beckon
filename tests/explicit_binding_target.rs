use std::{
    fs,
    io::{BufRead, BufReader, ErrorKind, Write},
    os::unix::net::UnixListener,
    path::PathBuf,
    process::{Command, Stdio},
    thread,
    time::{Duration, Instant},
};

use serde_json::{Value, json};

struct FakeDaemon {
    directory: PathBuf,
    listener: UnixListener,
}

impl FakeDaemon {
    fn new(case: &str) -> Self {
        // Keep the path short for sockaddr_un, even in deeply nested checkouts.
        fs::create_dir_all("target").unwrap();
        let directory = PathBuf::from(format!("target/cli-{case}-{}", std::process::id()));
        fs::create_dir(&directory).unwrap();
        let listener = UnixListener::bind(directory.join("beckon.sock")).unwrap();
        listener.set_nonblocking(true).unwrap();
        fs::create_dir(directory.join("beckon")).unwrap();
        fs::write(
            directory.join("beckon/config.toml"),
            r#"[[sources]]
id = "stale-source"
list = ["not-a-live-adapter"]
[sources.identity]
scope_env = "REX_SESSION"
id_env = "REX_BLOCK"
"#,
        )
        .unwrap();
        Self {
            directory,
            listener,
        }
    }

    fn cli(&self, args: &[&str]) -> Command {
        let mut command = Command::new(env!("CARGO_BIN_EXE_beckon"));
        command
            .args(args)
            .current_dir(&self.directory)
            .env("XDG_RUNTIME_DIR", ".")
            .env("XDG_CONFIG_HOME", ".")
            .env("XDG_STATE_HOME", ".")
            .env("REX_SESSION", "session:stale")
            .env("REX_BLOCK", "block:stale")
            .env("HERDR_PANE_ID", "pane:stale");
        command
    }

    fn request(&self, args: &[&str]) -> Value {
        let timeout = Duration::from_secs(5);
        let deadline = Instant::now() + timeout;
        let mut child = self.cli(args).stdout(Stdio::null()).spawn().unwrap();
        let mut stream = loop {
            match self.listener.accept() {
                Ok((stream, _)) => break stream,
                Err(error) if error.kind() == ErrorKind::WouldBlock => {
                    assert!(
                        child.try_wait().unwrap().is_none(),
                        "no request for {args:?}"
                    );
                    if Instant::now() >= deadline {
                        child.kill().unwrap();
                        child.wait().unwrap();
                        panic!("timed out waiting for request for {args:?}");
                    }
                    thread::sleep(Duration::from_millis(5));
                }
                Err(error) => panic!("accept fake client: {error}"),
            }
        };
        // macOS can inherit nonblocking mode from the listener.
        stream.set_nonblocking(false).unwrap();
        stream.set_read_timeout(Some(timeout)).unwrap();
        let mut line = String::new();
        BufReader::new(&stream).read_line(&mut line).unwrap();
        writeln!(&mut stream, r#"{{"type":"ok","data":null}}"#).unwrap();
        drop(stream);
        assert!(child.wait().unwrap().success(), "command failed: {args:?}");
        serde_json::from_str(&line).unwrap()
    }
}

impl Drop for FakeDaemon {
    fn drop(&mut self) {
        fs::remove_dir_all(&self.directory).unwrap();
    }
}

#[test]
fn inherited_identity_never_authorizes_implicit_pane_mutations() {
    let fake = FakeDaemon::new("implicit");
    // No socket for these cases: a regression attempting IPC fails immediately.
    fs::remove_file(fake.directory.join("beckon.sock")).unwrap();
    for args in [
        &["bind"][..],
        &["bind", "--key", "f2"],
        &["bind", "--session", "session:explicit"],
        &["bind", "--pane", ""],
        &["bind", "--pane", " \t"],
        &["release"],
        &["release", "--session", "session:explicit"],
        &["release", "--pane", ""],
        &["release", "--pane", " \t"],
    ] {
        let output = fake.cli(args).output().unwrap();
        let stderr = String::from_utf8_lossy(&output.stderr);
        assert!(!output.status.success(), "unexpected success for {args:?}");
        assert!(
            stderr.contains("explicit nonblank --pane"),
            "{args:?}: {stderr}"
        );
    }
}

#[test]
fn explicit_target_does_not_inherit_source_routing() {
    let fake = FakeDaemon::new("explicit");
    for (command, request_type) in [("bind", "bind"), ("release", "release_pane")] {
        let mut args = vec![command, "--pane", "block:verified"];
        let request = fake.request(&args);
        assert_eq!(request["op"], request_type);
        assert_eq!(request["pane_id"], "block:verified");
        assert_eq!(request.get("source"), Some(&Value::Null));
        assert_eq!(request.get("session"), Some(&Value::Null));

        args.extend(["--session", "session:verified"]);
        let request = fake.request(&args);
        assert_eq!(request["op"], request_type);
        assert_eq!(request["pane_id"], "block:verified");
        assert_eq!(request.get("source"), Some(&Value::Null));
        assert_eq!(request["session"], "session:verified");
    }
    assert_eq!(
        fake.request(&["release", "--key", "f2"]),
        json!({"op":"release_key","key":"f2"})
    );
    assert_eq!(
        fake.request(&["release", "--all"]),
        json!({"op":"release_all"})
    );
}
