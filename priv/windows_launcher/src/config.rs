//! `launcher.cfg`, beside the launcher: `HobDev.Release.Windows.Files.launcher_config/1` writes it.

use std::path::{Path, PathBuf};

pub const FILE_NAME: &str = "launcher.cfg";

#[derive(Debug, PartialEq, Eq)]
pub struct Config {
    /// What people call the app; the title of an error message.
    pub name: String,
    /// The release's name: `bin\<otp_app>.bat` starts it.
    pub otp_app: String,
    /// What tells this app from every other one, for the one-instance lock.
    pub identifier: String,
}

impl Config {
    pub fn read(folder: &Path) -> Result<Self, String> {
        let path = folder.join(FILE_NAME);
        std::fs::read_to_string(&path)
            .map_err(|error| error.to_string())
            .and_then(|text| Self::parse(&text))
            .map_err(|problem| {
                format!(
                    "The settings in {} can't be used: {problem}.\n\nInstall the app again.",
                    path.display()
                )
            })
    }

    fn parse(text: &str) -> Result<Self, String> {
        let (mut name, mut otp_app, mut identifier) = (None, None, None);

        for line in text.lines().filter(|line| !line.is_empty()) {
            let (key, value) = line
                .split_once('=')
                .ok_or_else(|| format!("\"{line}\" is not key=value"))?;
            let setting = match key {
                "name" => &mut name,
                "otp_app" => &mut otp_app,
                "identifier" => &mut identifier,
                _ => return Err(format!("\"{key}\" is not a setting")),
            };
            if setting.replace(value.to_string()).is_some() {
                return Err(format!("{key} is there twice"));
            }
        }

        let config = Self {
            name: name.ok_or("name is missing")?,
            otp_app: otp_app.ok_or("otp_app is missing")?,
            identifier: identifier.ok_or("identifier is missing")?,
        };
        // These two become a file name and the name of a lock, where a backslash means something.
        if !made_of(&config.otp_app, "_") {
            return Err(format!("otp_app is \"{}\"", config.otp_app));
        }
        if !made_of(&config.identifier, "._-") {
            return Err(format!("identifier is \"{}\"", config.identifier));
        }
        Ok(config)
    }

    /// `:filename.basedir(:user_log, otp_app)`, so that everything the app keeps is in one folder.
    pub fn logs(&self) -> PathBuf {
        std::env::var_os("LOCALAPPDATA")
            .map_or_else(std::env::temp_dir, PathBuf::from)
            .join(&self.otp_app)
            .join("Logs")
    }
}

fn made_of(value: &str, punctuation: &str) -> bool {
    !value.is_empty()
        && value
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || punctuation.contains(c))
}

#[cfg(test)]
mod tests {
    use super::*;

    const GOOD: &str = "name=Bob's \u{201c}Café\u{201d} = 100% & more \r\notp_app=my_notes\r\nidentifier=com.example.my-notes\r\n";

    #[test]
    fn a_value_is_taken_as_it_is() {
        let config = Config::parse(GOOD).unwrap();
        assert_eq!(config.name, "Bob's \u{201c}Café\u{201d} = 100% & more ");
        assert_eq!(config.otp_app, "my_notes");
        assert_eq!(config.identifier, "com.example.my-notes");
    }

    #[test]
    fn a_malformed_file_is_refused_with_what_is_wrong() {
        for (text, problem) in [
            ("", "name is missing"),
            ("name=A\nidentifier=a.b\n", "otp_app is missing"),
            ("name=A\notp_app=a\n", "identifier is missing"),
            ("name=A\nname=B\n", "name is there twice"),
            ("just words\n", "\"just words\" is not key=value"),
            ("args=start\n", "\"args\" is not a setting"),
            (
                "name=A\notp_app=..\\evil\nidentifier=a.b\n",
                "otp_app is \"..\\evil\"",
            ),
            ("name=A\notp_app=\nidentifier=a.b\n", "otp_app is \"\""),
            (
                "name=A\notp_app=a\nidentifier=Global\\x\n",
                "identifier is \"Global\\x\"",
            ),
        ] {
            assert_eq!(Config::parse(text), Err(problem.to_string()), "{text:?}");
        }
    }

    #[test]
    fn no_truncated_file_is_accepted() {
        let last_value = GOOD.find("com.example").unwrap() + 1;
        for (end, _) in GOOD.char_indices().take_while(|(end, _)| *end < last_value) {
            assert!(Config::parse(&GOOD[..end]).is_err(), "{:?}", &GOOD[..end]);
        }
    }

    #[test]
    fn a_missing_or_unreadable_file_is_named() {
        let folder = std::env::temp_dir().join(format!("hob_config_{}", std::process::id()));
        std::fs::create_dir_all(&folder).unwrap();
        let path = folder.join(FILE_NAME);

        let missing = Config::read(&folder).unwrap_err();
        assert!(missing.contains(path.to_str().unwrap()), "{missing}");

        std::fs::write(&path, b"name=\xff\xfe").unwrap();
        let not_text = Config::read(&folder).unwrap_err();
        assert!(not_text.contains("UTF-8"), "{not_text}");

        std::fs::remove_dir_all(&folder).unwrap();
    }
}
