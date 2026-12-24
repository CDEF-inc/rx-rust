//! Generates a PAC from a device's sfrx file, the register description that
//! e2 studio installs for its debugger (not redistributed here). A PAC
//! crate's build.rs calls [`generate`], and its lib.rs includes
//! `OUT_DIR/pac.rs`.
//!
//! The file is taken from `<DEVICE>_SFRX` if set, else from e2 studio's
//! support files under `~/.eclipse/com.renesas.platform_*/DebugComp/RX/IoFiles`
//! (also looked for under `/mnt/c/Users/*` when building in WSL).
//!
//! sfrx lists modules (some with nested modules, such as CAN0/MB0) and their
//! registers by absolute address, with bit fields. Each top-level module
//! becomes an SVD peripheral based at its lowest register address rounded
//! down to a multiple of 4; nested modules' registers (already prefixed,
//! MB0_ID) go into their top-level module. Registers at the same address
//! (CAN's MCTLn_TX / MCTLn_RX) are marked as alternates of the first one.
//!
//! The rounding keeps svd2rust's `#[repr(C)]` register blocks at the
//! registers' addresses: from an unaligned base (the RX74N's SYSC at
//! 8701_9006h, the RX72M's MTU1 at 000C_1291h) a register's offset is not a
//! multiple of its size, and the alignment padding moves it and every
//! register after it.
//!
//! svd2rust prints the code on one line; [`split_lines`] breaks it into one
//! statement or item per line, so that a debugger stepping into an accessor
//! shows that line, not the whole PAC.

use std::collections::BTreeMap;
use std::env;
use std::fmt::Write as _;
use std::fs;
use std::path::PathBuf;

/// [`generate`] for the one of `devices` (such as `["RX72M", "RX72N"]`)
/// whose feature (`rx72m`, `rx72n`) is enabled; for a PAC that covers a
/// group of chips. Stops the build unless exactly one is.
pub fn generate_one_of(devices: &[&str]) {
    let on: Vec<&str> = devices
        .iter()
        .copied()
        .filter(|d| env::var_os(format!("CARGO_FEATURE_{d}")).is_some())
        .collect();
    match on[..] {
        [device] => generate(device),
        _ => panic!(
            "enable exactly one of the features {}",
            devices.iter().map(|d| d.to_lowercase()).collect::<Vec<_>>().join(", ")
        ),
    }
}

/// Generates `OUT_DIR/pac.rs` (and the SVD next to it) for `device`, such as
/// `RX72M`.
pub fn generate(device: &str) {
    let var = format!("{device}_SFRX");
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-env-changed={var}");
    let sfrx = find_sfrx(device, &var).unwrap_or_else(|| {
        panic!(
            "{device}.sfrx not found. Install Renesas e2 studio with RX support \
             (it puts the file in \
             ~/.eclipse/com.renesas.platform_*/DebugComp/RX/IoFiles) or set \
             {var} to its path."
        )
    });
    println!("cargo:rerun-if-changed={}", sfrx.display());

    let text = fs::read_to_string(&sfrx)
        .unwrap_or_else(|e| panic!("sfrx-pac: cannot read {}: {e}", sfrx.display()));
    let svd = sfrx_to_svd(device, text.trim_start_matches('\u{feff}'));
    let out = PathBuf::from(env::var_os("OUT_DIR").unwrap());
    fs::write(out.join(format!("{}.svd", device.to_lowercase())), &svd).unwrap();

    let mut config = svd2rust::Config::default();
    config.target = svd2rust::Target::None;
    config.skip_crate_attributes = true;
    // Each peripheral (its type, its register block and its field in
    // `Peripherals`) behind a feature of its name in snake case (`rsci12`,
    // `adc_b`): rustc then compiles only the peripherals a crate enables,
    // a small part of the chip for a HAL.
    config.feature_peripheral = true;
    let generation = svd2rust::generate(&svd, &config)
        .unwrap_or_else(|e| panic!("sfrx-pac: svd2rust failed: {e:?}"));
    check_features(device, &generation.lib_rs);
    fs::write(out.join("pac.rs"), split_lines(&generation.lib_rs)).unwrap();
}

