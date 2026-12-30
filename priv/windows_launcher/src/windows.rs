//! The Windows side of the launcher: the one-instance lock, bringing a window forward, the error
//! message box, and starting the release without a console window.
//!
//! In an MSIX package the whole process tree has to stay inside the package. A packaged app's
//! child processes leave it by default, and `cmd.exe` (from System32) did: outside the package
//! it may not run programs from the package's folder ("Access is denied"). So a packaged
//! launcher starts `cmd.exe` inside the package, and with it everything the release starts.

use std::ffi::{c_void, OsStr, OsString};
use std::fs::File;
use std::io;
use std::mem::size_of;
use std::os::windows::ffi::{OsStrExt, OsStringExt};
use std::os::windows::io::AsRawHandle;
use std::path::{Path, PathBuf};
use std::ptr::{null, null_mut};

type Handle = *mut c_void;

const CREATE_NO_WINDOW: u32 = 0x0800_0000;
const EXTENDED_STARTUPINFO_PRESENT: u32 = 0x0008_0000;
const STARTF_USESTDHANDLES: u32 = 0x0000_0100;
const HANDLE_FLAG_INHERIT: u32 = 0x0000_0001;
const APPMODEL_ERROR_NO_PACKAGE: i32 = 15700;
const PROC_THREAD_ATTRIBUTE_DESKTOP_APP_POLICY: usize = 0x0002_0012;
/// PROCESS_CREATION_DESKTOP_APP_BREAKAWAY_OVERRIDE (cmd.exe itself runs in the package) and
/// PROCESS_CREATION_DESKTOP_APP_BREAKAWAY_DISABLE_PROCESS_TREE (so does all it starts).
const IN_PACKAGE: u32 = 0x04 | 0x02;

const ERROR_ALREADY_EXISTS: i32 = 183;
const INFINITE: u32 = 0xFFFF_FFFF;
const WAIT_OBJECT_0: u32 = 0;
const PROCESS_QUERY_LIMITED_INFORMATION: u32 = 0x1000;
const GW_OWNER: u32 = 4;
const SW_RESTORE: i32 = 9;
const MB_ICONERROR: u32 = 0x0000_0010;
const MB_SETFOREGROUND: u32 = 0x0001_0000;
/// The longest path Windows has, in UTF-16 units.
const LONGEST_PATH: usize = 32_768;

#[repr(C)]
struct StartupInfo {
    cb: u32,
    reserved: *mut u16,
    desktop: *mut u16,
    title: *mut u16,
    x: u32,
    y: u32,
    x_size: u32,
    y_size: u32,
    x_chars: u32,
    y_chars: u32,
    fill_attribute: u32,
    flags: u32,
    show_window: u16,
    reserved2_size: u16,
    reserved2: *mut u8,
    stdin: Handle,
    stdout: Handle,
    stderr: Handle,
}

#[repr(C)]
struct StartupInfoEx {
    info: StartupInfo,
    attributes: *mut c_void,
}

#[repr(C)]
struct ProcessInformation {
    process: Handle,
    thread: Handle,
    process_id: u32,
    thread_id: u32,
}

/// The sizes the 64-bit Windows headers give them.
#[cfg(target_pointer_width = "64")]
const _: () = assert!(
    size_of::<StartupInfo>() == 104
        && size_of::<StartupInfoEx>() == 112
        && size_of::<ProcessInformation>() == 24
);

