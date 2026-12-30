//! What `windows.rs` does, as far as the tests need it on the system hob is developed on. The
//! launcher is only ever shipped for Windows.

use std::fs::File;
use std::io;
use std::path::Path;
use std::process::Command;

pub fn script(otp_app: &str) -> String {
    otp_app.to_string()
}

pub struct Lock;

pub fn lock(_name: &str) -> io::Result<Option<Lock>> {
    Ok(Some(Lock))
}

pub fn bring_forward(_folder: &Path) -> bool {
    false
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
