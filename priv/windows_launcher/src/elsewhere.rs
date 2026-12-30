//! What `windows.rs` does, as far as the tests need it on the system hob is developed on. The
//! launcher is only ever shipped for Windows.

use std::fs::File;
use std::io;
use std::path::{Path, PathBuf};
use std::process::Command;

pub fn script(otp_app: &str) -> String {
    otp_app.to_string()
}

/// A file that is there as long as this is.
pub struct Lock(PathBuf);

impl Drop for Lock {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.0);
    }
}

pub fn lock(name: &str) -> io::Result<Option<Lock>> {
    let path = std::env::temp_dir().join(name.replace('\\', "_"));
    match File::create_new(&path) {
        Ok(_) => Ok(Some(Lock(path))),
        Err(error) if error.kind() == io::ErrorKind::AlreadyExists => Ok(None),
        Err(error) => Err(error),
    }
}

/// An app has a window when there is a file called that in its folder.
pub fn bring_forward(folder: &Path) -> bool {
    folder.join("window").exists()
}

pub fn show_error(title: &str, message: &str) {
    eprintln!("{title}: {message}");
}

pub fn run(script: &Path, folder: &Path, console: Option<File>) -> io::Result<u32> {
    // Read by sh and not run itself: Linux refuses to run a file that is open for writing, and
    // one test's new process can still hold open the script another test just wrote.
    let mut command = Command::new("sh");
    command.arg(script).arg("start").current_dir(folder);
    if let Some(console) = console {
        command.stderr(console.try_clone()?).stdout(console);
    }
    let code = command.status()?.code().unwrap_or(1);
    Ok(u32::try_from(code).unwrap_or(1))
}