#[link(name = "kernel32")]
extern "system" {
    fn CreateProcessW(
        application: *const u16,
        command_line: *mut u16,
        process_attributes: *const c_void,
        thread_attributes: *const c_void,
        inherit_handles: i32,
        flags: u32,
        environment: *const c_void,
        directory: *const u16,
        startup: *const StartupInfo,
        information: *mut ProcessInformation,
    ) -> i32;
    fn InitializeProcThreadAttributeList(
        list: *mut c_void,
        count: u32,
        flags: u32,
        size: *mut usize,
    ) -> i32;
    fn UpdateProcThreadAttribute(
        list: *mut c_void,
        flags: u32,
        attribute: usize,
        value: *const c_void,
        size: usize,
        previous: *mut c_void,
        returned: *mut usize,
    ) -> i32;
    fn DeleteProcThreadAttributeList(list: *mut c_void);
    fn SetHandleInformation(handle: Handle, mask: u32, flags: u32) -> i32;
    fn CloseHandle(handle: Handle) -> i32;
    fn GetCurrentPackageFullName(length: *mut u32, name: *mut u16) -> i32;
    fn GetSystemDirectoryW(buffer: *mut u16, size: u32) -> u32;
    fn CreateMutexW(attributes: *const c_void, initial_owner: i32, name: *const u16) -> Handle;
    fn WaitForSingleObject(handle: Handle, milliseconds: u32) -> u32;
    fn GetExitCodeProcess(process: Handle, exit_code: *mut u32) -> i32;
    fn OpenProcess(access: u32, inherit_handle: i32, process_id: u32) -> Handle;
    fn QueryFullProcessImageNameW(
        process: Handle,
        flags: u32,
        name: *mut u16,
        size: *mut u32,
    ) -> i32;
}

#[link(name = "user32")]
extern "system" {
    fn MessageBoxW(owner: Handle, text: *const u16, caption: *const u16, flags: u32) -> i32;
    fn EnumWindows(callback: extern "system" fn(Handle, isize) -> i32, context: isize) -> i32;
    fn GetWindowThreadProcessId(window: Handle, process_id: *mut u32) -> u32;
    fn IsWindowVisible(window: Handle) -> i32;
    fn IsIconic(window: Handle) -> i32;
    fn ShowWindow(window: Handle, command: i32) -> i32;
    fn SetForegroundWindow(window: Handle) -> i32;
    fn GetWindow(window: Handle, command: u32) -> Handle;
}

/// A handle this process owns, closed on drop.
pub struct Owned(Handle);

impl Drop for Owned {
    fn drop(&mut self) {
        // SAFETY: a Windows call returned this handle to us, and nothing else closes it.
        unsafe { CloseHandle(self.0) };
    }
}

pub fn script(otp_app: &str) -> String {
    format!("{otp_app}.bat")
}

/// The lock called `name`, or `None` while another process has it. It is a mutex nobody waits
/// on: that it exists is the lock, and Windows removes it with the last handle, also when the
/// process that made it is killed.
pub fn lock(name: &str) -> io::Result<Option<Owned>> {
    let name = wide(OsStr::new(name));
    // SAFETY: `name` is a live, NUL-terminated buffer; no attributes means the defaults, among
    // them that child processes don't inherit the handle.
    let handle = unsafe { CreateMutexW(null(), 0, name.as_ptr()) };
    // Read first: every later call may change it.
    let error = io::Error::last_os_error();
    if handle.is_null() {
        return Err(error);
    }
    let lock = Owned(handle);
    Ok((error.raw_os_error() != Some(ERROR_ALREADY_EXISTS)).then_some(lock))
}

/// Brings the window of the app in `folder` forward; `false` when it has none.
///
/// Windows lets a program do that when the one in front started it, as Explorer does. Started from
/// a script it may only flash the taskbar button, which is no reason to report a missing window.
pub fn bring_forward(folder: &Path) -> bool {
    // Both sides are resolved, so that a short name or a junction doesn't hide the match.
    let Ok(folder) = folder.canonicalize() else {
        return false;
    };
    let mut search = Search {
        folder,
        window: null_mut(),
    };
    // SAFETY: EnumWindows calls `look_at` only before it returns, while `search` is alive and
    // nothing else uses it. `window` came from Windows; the window calls accept a handle whose
    // window has gone in the meantime.
    unsafe {
        EnumWindows(look_at, (&raw mut search) as isize);
        if search.window.is_null() {
            return false;
        }
        if IsIconic(search.window) != 0 {
            ShowWindow(search.window, SW_RESTORE);
        }
        SetForegroundWindow(search.window);
    }
    true
}

