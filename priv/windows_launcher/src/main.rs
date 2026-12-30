//! Starts a hob app's release on Windows with no console window. This is the program people
//! open: the Start menu, the desktop icon and an MSIX package all run it.
//!
//! It runs `bin\<otp_app>.bat start` beside itself and waits for it, which keeps the lock that
//! makes a second launch bring the running app forward. What the app prints goes to
//! `%LOCALAPPDATA%\<otp_app>\Logs\console.log`. When the app can't start, a message box says why
//! and `launcher.log` in the same folder repeats it.
#![cfg_attr(windows, windows_subsystem = "windows")]

mod config;
#[cfg_attr(windows, path = "windows.rs")]
#[cfg_attr(not(windows), path = "elsewhere.rs")]
mod platform;

use config::Config;
use std::fs::{File, OpenOptions};
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

struct Waits {
    /// An app that stops with an error this soon never got going, and the person who opened it is
    /// told. Later, they saw it stop, or stopped it themselves in Task Manager or by signing out.
    starting: Duration,
    /// How long a second launch looks for the first one's window: the app may still be starting,
    /// or be finishing after its window closed, and then the second launch starts it again.
    window: Duration,
}

const WAITS: Waits = Waits {
    starting: Duration::from_secs(60),
    window: Duration::from_secs(30),
};

const LOG_LIMIT: u64 = 2_000_000;

fn main() {
    // Another hob app may have started this one, and its RELEASE_VSN, RELEASE_SYS_CONFIG and so
    // on would win over this release's own.
    for (name, _) in std::env::vars_os() {
        if name.to_string_lossy().starts_with("RELEASE_") {
            std::env::remove_var(name);
        }
    }

    let exe = std::env::current_exe().unwrap_or_default();
    let folder = exe.parent().unwrap_or(Path::new(""));
    let config = match Config::read(folder) {
        Ok(config) => config,
        Err(problem) => {
            let title = exe.file_stem().unwrap_or_default().to_string_lossy();
            platform::show_error(&title, &problem);
            std::process::exit(1);
        }
    };

    let logs = config.logs();
    if let Err(problem) = run(folder, &config, &logs, &WAITS) {
        // The message box says the same, so a log that can't be written loses nothing.
        let _ = std::fs::write(logs.join("launcher.log"), &problem);
        platform::show_error(&config.name, &problem);
        std::process::exit(1);
    }
}

fn run(folder: &Path, config: &Config, logs: &Path, waits: &Waits) -> Result<(), String> {
    let _ = std::fs::create_dir_all(logs);
    let name = &config.name;

    let lock = format!("Local\\hob_{}", config.identifier);
    // The app may be running from another folder, a zip and an installation of it for example, so
    // whoever has the lock writes down where. Named as the lock is: two editions of an app can
    // share its logs.
    let holder = logs.join(format!("running-from-{}.txt", config.identifier));
    let turn = wait_for_turn(
        || platform::lock(&lock),
        || {
            let written_down = std::fs::read_to_string(&holder).map(PathBuf::from);
            written_down.is_ok_and(|other| platform::bring_forward(&other))
                || platform::bring_forward(folder)
        },
        waits.window,
    );
    let _lock = match turn {
        Ok(Turn::Start(lock)) => lock,
        Ok(Turn::Shown) => return Ok(()),
        Ok(Turn::NoWindow) => {
            return Err(format!(
                "{name} is already running, but its window can't be found. If you can't find it either, end {name} in Task Manager and open it again."
            ))
        }
        Err(error) => return Err(format!("Can't tell whether {name} is running: {error}")),
    };
    let _ = std::fs::write(&holder, folder.to_string_lossy().as_bytes());

    let script = folder.join("bin").join(platform::script(&config.otp_app));
    if !script.is_file() {
        return Err(format!(
            "{} is missing. Install {name} again.",
            script.display()
        ));
    }

    let console_path = logs.join("console.log");
    let console = open_console(&console_path);
    let printed_before = std::fs::metadata(&console_path).map_or(0, |file| file.len());
    let started = Instant::now();
    let code = platform::run(&script, folder, console)
        .map_err(|error| format!("Can't start {}: {error}", script.display()))?;

    if code != 0 && started.elapsed() < waits.starting {
        return Err(format!(
            "{name} could not start (exit code {code}).\n\n{}\n\nMore in {}",
            last_lines(&console_path, printed_before, 12),
            console_path.display()
        ));
    }
    Ok(())
}

#[derive(Debug, PartialEq, Eq)]
enum Turn<L> {
    /// Nobody else runs the app, for as long as this lock lives.
    Start(L),
    /// The app was already running, and its window is now in front.
    Shown,
    NoWindow,
}