/// Lays out svd2rust's output, a token stream printed on one line, one
/// statement, item, field or attribute per line, indented by brace depth.
/// A line break goes after `{`, after an attribute, after `;`, `}` and `,`
/// right inside braces (statements, items, struct fields, match arms) but
/// not between `}` and the `,` or `;` after it, and before `}` and
/// attributes. Rustc's line info then points at a statement of an accessor
/// instead of at a line that holds the whole PAC (tens of MB), which is what
/// a debugger printed when it stepped into one.
///
/// Only the spaces at the breaks change: the text between two tokens is
/// otherwise kept, and the literals (the doc strings among them) are copied
/// as they are. prettyplease would lay it out more nicely, but it parses the
/// whole PAC with syn first: in a build script (opt-level 0) that takes
/// about 20 s and 2.8 GB for the RX74's 62 MB; this takes about a second.
fn split_lines(src: &str) -> String {
    let b = src.as_bytes();
    let mut out = String::with_capacity(src.len() + src.len() / 4);
    // The open delimiters: `{`, `(`, `[`, or `#` for an attribute's `[`.
    let mut open: Vec<u8> = Vec::new();
    // After `#` (and `!`): the `[` opens an attribute.
    let mut attr = false;
    // `<` less the `>` since the last `;`, `{` or `}`: in generics then, if
    // positive (`->` and `=>` are not counted; a comparison only makes a
    // `,` stay on its line).
    let mut angle = 0usize;
    let mut prev = "";
    let mut pending = false; // a line break before the next token
    let mut last = 0; // the end of the previous token
    let mut i = 0;
    while i < b.len() {
        if b[i].is_ascii_whitespace() {
            i += 1;
            continue;
        }
        let end = token_end(b, i);
        let tok = &src[i..end];
        let closes = matches!(tok, "}" | ")" | "]");
        let popped = if closes { open.pop() } else { None };
        if tok == "}" || tok == "#" {
            pending = true;
        }
        if pending && tok != "," && tok != ";" {
            if !out.is_empty() {
                out.push('\n');
                for _ in 0..open.iter().filter(|&&d| d == b'{').count() {
                    out.push_str("    ");
                }
            }
            pending = false;
        } else {
            out.push_str(&src[last..i]);
        }
        out.push_str(tok);
        match tok {
            "{" | "(" => open.push(b[i]),
            "[" => open.push(if attr { b'#' } else { b'[' }),
            // Not in `[u8; 4]` or between a closure's `}` and its `)`.
            ";" | "}" | "," => pending = angle == 0 && matches!(open.last(), None | Some(b'{')),
            "]" => pending = popped == Some(b'#'),
            _ => {}
        }
        if tok == "{" {
            pending = true;
        }
        attr = tok == "#" || attr && tok == "!";
        match tok {
            "<" => angle += 1,
            ">" if prev != "-" && prev != "=" => angle = angle.saturating_sub(1),
            ";" | "{" | "}" => angle = 0,
            _ => {}
        }
        prev = tok;
        last = end;
        i = end;
    }
    out.push('\n');
    out
}