struct Search {
    folder: PathBuf,
    window: Handle,
}

/// Stops the enumeration (0) at the first visible window without an owner: a dialog has one.
extern "system" fn look_at(window: Handle, search: isize) -> i32 {
    // SAFETY: `bring_forward` passes its own `Search`, which outlives the enumeration.
    let search = unsafe { &mut *(search as *mut Search) };
    let mut process_id = 0;
    // SAFETY: `window` is the one being enumerated, and `process_id` is ours to write to.
    let candidate = unsafe {
        GetWindowThreadProcessId(window, &mut process_id);
        IsWindowVisible(window) != 0 && GetWindow(window, GW_OWNER).is_null()
    };
    // The app's programs are in folders of the release. The one in `folder` itself is a launcher,
    // whose window is an error message.
    let of_app = |path: PathBuf| {
        path.starts_with(&search.folder) && path.parent() != Some(search.folder.as_path())
    };
    if candidate && program_of(process_id).is_some_and(of_app) {
        search.window = window;
        return 0;
    }
    1
}

/// `None` for a process this user may not ask about, which isn't this app then.
fn program_of(process_id: u32) -> Option<PathBuf> {
    // SAFETY: no pointers are involved, and a failure is a null handle.
    let handle = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, process_id) };
    if handle.is_null() {
        return None;
    }
    let process = Owned(handle);
    let mut path = vec![0u16; LONGEST_PATH];
    let mut length = LONGEST_PATH as u32;
    // SAFETY: `length` is the size of `path` going in, and what was written coming out.
    let ok = unsafe { QueryFullProcessImageNameW(process.0, 0, path.as_mut_ptr(), &mut length) };
    if ok == 0 {
        return None;
    }
    PathBuf::from(OsString::from_wide(&path[..length as usize]))
        .canonicalize()
        .ok()
}

pub fn show_error(title: &str, message: &str) {
    let (title, message) = (wide(OsStr::new(title)), wide(OsStr::new(message)));
    // SAFETY: both strings are live, NUL-terminated buffers.
    unsafe {
        MessageBoxW(
            null_mut(),
            message.as_ptr(),
            title.as_ptr(),
            MB_ICONERROR | MB_SETFOREGROUND,
        );
    }
}

fn packaged() -> bool {
    let mut length = 0;
    // SAFETY: a zero length with no buffer only asks whether there is a package.
    unsafe { GetCurrentPackageFullName(&mut length, null_mut()) != APPMODEL_ERROR_NO_PACKAGE }
}

fn cmd_exe() -> io::Result<PathBuf> {
    let mut buffer = [0u16; 260];
    // SAFETY: the buffer and its length match.
    let length = unsafe { GetSystemDirectoryW(buffer.as_mut_ptr(), buffer.len() as u32) } as usize;
    if length == 0 || length >= buffer.len() {
        return Err(io::Error::last_os_error());
    }
    Ok(PathBuf::from(OsString::from_wide(&buffer[..length])).join("cmd.exe"))
}

fn wide(s: &OsStr) -> Vec<u16> {
    s.encode_wide().chain(Some(0)).collect()
}

/// The attribute list that keeps the new process tree in the package; freed on drop.
struct InPackage {
    list: Vec<usize>,
    policy: Box<u32>,
}

