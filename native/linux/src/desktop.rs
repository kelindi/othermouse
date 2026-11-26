// freedesktop .desktop entries: app identity for windows and `launch_app`.
use std::collections::HashMap;
use std::path::{Path, PathBuf};

#[derive(Clone, Debug, Default)]
pub struct Entry {
    /// Desktop file id: file name without `.desktop` (e.g. `org.gnome.gedit`).
    pub id: String,
    pub name: String,
    pub exec: String,
    pub wm_class: Option<String>,
    pub hidden: bool,
}

pub fn parse(id: &str, text: &str) -> Option<Entry> {
    let mut in_main = false;
    let mut kv: HashMap<&str, &str> = HashMap::new();
    for line in text.lines() {
        let line = line.trim();
        if line.starts_with('[') {
            in_main = line == "[Desktop Entry]";
            continue;
        }
        if !in_main || line.starts_with('#') {
            continue;
        }
        if let Some((k, v)) = line.split_once('=') {
            kv.entry(k.trim()).or_insert(v.trim());
        }
    }
    if kv.get("Type").copied().unwrap_or("Application") != "Application" {
        return None;
    }
    Some(Entry {
        id: id.to_string(),
        name: kv.get("Name")?.to_string(),
        exec: kv.get("Exec").copied().unwrap_or("").to_string(),
        wm_class: kv.get("StartupWMClass").map(|s| s.to_string()),
        hidden: kv.get("NoDisplay") == Some(&"true") || kv.get("Hidden") == Some(&"true"),
    })
}

/// `Exec` → argv with field codes removed (desktop entry spec "The Exec key").
pub fn exec_argv(exec: &str) -> Vec<String> {
    let mut args = Vec::new();
    let mut cur = String::new();
    let mut quoted = false;
    let mut has = false;
    let mut chars = exec.chars().peekable();
    while let Some(c) = chars.next() {
        match c {
            '"' => { quoted = !quoted; has = true; }
            '\\' if quoted => { if let Some(n) = chars.next() { cur.push(n); } }
            ' ' | '\t' if !quoted => {
                if has { args.push(std::mem::take(&mut cur)); has = false; }
            }
            '%' => match chars.next() {
                Some('%') => { cur.push('%'); has = true; }
                _ => {} // %f %u %F %U %i %c %k … drop the code
            },
            c => { cur.push(c); has = true; }
        }
    }
    if has {
        args.push(cur);
    }
    args.retain(|a| !a.is_empty());
    args
}

fn data_dirs() -> Vec<PathBuf> {
    let home = std::env::var("HOME").unwrap_or_default();
    let mut dirs = vec![std::env::var("XDG_DATA_HOME").map(PathBuf::from).unwrap_or_else(|_| Path::new(&home).join(".local/share"))];
    let sys = std::env::var("XDG_DATA_DIRS").unwrap_or_else(|_| "/usr/local/share:/usr/share".into());
    dirs.extend(sys.split(':').filter(|s| !s.is_empty()).map(PathBuf::from));
    dirs
}

/// All entries, earlier data dirs winning (spec precedence). Sub-directories form `-`-joined ids.
pub fn entries() -> Vec<Entry> {
    let mut seen = HashMap::new();
    for dir in data_dirs() {
        walk(&dir.join("applications"), "", &mut seen);
    }
    let mut v: Vec<Entry> = seen.into_values().collect();
    v.sort_by(|a, b| a.id.cmp(&b.id));
    v
}

fn walk(dir: &Path, prefix: &str, seen: &mut HashMap<String, Entry>) {
    let Ok(rd) = std::fs::read_dir(dir) else { return };
    for e in rd.flatten() {
        let p = e.path();
        let fname = e.file_name().to_string_lossy().to_string();
        if p.is_dir() {
            walk(&p, &format!("{prefix}{fname}-"), seen);
        } else if let Some(stem) = fname.strip_suffix(".desktop") {
            let id = format!("{prefix}{stem}");
            if seen.contains_key(&id) {
                continue;
            }
            if let Some(entry) = std::fs::read_to_string(&p).ok().and_then(|t| parse(&id, &t)) {
                seen.insert(id, entry);
            }
        }
    }
}

fn exec_base(e: &Entry) -> String {
    exec_argv(&e.exec)
        .into_iter()
        .find(|a| a != "env" && !a.contains('='))
        .map(|a| a.rsplit('/').next().unwrap_or("").to_string())
        .unwrap_or_default()
}

/// The entry a user string names: id, last id component, Name, or Exec basename (case-insensitive), visible first.
pub fn find<'a>(entries: &'a [Entry], q: &str) -> Option<&'a Entry> {
    let q = q.trim().trim_end_matches(".desktop").to_lowercase();
    let tests: [&dyn Fn(&Entry) -> bool; 4] = [
        &|e| e.id.to_lowercase() == q,
        &|e| e.id.rsplit('.').next().unwrap_or("").to_lowercase() == q,
        &|e| e.name.to_lowercase() == q,
        &|e| exec_base(e).to_lowercase() == q,
    ];
    for t in tests {
        let mut hits = entries.iter().filter(|e| t(e)).collect::<Vec<_>>();
        hits.sort_by_key(|e| e.hidden);
        if let Some(e) = hits.first() {
            return Some(e);
        }
    }
    None
}

/// The entry for a window: StartupWMClass, then id / Exec basename vs WM_CLASS instance or class, then the process name.
pub fn for_window<'a>(entries: &'a [Entry], instance: &str, class: &str, comm: &str) -> Option<&'a Entry> {
    let keys: Vec<String> = [instance, class].iter().filter(|s| !s.is_empty()).map(|s| s.to_lowercase()).collect();
    entries
        .iter()
        .find(|e| e.wm_class.as_ref().is_some_and(|w| keys.contains(&w.to_lowercase())))
        .or_else(|| keys.iter().find_map(|k| find(entries, k)))
        .or_else(|| if comm.is_empty() { None } else { find(entries, comm) })
}

#[cfg(test)]
mod tests {
    use super::*;

    const GEDIT: &str = "[Desktop Entry]\nName=Text Editor\nName[de]=Texteditor\nExec=gedit %U\nType=Application\nStartupWMClass=Gedit\n[Desktop Action new-window]\nName=New Window\nExec=gedit --new-window\n";

    #[test]
    fn parses_and_finds() {
        let e = parse("org.gnome.gedit", GEDIT).unwrap();
        assert_eq!((e.name.as_str(), e.exec.as_str(), e.wm_class.as_deref()), ("Text Editor", "gedit %U", Some("Gedit")));
        let all = vec![e, parse("other", "[Desktop Entry]\nName=Other\nExec=/usr/bin/other\n").unwrap()];
        for q in ["org.gnome.gedit", "gedit", "text editor", "org.gnome.gedit.desktop"] {
            assert_eq!(find(&all, q).unwrap().id, "org.gnome.gedit", "{q}");
        }
        assert_eq!(find(&all, "other").unwrap().id, "other");
        assert!(find(&all, "nope").is_none());
        assert_eq!(for_window(&all, "gedit", "Gedit", "gedit").unwrap().id, "org.gnome.gedit");
        assert!(parse("x", "[Desktop Entry]\nType=Link\nName=x\n").is_none());
    }

    #[test]
    fn exec_field_codes() {
        assert_eq!(exec_argv("gedit %U"), vec!["gedit"]);
        assert_eq!(exec_argv(r#"env FOO=1 "/opt/My App/app" --x=%% %f"#), vec!["env", "FOO=1", "/opt/My App/app", "--x=%"]);
    }
}
