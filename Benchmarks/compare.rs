//! Alternate two local JTerm builds on this Mac. Run from the checkout root.
use std::{
    env, fs,
    io::{self, Write},
    path::Path,
    process::{Command, Stdio},
    thread,
    time::{Duration, Instant},
};

type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;

fn capture(command: &mut Command) -> Result<String> {
    let result = command.stderr(Stdio::inherit()).output()?;
    if !result.status.success() {
        return Err(format!("{command:?} exited with {}", result.status).into());
    }
    Ok(String::from_utf8(result.stdout)?)
}

fn ms(text: &str) -> Result<f64> {
    let n = text.parse::<f64>()?;
    if n.is_finite() && n >= 0.0 {
        Ok(n)
    } else {
        Err(format!("invalid timing {text}").into())
    }
}

fn rounded(n: f64, digits: usize) -> String {
    // Keep the same decimal precision and no redundant zeroes in the CSV.
    let s = format!("{n:.digits$}");
    let s = s.trim_end_matches('0');
    if s.ends_with('.') {
        format!("{s}0")
    } else {
        s.to_owned()
    }
}

fn measurements(values: &mut [f64]) -> Result<[String; 2]> {
    let Some((first, repeats)) = values.split_first_mut().filter(|(_, r)| r.len() == 10) else {
        return Err("expected one first measurement and ten repeats".into());
    };
    repeats.sort_unstable_by(f64::total_cmp);
    Ok([
        format!("{first:?}"),
        rounded((repeats[4] + repeats[5]) / 2.0, 7),
    ])
}

fn scrollback(text: &str) -> Result<Vec<String>> {
    let mut lines = text.lines();
    if lines.next() != Some("run,find_ms,history_ms") {
        return Err("invalid scrollback header".into());
    }
    let mut find = Vec::with_capacity(11);
    let mut history = Vec::with_capacity(11);
    for (run, line) in lines.enumerate() {
        let mut fields = line.split(',');
        let (Some(index), Some(f), Some(h), None) =
            (fields.next(), fields.next(), fields.next(), fields.next())
        else {
            return Err("invalid scrollback row".into());
        };
        if index.parse::<usize>()? != run {
            return Err("out-of-order scrollback runs".into());
        }
        find.push(ms(f)?);
        history.push(ms(h)?);
    }
    Ok([measurements(&mut find)?, measurements(&mut history)?].concat())
}

fn engine(build: &Path, modes: &[(&str, &str)]) -> Result<Vec<String>> {
    let parser = capture(&mut Command::new(build.join("parser")))?;
    let total = parser
        .lines()
        .last()
        .and_then(|s| s.strip_prefix("24.5 MiB parser total "))
        .and_then(|s| s.strip_suffix(" ms"))
        .ok_or("missing parser total")?;
    let mut row = vec![format!("{:?}", ms(total)?)];
    let scroll = build.join("scrollback");
    row.extend(scrollback(&capture(&mut Command::new(&scroll))?)?);
    for &(mode, _) in modes {
        let output = capture(Command::new(&scroll).arg(mode))?;
        let mut times = output.lines().map(ms);
        if matches!(
            mode,
            "--color"
                | "--search"
                | "--build"
                | "--marker"
                | "--symbols"
                | "--changes"
                | "--status"
                | "--progress"
                | "--paths"
                | "--files"
        ) {
            row.push(format!("{:?}", ms(output.trim())?));
            continue;
        }
        if matches!(mode, "--rgb" | "--styled" | "--wide" | "--ultrawide") {
            row.push(format!("{:?}", times.next().ok_or("missing feed time")??));
        }
        row.extend(measurements(&mut times.collect::<Result<Vec<_>>>()?)?);
    }
    Ok(row)
}

const PTY_HEADER: &str = "cols,rows,stage,run,bytes,elapsed_ms,cpu_total_ms,footprint_bytes,rss_bytes,lifetime_peak_bytes";

