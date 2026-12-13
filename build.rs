//! Embeds a Windows version resource and an application manifest into
//! `agtop.exe` on MSVC targets.
//!
//! An executable with no version info and no manifest has no publisher,
//! product or file description for Windows to show. Antivirus heuristics,
//! Microsoft Defender among them, also score such files as more
//! suspicious. Rather than pull in a resource-compiler crate (and a
//! dependency on `rc.exe` or `llvm-rc` being installed), this writes the
//! compiled `.res` file directly and hands it to the linker. `link.exe`
//! and `lld-link` both accept `.res` inputs.
//!
//! On every other target this script does nothing.

use std::env;
use std::fs;
use std::path::PathBuf;

const RT_VERSION: u16 = 16;
const RT_MANIFEST: u16 = 24;
const LANG_EN_US: u16 = 0x0409;
const CODEPAGE_UNICODE: u16 = 0x04B0;

const MANIFEST: &str = r#"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<assembly xmlns="urn:schemas-microsoft-com:asm.v1" manifestVersion="1.0">
  <trustInfo xmlns="urn:schemas-microsoft-com:asm.v3">
    <security>
      <requestedPrivileges>
        <requestedExecutionLevel level="asInvoker" uiAccess="false"/>
      </requestedPrivileges>
    </security>
  </trustInfo>
</assembly>
"#;

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-changed=Cargo.toml");

    let os = env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    let target_env = env::var("CARGO_CFG_TARGET_ENV").unwrap_or_default();
    // GNU ld cannot link a raw .res file; it needs a COFF object made by
    // windres. Only the MSVC build is shipped, so only MSVC gets resources.
    if os != "windows" || target_env != "msvc" {
        return;
    }

    let res = build_res();
    let out = PathBuf::from(env::var("OUT_DIR").expect("OUT_DIR")).join("agtop.res");
    fs::write(&out, res).expect("write agtop.res");
    println!("cargo:rustc-link-arg-bins={}", out.display());
}

fn build_res() -> Vec<u8> {
    let version = env::var("CARGO_PKG_VERSION").expect("CARGO_PKG_VERSION");
    let mut parts = version
        .split(['.', '-', '+'])
        .map(|p| p.parse::<u16>().unwrap_or(0));
    let (major, minor, patch) = (
        parts.next().unwrap_or(0),
        parts.next().unwrap_or(0),
        parts.next().unwrap_or(0),
    );
    let author = env::var("CARGO_PKG_AUTHORS").unwrap_or_default();
    let author = author
        .split(':')
        .next()
        .unwrap_or("")
        .split('<')
        .next()
        .unwrap_or("")
        .trim()
        .to_string();
    let dotted = format!("{major}.{minor}.{patch}.0");

    let mut res = Vec::new();
    // A .res file opens with an empty entry that marks it as 32-bit.
    res_entry(&mut res, 0, 0, 0, 0, &[]);
    res_entry(
        &mut res,
        RT_VERSION,
        1,
        LANG_EN_US,
        0x0030,
        &version_info(major, minor, patch, &dotted, &author),
    );
    res_entry(
        &mut res,
        RT_MANIFEST,
        1,
        LANG_EN_US,
        0x0030,
        MANIFEST.as_bytes(),
    );
    res
}

/// Appends one resource entry: a RESOURCEHEADER with numeric type and
/// name, then the data, padded to a 4-byte boundary.
fn res_entry(out: &mut Vec<u8>, ty: u16, name: u16, lang: u16, flags: u16, data: &[u8]) {
    let is_marker = ty == 0;
    put_u32(out, data.len() as u32); // DataSize
    put_u32(out, 32); // HeaderSize
    put_u16(out, 0xFFFF);
    put_u16(out, ty);
    put_u16(out, 0xFFFF);
    put_u16(out, name);
    put_u32(out, 0); // DataVersion
    put_u16(out, if is_marker { 0 } else { flags }); // MemoryFlags
    put_u16(out, lang);
    put_u32(out, 0); // Version
    put_u32(out, 0); // Characteristics
    out.extend_from_slice(data);
    pad4(out);
}