/// The end of the token that starts at `b[i]`: a string or char literal, a
/// word (an identifier, keyword or number, with a literal's prefix or a raw
/// identifier's `r#`), a lifetime's `'` or one punctuation character. Only
/// the literals need to be exact: a break never falls inside the others.
fn token_end(b: &[u8], i: usize) -> usize {
    let word = |c: u8| c.is_ascii_alphanumeric() || c == b'_' || c >= 0x80;
    let escaped = |mut j: usize, q: u8| {
        // j is just past the opening quote.
        while b[j] != q {
            j += if b[j] == b'\\' { 2 } else { 1 };
        }
        j + 1
    };
    match b[i] {
        b'"' => escaped(i + 1, b'"'),
        b'\'' => {
            // A char literal ('a', '\n', '\u{1F600}') or a lifetime ('a).
            if b[i + 1] == b'\\' {
                return escaped(i + 1, b'\'');
            }
            let len = match b[i + 1] {
                c if c < 0x80 => 1,
                c if c < 0xe0 => 2,
                c if c < 0xf0 => 3,
                _ => 4,
            };
            if b.get(i + 1 + len) == Some(&b'\'') {
                i + 2 + len
            } else {
                i + 1
            }
        }
        c if word(c) => {
            let mut j = i;
            while j < b.len() && word(b[j]) {
                j += 1;
            }
            match (&b[i..j], b.get(j)) {
                (b"b" | b"c", Some(b'"')) => escaped(j + 1, b'"'),
                (b"b", Some(b'\'')) => token_end(b, j),
                (b"r" | b"br" | b"cr", Some(b'"' | b'#')) => {
                    let hashes = b[j..].iter().take_while(|&&h| h == b'#').count();
                    if b.get(j + hashes) != Some(&b'"') {
                        // A raw identifier, r#type.
                        let mut k = j + 1;
                        while k < b.len() && word(b[k]) {
                            k += 1;
                        }
                        return k;
                    }
                    let mut k = j + hashes + 1;
                    while !(b[k] == b'"'
                        && b.len() > k + hashes
                        && b[k + 1..=k + hashes].iter().all(|&h| h == b'#'))
                    {
                        k += 1;
                    }
                    k + 1 + hashes
                }
                _ => j,
            }
        }
        _ => i + 1,
    }
}

/// Stops the build unless the PAC's Cargo.toml declares a feature for every
/// peripheral of the generated code and lists it in `all-peripherals`:
/// cargo cannot enable a feature the manifest does not declare. The message
/// gives the lines for the manifest.
fn check_features(device: &str, pac: &str) {
    let dir = PathBuf::from(env::var_os("CARGO_MANIFEST_DIR").unwrap());
    let manifest_path = dir.join("Cargo.toml");
    println!("cargo:rerun-if-changed={}", manifest_path.display());
    let manifest = fs::read_to_string(&manifest_path).unwrap();
    let all = manifest
        .split_once("all-peripherals = [")
        .and_then(|(_, rest)| rest.split_once(']'))
        .map_or("", |(list, _)| list);
    let mut names: Vec<&str> = pac
        .split("feature = \"")
        .skip(1)
        .filter_map(|s| s.split('"').next())
        .filter(|n| *n != "critical-section")
        .collect();
    names.sort_unstable();
    names.dedup();
    let missing: Vec<&str> = names
        .iter()
        .copied()
        .filter(|n| {
            let declared = manifest.lines().any(|l| l.starts_with(&format!("{n} = []")));
            !declared || !all.contains(&format!("\"{n}\""))
        })
        .collect();
    if !missing.is_empty() {
        panic!(
            "sfrx-pac: {} does not declare the features of these {device} peripherals, \
             or does not list them in all-peripherals: {}\n\
             The peripheral features of {device}:\n{}",
            manifest_path.display(),
            missing.join(", "),
            names.iter().map(|n| format!("{n} = []\n")).collect::<String>()
        );
    }
}

fn find_sfrx(device: &str, var: &str) -> Option<PathBuf> {
    if let Some(p) = env::var_os(var) {
        return Some(PathBuf::from(p));
    }
    let mut homes = Vec::new();
    for var in ["HOME", "USERPROFILE"] {
        if let Some(h) = env::var_os(var) {
            homes.push(PathBuf::from(h));
        }
    }
    if let Ok(users) = fs::read_dir("/mnt/c/Users") {
        homes.extend(users.flatten().map(|e| e.path()));
    }
    for home in homes {
        let Ok(entries) = fs::read_dir(home.join(".eclipse")) else {
            continue;
        };
        for e in entries.flatten() {
            if !e.file_name().to_string_lossy().starts_with("com.renesas.platform_") {
                continue;
            }
            let p = e.path().join(format!("DebugComp/RX/IoFiles/{device}.sfrx"));
            if p.is_file() {
                return Some(p);
            }
        }
    }
    None
}

struct Field {
    name: String,
    bit: u32,
    width: u32,
}

struct Register {
    name: String,
    address: u64,
    bits: u32,
    fields: Vec<Field>,
}