impl InPackage {
    fn new() -> io::Result<Self> {
        let mut size = 0;
        // SAFETY: with no list this only reports the size a one-attribute list needs.
        unsafe { InitializeProcThreadAttributeList(null_mut(), 1, 0, &mut size) };
        let mut list = vec![0usize; size.div_ceil(size_of::<usize>())];
        let policy = Box::new(IN_PACKAGE);
        // SAFETY: `list` is at least `size` bytes; `policy` outlives the list (both are
        // owned by the returned value, which deletes the list before freeing them).
        unsafe {
            if InitializeProcThreadAttributeList(list.as_mut_ptr().cast(), 1, 0, &mut size) == 0 {
                return Err(io::Error::last_os_error());
            }
            let mut attributes = InPackage { list, policy };
            if UpdateProcThreadAttribute(
                attributes.list.as_mut_ptr().cast(),
                0,
                PROC_THREAD_ATTRIBUTE_DESKTOP_APP_POLICY,
                (&*attributes.policy as *const u32).cast(),
                size_of::<u32>(),
                null_mut(),
                null_mut(),
            ) == 0
            {
                return Err(io::Error::last_os_error());
            }
            Ok(attributes)
        }
    }
}

impl Drop for InPackage {
    fn drop(&mut self) {
        // SAFETY: the list was initialised in `new`.
        unsafe { DeleteProcThreadAttributeList(self.list.as_mut_ptr().cast()) }
    }
}

/// Runs `<script> start` in `folder` with no console window, its output and errors going to
/// `console`, and returns its exit code.
pub fn run(script: &Path, folder: &Path, console: Option<File>) -> io::Result<u32> {
    let cmd = cmd_exe()?;
    // /s: cmd.exe drops only the outer quotes, leaving "<script>" start.
    let mut line = OsString::from("\"");
    line.push(&cmd);
    line.push("\" /d /s /c \"\"");
    line.push(script);
    line.push("\" start\"");
    let mut line = wide(&line);

    // SAFETY: an all-zero STARTUPINFOEXW is its documented empty value.
    let mut startup: StartupInfoEx = unsafe { std::mem::zeroed() };
    startup.info.cb = size_of::<StartupInfo>() as u32;
    let mut flags = CREATE_NO_WINDOW;

    if let Some(console) = &console {
        let handle = console.as_raw_handle();
        // SAFETY: `handle` is the open log file's, and the file outlives CreateProcessW.
        if unsafe { SetHandleInformation(handle, HANDLE_FLAG_INHERIT, HANDLE_FLAG_INHERIT) } == 0 {
            return Err(io::Error::last_os_error());
        }
        startup.info.flags = STARTF_USESTDHANDLES;
        startup.info.stdout = handle;
        startup.info.stderr = handle;
    }

    let attributes = packaged().then(InPackage::new).transpose()?;
    if let Some(attributes) = &attributes {
        startup.attributes = attributes.list.as_ptr() as *mut c_void;
        startup.info.cb = size_of::<StartupInfoEx>() as u32;
        flags |= EXTENDED_STARTUPINFO_PRESENT;
    }

    // SAFETY: plain numbers and handles, which CreateProcessW fills in.
    let mut information: ProcessInformation = unsafe { std::mem::zeroed() };
    let cmd = wide(cmd.as_os_str());
    let folder = wide(folder.as_os_str());
    // SAFETY: every pointer is to a live, NUL-terminated buffer or a filled-in struct; `line` is
    // writable as CreateProcessW requires; `startup` is passed whole, so that the attribute list
    // behind `info` may be read when the flags say it is there.
    let created = unsafe {
        CreateProcessW(
            cmd.as_ptr(),
            line.as_mut_ptr(),
            null(),
            null(),
            i32::from(console.is_some()),
            flags,
            null(),
            folder.as_ptr(),
            (&raw const startup).cast(),
            &mut information,
        )
    };
    if created == 0 {
        return Err(io::Error::last_os_error());
    }
    let process = Owned(information.process);
    drop(Owned(information.thread));

    let mut code = 0;
    // SAFETY: `process` is open, and `code` is ours to write to.
    let ok = unsafe {
        WaitForSingleObject(process.0, INFINITE) == WAIT_OBJECT_0
            && GetExitCodeProcess(process.0, &mut code) != 0
    };
    if ok {
        Ok(code)
    } else {
        Err(io::Error::last_os_error())
    }
}