fn wait_for_turn<L, E>(
    mut lock: impl FnMut() -> Result<Option<L>, E>,
    mut bring_forward: impl FnMut() -> bool,
    patience: Duration,
) -> Result<Turn<L>, E> {
    let deadline = Instant::now() + patience;
    loop {
        if let Some(lock) = lock()? {
            return Ok(Turn::Start(lock));
        }
        if bring_forward() {
            return Ok(Turn::Shown);
        }
        if Instant::now() >= deadline {
            return Ok(Turn::NoWindow);
        }
        std::thread::sleep(Duration::from_millis(200));
    }
}

/// Appended to, so that what a crashed run printed is still there after the next start. An app
/// that can't write its console log still starts.
fn open_console(path: &Path) -> Option<File> {
    if std::fs::metadata(path).is_ok_and(|file| file.len() > LOG_LIMIT) {
        let _ = std::fs::rename(path, path.with_file_name("console.1.log"));
    }
    OpenOptions::new().create(true).append(true).open(path).ok()
}

/// The last lines printed after `from`. cmd.exe writes in the system's code page, so what isn't
/// UTF-8 is replaced rather than refused.
fn last_lines(path: &Path, from: u64, count: usize) -> String {
    let mut printed = Vec::new();
    if let Ok(mut file) = File::open(path) {
        let _ = file
            .seek(SeekFrom::Start(from))
            .and_then(|_| file.read_to_end(&mut printed));
    }
    let text = String::from_utf8_lossy(&printed);
    let lines: Vec<&str> = text.lines().collect();
    lines[lines.len().saturating_sub(count)..].join("\n")
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;

    const NOW: Duration = Duration::ZERO;

    #[test]
    fn a_free_lock_starts_the_app_without_looking_for_a_window() {
        let turn = wait_for_turn(|| Ok::<_, ()>(Some("lock")), || panic!("looked"), NOW);
        assert_eq!(turn, Ok(Turn::Start("lock")));
    }

    #[test]
    fn a_running_app_is_brought_forward_and_not_started_again() {
        let turn = wait_for_turn(|| Ok::<Option<()>, ()>(None), || true, NOW);
        assert_eq!(turn, Ok(Turn::Shown));
    }

    #[test]
    fn an_app_that_was_just_closing_is_started_again() {
        let tries = Cell::new(0);
        let lock = || {
            tries.set(tries.get() + 1);
            Ok::<_, ()>((tries.get() == 3).then_some("lock"))
        };
        let turn = wait_for_turn(lock, || false, Duration::from_secs(10));
        assert_eq!(turn, Ok(Turn::Start("lock")));
    }

    #[test]
    fn a_running_app_without_a_window_is_reported() {
        let turn = wait_for_turn(|| Ok::<Option<()>, ()>(None), || false, NOW);
        assert_eq!(turn, Ok(Turn::NoWindow));
    }

    #[test]
    fn only_the_last_lines_are_quoted_and_odd_bytes_do_not_hide_them() {
        let path = std::env::temp_dir().join(format!("hob_tail_{}", std::process::id()));
        std::fs::write(&path, b"one\ntwo\r\ncaf\x82\r\nfour\n").unwrap();
        assert_eq!(last_lines(&path, 4, 2), "caf\u{fffd}\nfour");
        std::fs::remove_file(&path).unwrap();
    }

    #[cfg(unix)]
    mod starting {
        use super::*;
        /// A folder with a release script of its own, removed afterwards.
        struct Installed(PathBuf, Config);

        impl Installed {
            fn new(test: &str, script: Option<&str>) -> Self {
                let folder =
                    std::env::temp_dir().join(format!("hob_{test}_{}", std::process::id()));
                std::fs::create_dir_all(folder.join("bin")).unwrap();
                if let Some(script) = script {
                    std::fs::write(folder.join("bin/my_notes"), script).unwrap();
                }
                let config = Config {
                    name: "My Notes".into(),
                    otp_app: "my_notes".into(),
                    identifier: format!("com.example.{test}.{}", std::process::id()),
                };
                Self(folder, config)
            }

            fn run(&self) -> Result<(), String> {
                self.run_with(&WAITS)
            }

            fn run_with(&self, waits: &Waits) -> Result<(), String> {
                run(&self.0, &self.1, &self.0.join("logs"), waits)
            }

            /// Its lock, taken as a launcher in `folder` would, with a file for its window there.
            fn running_in(&self, folder: &Path) -> platform::Lock {
                let written_down = format!("running-from-{}.txt", self.1.identifier);
                std::fs::create_dir_all(self.0.join("logs")).unwrap();
                std::fs::create_dir_all(folder).unwrap();
                std::fs::write(
                    self.0.join("logs").join(written_down),
                    folder.to_str().unwrap(),
                )
                .unwrap();
                std::fs::write(folder.join("window"), "").unwrap();
                let lock = format!("Local\\hob_{}", self.1.identifier);
                platform::lock(&lock).unwrap().unwrap()
            }

            fn console(&self) -> PathBuf {
                self.0.join("logs/console.log")
            }
        }

        impl Drop for Installed {
            fn drop(&mut self) {
                let _ = std::fs::remove_dir_all(&self.0);
            }
        }

        #[test]
        fn the_release_is_started_and_what_it_prints_is_kept() {
            let app = Installed::new("starts", Some("echo \"$1 from $(pwd)\"; echo trouble >&2"));
            assert_eq!(app.run(), Ok(()));
            assert_eq!(app.run(), Ok(()));
            let line = format!("start from {}\ntrouble\n", app.0.display());
            assert_eq!(
                std::fs::read_to_string(app.console()).unwrap(),
                line.repeat(2)
            );
        }

        #[test]
        fn a_failed_start_says_what_this_run_printed() {
            let app = Installed::new("fails", Some("echo \"no database\"; exit 3"));
            std::fs::create_dir_all(app.0.join("logs")).unwrap();
            std::fs::write(app.console(), "from an earlier run\n").unwrap();

            let problem = app.run().unwrap_err();
            assert!(
                problem.contains("My Notes could not start (exit code 3)"),
                "{problem}"
            );
            assert!(problem.contains("no database"), "{problem}");
            assert!(!problem.contains("earlier"), "{problem}");
        }

        #[test]
        fn an_app_that_had_started_may_stop_with_any_code() {
            let app = Installed::new("stopped", Some("exit 3"));
            assert_eq!(
                app.run_with(&Waits {
                    starting: NOW,
                    ..WAITS
                }),
                Ok(())
            );
        }

        const NO_PATIENCE: Waits = Waits {
            starting: NOW,
            window: NOW,
        };

        #[test]
        fn a_copy_running_from_another_folder_is_brought_forward() {
            let app = Installed::new("elsewhere", Some("echo started"));
            let _lock = app.running_in(&app.0.join("other copy"));
            assert_eq!(app.run_with(&NO_PATIENCE), Ok(()));
            assert!(!app.console().exists());
        }

        #[test]
        fn a_copy_is_found_in_its_own_folder_whatever_was_written_down() {
            let app = Installed::new("own", Some("echo started"));
            let _lock = app.running_in(&app.0);
            for entry in std::fs::read_dir(app.0.join("logs")).unwrap() {
                std::fs::write(entry.unwrap().path(), "/gone").unwrap();
            }
            assert_eq!(app.run_with(&NO_PATIENCE), Ok(()));
        }

        #[test]
        fn another_edition_with_the_same_logs_is_not_taken_for_this_one() {
            let stable = Installed::new("stable", Some("echo started"));
            let mut beta = Installed::new("beta", None);
            beta.0.clone_from(&stable.0);
            let _open = beta.running_in(&stable.0.join("beta"));
            let stable_lock = format!("Local\\hob_{}", stable.1.identifier);
            let lock = platform::lock(&stable_lock).unwrap().unwrap();
            let problem = stable.run_with(&NO_PATIENCE).unwrap_err();
            assert!(problem.contains("can't be found"), "{problem}");

            drop(lock);
            assert_eq!(stable.run(), Ok(()));
            assert!(stable.console().exists());
        }

        #[test]
        fn whoever_starts_the_app_writes_down_where() {
            let app = Installed::new("writes", Some("cat logs/running-from-*"));
            assert_eq!(app.run(), Ok(()));
            let console = std::fs::read_to_string(app.console()).unwrap();
            assert_eq!(Path::new(&console), app.0);
        }

        #[test]
        fn a_missing_release_script_is_named() {
            let app = Installed::new("missing", None);
            let problem = app.run().unwrap_err();
            assert!(problem.contains("bin/my_notes is missing"), "{problem}");
        }

        #[test]
        fn a_long_console_log_is_moved_aside_once() {
            let app = Installed::new("rotates", Some("echo new"));
            let limit = usize::try_from(LOG_LIMIT).unwrap();
            std::fs::create_dir_all(app.0.join("logs")).unwrap();

            std::fs::write(app.console(), vec![b'x'; limit]).unwrap();
            app.run().unwrap();
            assert!(!app.0.join("logs/console.1.log").exists());

            app.run().unwrap();
            assert_eq!(std::fs::read(app.console()).unwrap(), b"new\n");
            let moved = std::fs::metadata(app.0.join("logs/console.1.log")).unwrap();
            assert_eq!(moved.len(), LOG_LIMIT + 4);
        }
    }
}