fn sfrx_to_svd(device: &str, text: &str) -> String {
    let doc = roxmltree::Document::parse(text).expect("sfrx-pac: bad sfrx XML");
    let table = doc
        .descendants()
        .find(|n| n.has_tag_name("moduletable"))
        .expect("sfrx-pac: no <moduletable> in the sfrx file");

    let mut svd = String::new();
    write!(
        svd,
        "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n\
         <device schemaVersion=\"1.1\">\n\
         <name>{device}</name>\n<version>1.0</version>\n\
         <description>Renesas {device} (from e2 studio's {device}.sfrx)</description>\n\
         <addressUnitBits>8</addressUnitBits>\n<width>32</width>\n\
         <size>32</size>\n<access>read-write</access>\n\
         <resetValue>0</resetValue>\n<resetMask>0</resetMask>\n\
         <peripherals>\n"
    )
    .unwrap();
    for module in table.children().filter(|n| n.has_tag_name("module")) {
        // The non-secure aliases of a chip with Protect Zone: everything
        // is secure after a reset, and they would double the source.
        if module.attribute("name").unwrap().ends_with("_NS") {
            continue;
        }
        let mut regs: Vec<Register> = module
            .descendants()
            .filter(|n| n.has_tag_name("register"))
            .map(|r| Register {
                name: r.attribute("name").unwrap().to_string(),
                address: parse_hex(r.attribute("address").unwrap()),
                bits: match r.attribute("size").unwrap() {
                    "B" => 8,
                    "W" => 16,
                    "LW" => 32,
                    s => panic!("sfrx-pac: unknown register size {s}"),
                },
                fields: r
                    .children()
                    .filter(|f| f.has_tag_name("bitfield"))
                    .map(|f| Field {
                        name: f.attribute("name").unwrap().to_string(),
                        bit: f.attribute("bit").unwrap().parse().unwrap(),
                        width: f.attribute("bitlength").unwrap().parse().unwrap(),
                    })
                    .collect(),
            })
            .collect();
        if regs.is_empty() {
            continue;
        }
        regs.sort_by_key(|r| r.address);
        let base = regs[0].address & !3;
        for r in &regs {
            assert!(
                r.address % (r.bits as u64 / 8) == 0,
                "sfrx-pac: {} at {:#x} is not aligned to its size",
                r.name,
                r.address
            );
        }
        let end = regs.iter().map(|r| r.address + r.bits as u64 / 8).max().unwrap();
        let name = module.attribute("name").unwrap();
        writeln!(
            svd,
            "<peripheral>\n<name>{name}</name>\n<baseAddress>{base:#x}</baseAddress>\n\
             <addressBlock><offset>0</offset><size>{:#x}</size><usage>registers</usage>\
             </addressBlock>\n<registers>",
            end - base
        )
        .unwrap();
        let mut first_at: BTreeMap<u64, String> = BTreeMap::new();
        for r in &regs {
            write!(svd, "<register>\n<name>{}</name>\n", r.name).unwrap();
            match first_at.get(&r.address) {
                Some(first) => writeln!(svd, "<alternateRegister>{first}</alternateRegister>")
                    .unwrap(),
                None => {
                    first_at.insert(r.address, r.name.clone());
                }
            }
            write!(
                svd,
                "<addressOffset>{:#x}</addressOffset>\n<size>{}</size>\n",
                r.address - base,
                r.bits
            )
            .unwrap();
            if !r.fields.is_empty() {
                svd.push_str("<fields>\n");
                for f in &r.fields {
                    writeln!(
                        svd,
                        "<field><name>{}</name><bitOffset>{}</bitOffset>\
                         <bitWidth>{}</bitWidth></field>",
                        f.name, f.bit, f.width
                    )
                    .unwrap();
                }
                svd.push_str("</fields>\n");
            }
            svd.push_str("</register>\n");
        }
        svd.push_str("</registers>\n</peripheral>\n");
    }
    svd.push_str("</peripherals>\n</device>\n");
    svd
}

fn parse_hex(s: &str) -> u64 {
    u64::from_str_radix(s.trim_start_matches("0x").trim_start_matches("0X"), 16)
        .unwrap_or_else(|_| panic!("sfrx-pac: bad address {s}"))
}