fn report(csv: &str) -> Result<String> {
    let mut lines = csv.lines();
    if lines.next() != Some(PTY_HEADER) {
        return Err("invalid throughput header".into());
    }
    // Throughput.c writes a fixed schema with no quoted fields.
    let mut next = |stage: &str, run: usize, bytes: usize| -> Result<_> {
        let line = lines.next().ok_or("truncated throughput report")?;
        let mut r = line.split(',');
        if r.next() != Some("104")
            || r.next() != Some("29")
            || r.next() != Some(stage)
            || r.next().and_then(|s| s.parse().ok()) != Some(run)
            || r.next().and_then(|s| s.parse().ok()) != Some(bytes)
        {
            return Err(
                format!("expected a 104×29 {stage} sample, run {run}, {bytes} bytes").into(),
            );
        }
        let time = r.next().ok_or("missing duration")?;
        let cpu = r.next().ok_or("missing CPU field")?;
        let peak = r.nth(2).ok_or("missing footprint field")?;
        if r.next().is_some() {
            return Err("extra throughput fields".into());
        }
        Ok((time, ms(time)?, cpu, peak))
    };
    next("idle", 0, 0)?;
    next("idle", 1, 0)?;
    let (median, ..) = next("median", 0, 0)?;
    let (p95, _, start, _) = next("p95", 0, 0)?;
    let mut total = 0.0;
    for (stage, blocks) in [("ascii", 128), ("color", 64), ("utf8", 32)] {
        next(stage, 0, blocks * 16384)?; // Exclude each warm-up.
        for run in 1..=7 {
            total += next(stage, run, blocks * 16384)?.1;
        }
    }
    let (_, _, end, peak) = next("end", 0, 0)?;
    if lines.next().is_some() {
        return Err("unexpected rows after end".into());
    }
    let cpu = if start.is_empty() || end.is_empty() {
        String::new()
    } else {
        rounded(ms(end)? - ms(start)?, 4)
    };
    if cpu.is_empty() || peak.is_empty() {
        eprintln!("Missing terminal process statistics, leaving unavailable fields blank");
    }
    if !peak.is_empty() {
        peak.parse::<u64>()?;
    }
    Ok(format!("{},{median},{p95},{cpu},{peak}", rounded(total, 4)))
}

fn session(build: &Path, home: &Path) -> Result<String> {
    let app = home.join("JTerm.app");
    capture(
        Command::new("/bin/cp")
            .arg("-RL")
            .arg(build.join("JTerm.app").canonicalize()?)
            .arg(&app),
    )?;
    capture(
        Command::new("/usr/bin/plutil")
            .args([
                "-replace",
                "CFBundleIdentifier",
                "-string",
                "local.judemurphy.JTermTiming",
            ])
            .arg(app.join("Contents/Info.plist")),
    )?;
    capture(
        Command::new("/usr/bin/codesign")
            .args(["-f", "-s", "-"])
            .arg(&app),
    )?;
    fs::write(
        home.join(".zshrc"),
        "unset HISTFILE\n/bin/sleep 1\nexec \"$PROBE\" \"$ZDOTDIR\"\n",
    )?;
    let mut child = Command::new(app.join("Contents/MacOS/JTerm"))
        .args([
            "-SaveText",
            "NO",
            "-Restore",
            "YES",
            "-LastLayout",
            r#"({frame = "{{400, 300}, {1025, 674}}"; tabs = ({});})"#,
        ])
        .env("ZDOTDIR", home)
        .env("PROBE", Path::new(".build/throughput").canonicalize()?)
        .stdout(io::stderr())
        .spawn()?;
    let start = Instant::now();
    loop {
        if let Some(status) = child.try_wait()? {
            if !status.success() {
                return Err(format!("JTerm exited with {status}").into());
            }
            break;
        }
        if start.elapsed() >= Duration::from_secs(30) {
            child.kill()?;
            child.wait()?;
            return Err("JTerm timed out after 30 seconds".into());
        }
        thread::sleep(Duration::from_millis(25));
    }
    let mut reports = Vec::new();
    for entry in fs::read_dir(home)? {
        let path = entry?.path();
        if path.extension().is_some_and(|ext| ext == "csv") {
            reports.push(path);
        }
    }
    let [path] = reports.as_slice() else {
        return Err("expected one throughput report".into());
    };
    report(&fs::read_to_string(path)?)
}

fn terminal(build: &Path) -> Result<String> {
    let path = capture(Command::new("/usr/bin/mktemp").args(["-d", ".build/timing.XXXXXX"]))?;
    let home = Path::new(path.trim()).canonicalize()?;
    let result = session(build, &home);
    fs::remove_dir_all(home)?;
    result
}