fn version_info(major: u16, minor: u16, patch: u16, dotted: &str, author: &str) -> Vec<u8> {
    let ms = (u32::from(major) << 16) | u32::from(minor);
    let ls = u32::from(patch) << 16;
    let mut fixed = Vec::with_capacity(52);
    for v in [
        0xFEEF_04BD, // dwSignature
        0x0001_0000, // dwStrucVersion
        ms,          // dwFileVersionMS
        ls,          // dwFileVersionLS
        ms,          // dwProductVersionMS
        ls,          // dwProductVersionLS
        0x3F,        // dwFileFlagsMask
        0,           // dwFileFlags
        0x0004_0004, // dwFileOS: VOS_NT_WINDOWS32
        1,           // dwFileType: VFT_APP
        0,           // dwFileSubtype
        0,           // dwFileDateMS
        0,           // dwFileDateLS
    ] {
        put_u32(&mut fixed, v);
    }

    let copyright = if author.is_empty() {
        "MIT License".to_string()
    } else {
        format!("Copyright (c) {author}. MIT License.")
    };
    let mut strings = vec![
        (
            "FileDescription",
            "agtop - top for AI coding agents".to_string(),
        ),
        ("FileVersion", dotted.to_string()),
        ("InternalName", "agtop".to_string()),
        ("LegalCopyright", copyright),
        ("OriginalFilename", "agtop.exe".to_string()),
        ("ProductName", "agtop".to_string()),
        ("ProductVersion", dotted.to_string()),
    ];
    if !author.is_empty() {
        strings.insert(0, ("CompanyName", author.to_string()));
    }
    let string_blocks = strings
        .iter()
        .map(|(k, v)| {
            let value = utf16z(v);
            text_block(k, &value, Vec::new())
        })
        .collect();
    let table_key = format!("{LANG_EN_US:04X}{CODEPAGE_UNICODE:04X}");
    let table = text_block(&table_key, &[], string_blocks);
    let string_file_info = text_block("StringFileInfo", &[], vec![table]);

    let mut translation = Vec::new();
    put_u16(&mut translation, LANG_EN_US);
    put_u16(&mut translation, CODEPAGE_UNICODE);
    let var = block("Translation", &translation, 4, 0, Vec::new());
    let var_file_info = text_block("VarFileInfo", &[], vec![var]);

    block(
        "VS_VERSION_INFO",
        &fixed,
        52,
        0,
        vec![string_file_info, var_file_info],
    )
}

/// A text-typed version block. Its value length is counted in UTF-16
/// code units.
fn text_block(key: &str, value: &[u16], children: Vec<Vec<u8>>) -> Vec<u8> {
    let bytes: Vec<u8> = value.iter().flat_map(|u| u.to_le_bytes()).collect();
    block(key, &bytes, value.len() as u16, 1, children)
}

/// One version-info block: wLength, wValueLength, wType, the key, the
/// value, then each child, all aligned to 4 bytes from the block start.
fn block(key: &str, value: &[u8], value_len: u16, ty: u16, children: Vec<Vec<u8>>) -> Vec<u8> {
    let mut b = Vec::new();
    put_u16(&mut b, 0); // wLength, patched below
    put_u16(&mut b, value_len);
    put_u16(&mut b, ty);
    for u in utf16z(key) {
        put_u16(&mut b, u);
    }
    pad4(&mut b);
    b.extend_from_slice(value);
    for child in children {
        pad4(&mut b);
        b.extend_from_slice(&child);
    }
    let len = b.len() as u16;
    b[0..2].copy_from_slice(&len.to_le_bytes());
    b
}

fn utf16z(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}

fn pad4(b: &mut Vec<u8>) {
    while b.len() % 4 != 0 {
        b.push(0);
    }
}

fn put_u16(b: &mut Vec<u8>, v: u16) {
    b.extend_from_slice(&v.to_le_bytes());
}

fn put_u32(b: &mut Vec<u8>, v: u32) {
    b.extend_from_slice(&v.to_le_bytes());
}
