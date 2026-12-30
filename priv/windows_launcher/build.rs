//! The icon and version strings Windows shows for the launcher, from the variables
//! `HobDev.Release.Windows.build_launcher/3` sets. Without them the launcher has neither.

use winresource::{VersionInfo, WindowsResource};

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    for name in ["ICON", "NAME", "PUBLISHER", "VERSION"] {
        println!("cargo:rerun-if-env-changed=HOB_LAUNCHER_{name}");
    }

    // Asked at run time and not with #[cfg], so that `cargo check` on another system compiles
    // the rest of this file too. Only Windows has the resource compiler.
    if !cfg!(windows) {
        return;
    }
    let Ok(icon) = std::env::var("HOB_LAUNCHER_ICON") else {
        return;
    };
    let (name, publisher, version) = (setting("NAME"), setting("PUBLISHER"), setting("VERSION"));

    let mut resource = WindowsResource::new();
    resource
        .set_icon(&icon)
        .set("ProductName", &name)
        .set("FileDescription", &name)
        .set("CompanyName", &publisher)
        .set("FileVersion", &version)
        .set("ProductVersion", &version)
        .set_version_info(VersionInfo::FILEVERSION, packed(&version))
        .set_version_info(VersionInfo::PRODUCTVERSION, packed(&version));
    println!("cargo:rerun-if-changed={icon}");
    resource.compile().expect("the icon and version resource");
}

fn setting(name: &str) -> String {
    let name = format!("HOB_LAUNCHER_{name}");
    std::env::var(&name).unwrap_or_else(|_| panic!("{name} is not set"))
}

/// "1.2.3.0" as the four 16-bit numbers of a Windows version.
fn packed(version: &str) -> u64 {
    version.split('.').fold(0, |packed, part| {
        packed << 16 | u64::from(part.parse::<u16>().expect("a version like 1.2.3.0"))
    })
}