fn main() -> Result<()> {
    let mut args = env::args_os().skip(1);
    let old = args
        .next()
        .ok_or("usage: compare BUILD [--color] [--workflows] [--styles] | compare BUILD --pty | compare BUILD --engine")?;
    let old = Path::new(&old);
    let flags = args.collect::<Vec<_>>();
    if flags == ["--pty"] {
        println!("{}", terminal(old)?);
        return Ok(());
    }
    let engine_only = flags == ["--engine"];
    let mut color = engine_only;
    let mut workflows = engine_only;
    let mut styles = engine_only;
    for flag in flags {
        match flag.to_str() {
            Some("--engine") if engine_only => (),
            Some("--color") => color = true,
            Some("--workflows") => workflows = true,
            Some("--styles") => styles = true,
            _ => return Err(format!("unknown flag {flag:?}").into()),
        }
    }
    let mut modes = Vec::new();
    if color {
        modes.push(("--color", "first_color_ms"));
    }
    if workflows {
        modes.push(("--search", "first_log_find_ms"));
        modes.push(("--selection", "first_selection_ms,repeat_selection_ms"));
    }
    if styles {
        modes.push(("--rgb", "rgb_feed_ms,rgb_first_ms,rgb_repeat_ms"));
        modes.push((
            "--styled",
            "styled_feed_ms,styled_first_ms,styled_repeat_ms",
        ));
        modes.push(("--wide", "wide_feed_ms,wide_first_ms,wide_repeat_ms"));
        modes.push((
            "--ultrawide",
            "ultrawide_feed_ms,ultrawide_first_ms,ultrawide_repeat_ms",
        ));
    }
    if engine_only {
        modes.push(("--build", "build_find_ms"));
        modes.push(("--emoji", "emoji_first_ms,emoji_repeat_ms"));
        modes.push(("--marker", "marker_find_ms"));
        modes.push(("--symbols", "symbols_find_ms"));
        modes.push(("--changes", "changes_find_ms"));
        modes.push(("--status", "status_find_ms"));
        modes.push(("--progress", "progress_find_ms"));
        modes.push(("--paths", "paths_find_ms"));
        modes.push(("--files", "files_find_ms"));
        modes.push(("--navigate", "navigate_first_ms,navigate_repeat_ms"));
        modes.push(("--viewport", "viewport_first_ms,viewport_repeat_ms"));
        modes.push(("--live", "live_first_ms,live_edit_ms"));
        modes.push(("--section", "section_first_ms,section_repeat_ms"));
        modes.push(("--decomposed", "decomposed_first_ms,decomposed_edit_ms"));
    }
    print!("pair,build,parser_ms,first_find_ms,repeat_find_ms,first_history_ms,repeat_history_ms");
    for (_, labels) in &modes {
        print!(",{labels}");
    }
    if !engine_only {
        print!(",pty_ms,cursor_ms,p95_ms,burst_cpu_ms,peak_bytes");
    }
    println!();
    let mut builds = [("previous", old), ("universal", Path::new(".build"))];
    for pair in 1..=4 {
        for (label, build) in builds {
            let mut row = engine(build, &modes)?;
            if !engine_only {
                row.push(terminal(build)?);
            }
            println!("{pair},{label},{}", row.join(","));
            io::stdout().flush()?;
        }
        builds.reverse();
    }
    Ok(())
}

#[test]
fn scrollback_excludes_the_first_run() {
    let mut text = String::from("run,find_ms,history_ms\n0,33,44\n");
    for i in 1..=10 {
        text.push_str(&format!("{i},{},{:.4}\n", 11 - i, i as f64 / 10000.));
    }
    let good = text;
    assert!(scrollback(&good.replace("1,10,0.0001\n", "")).is_err());
    assert_eq!(
        scrollback(&good).unwrap(),
        ["33.0", "5.5", "44.0", "0.00055"]
    );
    assert!(scrollback(&good.replace("4,7,", "5,7,")).is_err());
    // Keep sub-microsecond polls distinguishable after averaging the middle two runs.
    let mut polls = [
        0.25, 0.000020, 0.000021, 0.000020, 0.000021, 0.000020, 0.000021, 0.000020, 0.000021,
        0.000020, 0.000021,
    ];
    assert_eq!(measurements(&mut polls).unwrap()[1], "0.0000205");
}

#[test]
fn pty_checks_payload_and_excludes_warmups() {
    let mut csv = format!(
        "{PTY_HEADER}\n104,29,idle,0,0,0,,,,\n104,29,idle,1,0,1000,,,,\n104,29,median,0,0,0.012,,,,\n104,29,p95,0,0,0.018,2.5,,,\n"
    );
    for (stage, bytes) in [("ascii", 2097152), ("color", 1048576), ("utf8", 524288)] {
        for i in 0..8 {
            let duration = if i == 0 { 50 } else { 1 };
            csv.push_str(&format!("104,29,{stage},{i},{bytes},{duration},,,,\n"));
        }
    }
    assert!(report(&csv).is_err());
    csv.push_str("104,29,end,0,0,2000,10.5,,,987\n");
    assert_eq!(report(&csv).unwrap(), "21.0,0.012,0.018,8.0,987");
    assert_eq!(
        report(&csv.replace("10.5,,,987", ",,,")).unwrap(),
        "21.0,0.012,0.018,,"
    );
    assert!(report(&csv.replacen("104,29", "100,29", 1)).is_err());
    assert!(report(&csv.replace("524288", "0")).is_err());
}
