//! Updating DiffCode in place (#67): the package is the installer, which runs quietly once DiffCode has closed — for
//! the installation this copy belongs to, the user's own or everyone's — and opens DiffCode again.

use std::path::Path;
use std::sync::Arc;

use diffcode_ui::platform::{HttpDownload, UpdateInstall};
use windows::core::{w, HSTRING};
use windows::Win32::Foundation::ERROR_SUCCESS;
use windows::Win32::System::Registry::{RegGetValueW, HKEY, HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE, RRF_RT_REG_SZ};

/// The installer's record of DiffCode: its AppId (DiffCode.iss), with the "_is1" Inno Setup adds.
const UNINSTALL_KEY: &str = "Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\{B34CFEDD-3263-436E-AE18-FAFB2E68772B}_is1";

/// Saves a download to a file as it comes, through the system's proxy settings.
pub fn download() -> HttpDownload {
    Arc::new(|url: &str, path: &Path, progress: &dyn Fn(u64, Option<u64>)| {
        use std::io::Write;
        let mut file = std::io::BufWriter::new(std::fs::File::create(path).map_err(|e| e.to_string())?);
        let mut done = 0u64;
        super::web_stream(url, "Accept: application/octet-stream\r\n", &mut |piece, total| {
            file.write_all(piece).map_err(|e| e.to_string())?;
            done += piece.len() as u64;
            progress(done, total);
            Ok(())
        })?;
        file.flush().map_err(|e| e.to_string())
    })
}

/// How this copy installs an update: with the installer, run quietly for the installation it belongs to.
///
/// A copy unpacked from the zip belongs to no installation, and used to have no way to update itself at all — Download
/// only fetched the installer and the person had to go and run it. The setup installed where that copy stands does the
/// same job now, quietly and in place, and the copy is an installation from then on.
pub fn installer() -> Option<UpdateInstall> {
    let dir = std::env::current_exe().ok()?.parent()?.to_string_lossy().into_owned();
    let everyone = if installed_at(HKEY_CURRENT_USER, &dir) {
        false
    } else if installed_at(HKEY_LOCAL_MACHINE, &dir) {
        true
    } else {
        // Unpacked from the zip: the folder it runs from is where the setup puts it, so the update is in place and
        // the next ones come by themselves.
        let here = dir.clone();
        return Some(Arc::new(move |setup: &Path| {
            Ok(Some((setup.to_path_buf(), portable_arguments(&here, &setup.with_file_name("setup.log")))))
        }));
    };
    Some(Arc::new(move |setup: &Path| Ok(Some((setup.to_path_buf(), setup_arguments(everyone, &setup.with_file_name("setup.log")))))))
}

/// The installer's options for an update: no wizard, only its progress; the same installation as before (everyone's
/// asks to run as administrator); no restart of Windows; DiffCode opened again at the end (DiffCode.iss); a log
/// beside it.
fn setup_arguments(everyone: bool, log: &Path) -> Vec<String> {
    let mode = if everyone { "/ALLUSERS" } else { "/CURRENTUSER" };
    ["/SILENT", "/SP-", "/NORESTART", mode, "/RELAUNCH=1"].map(String::from).into_iter().chain([format!("/LOG={}", log.display())]).collect()
}

/// The same options for a copy that was never installed: everything the wizard would ask is already known, and the
/// folder to install into is the one this copy is in.
fn portable_arguments(dir: &str, log: &Path) -> Vec<String> {
    ["/SILENT", "/SP-", "/NORESTART", "/CURRENTUSER", "/RELAUNCH=1"].map(String::from).into_iter()
        .chain([format!("/DIR={dir}"), format!("/LOG={}", log.display())])
        .collect()
}

/// Whether the installer's record under `root` says DiffCode is installed in `dir`.
fn installed_at(root: HKEY, dir: &str) -> bool {
    let mut buf = vec![0u16; 2048];
    let mut size = (buf.len() * 2) as u32;
    let r = unsafe {
        RegGetValueW(root, &HSTRING::from(UNINSTALL_KEY), w!("InstallLocation"), RRF_RT_REG_SZ, None, Some(buf.as_mut_ptr() as *mut _), Some(&mut size))
    };
    if r != ERROR_SUCCESS {
        return false;
    }
    // The size counts bytes, with the closing NUL.
    let len = (size as usize / 2).min(buf.len());
    let location = String::from_utf16_lossy(&buf[..len]);
    same_folder(location.trim_end_matches('\0'), dir)
}

fn same_folder(a: &str, b: &str) -> bool {
    let plain = |s: &str| s.trim().replace('/', "\\").trim_end_matches('\\').to_lowercase();
    !plain(a).is_empty() && plain(a) == plain(b)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_installation_is_known_by_its_folder() {
        assert!(same_folder("C:\\Users\\Ann\\AppData\\Local\\Programs\\DiffCode\\", "c:\\users\\ann\\appdata\\local\\programs\\DiffCode"));
        assert!(!same_folder("C:\\Program Files\\DiffCode\\", "D:\\Tools\\DiffCode"));
        assert!(!same_folder("", ""));
    }

    #[test]
    fn the_installer_runs_quietly_for_the_same_installation_and_opens_diffcode_again() {
        let args = setup_arguments(true, Path::new("C:\\Temp\\setup.log"));
        assert!(args.contains(&"/SILENT".to_string()) && args.contains(&"/ALLUSERS".to_string()) && args.contains(&"/RELAUNCH=1".to_string()));
        assert!(!args.iter().any(|a| a == "/SUPPRESSMSGBOXES"), "the box asking to close other DiffCode windows must be seen");
        assert!(setup_arguments(false, Path::new("x")).contains(&"/CURRENTUSER".to_string()));
    }
}
