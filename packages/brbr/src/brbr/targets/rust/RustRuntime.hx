package brbr.targets.rust;

/**
    Headerless runtime shim sources for the standard library, emitted on
    demand under the configured runtime package.
**/
class RustRuntime {
    public static final EXCEPTION_SOURCE = '
use crate::runtime::u_string::UString;

#[derive(Clone)]
pub struct Exception;

impl Exception {
    // The haxe.Exception base carries a message string on other targets; the
    // rust marker form has no storage, so a message read lowers to the empty
    // string, matching the kotlin `?: ""` mapping.
    pub fn get_message(&self) -> UString {
        UString::new()
    }
}
';

    /** The Functional shim is precision-parameterized: sum_of_float keeps
        the element binding at the Float width (f32 mode binds f32, f64 mode
        binds f64), but the accumulator is binary64 with one closing
        narrowing, matching std.Functional.sumOfFloat on the JVM/Kotlin
        reference (AccurateSum.of depends on it: thirty 16.0 advances must
        total exactly 480; a binary32 accumulator yields 479.99982). */
    public static function functionalSource():String {
        // The template text is precision-independent: the element binding is
        // the crate alias (FnMut(&T) -> crate::TiqianFloat) and the
        // accumulator is the fixed binary64 literal 0.0f64, so no
        // generation-time precision switch is needed here.
        return '
pub struct Functional;

impl Functional {
    pub fn for_each<T, F>(arr: &Vec<T>, mut f: F)
    where
        F: FnMut(&T),
    {
        for item in arr {
            f(item);
        }
    }

    pub fn sum_of_float<T, F>(arr: &Vec<T>, mut f: F) -> crate::TiqianFloat
    where
        F: FnMut(&T) -> crate::TiqianFloat,
    {
        let mut total = 0.0f64;
        for item in arr {
            total += f(item) as f64;
        }
        total as crate::TiqianFloat
    }
}
';
    }


    public static final SHA256_SOURCE = '
pub struct Sha256;

impl Sha256 {
    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ];

    pub fn make(input: &[u8]) -> Vec<u8> {
        let mut h: [u32; 8] = [
            0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
            0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
        ];
        let bit_len = (input.len() as u64).wrapping_mul(8);
        let mut msg = Vec::with_capacity(((input.len() + 9 + 63) / 64) * 64);
        msg.extend_from_slice(input);
        msg.push(0x80);
        while (msg.len() % 64) != 56 {
            msg.push(0);
        }
        msg.extend_from_slice(&bit_len.to_be_bytes());

        let mut w = [0u32; 64];
        let mut offset = 0usize;
        while offset < msg.len() {
            let chunk = &msg[offset..offset + 64];
            let mut i = 0usize;
            while i < 16 {
                let b = i * 4;
                w[i] = u32::from_be_bytes([chunk[b], chunk[b + 1], chunk[b + 2], chunk[b + 3]]);
                i += 1;
            }
            while i < 64 {
                let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
                let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
                w[i] = w[i - 16].wrapping_add(s0).wrapping_add(w[i - 7]).wrapping_add(s1);
                i += 1;
            }
            let (mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh) =
                (h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7]);
            let mut j = 0usize;
            while j < 64 {
                let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
                let ch = (e & f) ^ ((!e) & g);
                let temp1 = hh.wrapping_add(s1).wrapping_add(ch).wrapping_add(Self::K[j]).wrapping_add(w[j]);
                let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
                let maj = (a & b) ^ (a & c) ^ (b & c);
                let temp2 = s0.wrapping_add(maj);
                hh = g;
                g = f;
                f = e;
                e = d.wrapping_add(temp1);
                d = c;
                c = b;
                b = a;
                a = temp1.wrapping_add(temp2);
                j += 1;
            }
            h[0] = h[0].wrapping_add(a);
            h[1] = h[1].wrapping_add(b);
            h[2] = h[2].wrapping_add(c);
            h[3] = h[3].wrapping_add(d);
            h[4] = h[4].wrapping_add(e);
            h[5] = h[5].wrapping_add(f);
            h[6] = h[6].wrapping_add(g);
            h[7] = h[7].wrapping_add(hh);
            offset += 64;
        }

        let mut out = Vec::with_capacity(32);
        for word in h.iter() {
            out.extend_from_slice(&word.to_be_bytes());
        }
        out
    }
}
';

    public static final BYTES_BUFFER_SOURCE = '
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BytesBuffer {
    bytes: Vec<u8>,
}

impl Default for BytesBuffer {
    fn default() -> Self {
        Self::new()
    }
}

impl BytesBuffer {
    pub fn new() -> Self {
        Self { bytes: Vec::new() }
    }

    pub fn add_byte(&mut self, byte: u8) {
        self.bytes.push(byte);
    }

    pub fn add(&mut self, bytes: &[u8]) {
        self.bytes.extend_from_slice(bytes);
    }

    pub fn get_bytes(&self) -> Vec<u8> {
        self.bytes.clone()
    }
}
';

    public static final FP_HELPER_SOURCE = '
use crate::runtime::u_string::UString;

pub struct FPHelper;

pub struct Int64Halves {
    pub high: u32,
    pub low: u32,
}

impl FPHelper {
    pub fn format_float(v: crate::TiqianFloat) -> UString {
        #[cfg(feature = "f32")]
        return Self::format_float_f32(v);
        #[cfg(not(feature = "f32"))]
        return Self::format_float_f64(v);
    }

    pub fn format_float_f64(v: f64) -> UString {
        if v.is_nan() { return UString::from("NaN"); }
        if v == f64::INFINITY { return UString::from("Infinity"); }
        if v == f64::NEG_INFINITY { return UString::from("-Infinity"); }
        UString::from(Self::format_float_text(v.to_string()).as_str())
    }

    pub fn format_float_f32(v: f32) -> UString {
        if v.is_nan() { return UString::from("NaN"); }
        if v == f32::INFINITY { return UString::from("Infinity"); }
        if v == f32::NEG_INFINITY { return UString::from("-Infinity"); }
        UString::from(Self::format_float_text(v.to_string()).as_str())
    }

    fn format_float_text(mut text: String) -> String {
        if text == "0" || text == "-0" { return "0".to_string(); }
        text = text.replace("E", "e");
        let negative = text.starts_with("-");
        if negative { text = text[1..].to_string(); }
        let parts: Vec<&str> = text.split("e").collect();
        let mantissa = parts[0].to_string();
        let exponent: i32 = if parts.len() == 2 { parts[1].parse().unwrap_or(0) } else { 0 };
        let dot = mantissa.find(".").unwrap_or(mantissa.len());
        let mut digits = mantissa.replace(".", "");
        let mut position = dot as i32 + exponent;
        while digits.len() > 1 && digits.starts_with("0") { digits.remove(0); position -= 1; }
        if position >= -5 && position <= 21 {
            let mut plain = if position <= 0 { format!("0.{}{}", "0".repeat((-position) as usize), digits) }
                else if position as usize >= digits.len() { format!("{}{}", digits, "0".repeat(position as usize - digits.len())) }
                else { format!("{}.{}", &digits[..position as usize], &digits[position as usize..]) };
            while plain.contains(".") && plain.ends_with("0") { plain.pop(); }
            if plain.ends_with(".") { plain.pop(); }
            return if negative { format!("-{}", plain) } else { plain };
        }
        while digits.len() > 1 && digits.ends_with("0") { digits.pop(); }
        let sci = position - 1;
        let mantissa = if digits.len() == 1 { digits } else { format!("{}.{}", &digits[..1], &digits[1..]) };
        if negative { format!("-{}e{}{}", mantissa, if sci >= 0 { "+" } else { "" }, sci) }
        else { format!("{}e{}{}", mantissa, if sci >= 0 { "+" } else { "" }, sci) }
    }

    // The two 64-bit FPHelper value edges carry the binary32 bit pattern,
    // like every other backend: floatToI32 reads the f32 bit pattern
    // with no truncation toward zero, and i32ToFloat reinterprets
    // the i32 as raw binary32 bits with no numeric widening
    // (feature spec 23; FpText round-trips compare bit patterns).
    pub fn float_to_i32(v: f64) -> i32 {
        (v as f32).to_bits() as i32
    }

    pub fn i32_to_float(v: i32) -> f64 {
        f32::from_bits(v as u32) as f64
    }

    pub fn f32_to_i32(v: f32) -> i32 {
        i32::from_ne_bytes(v.to_bits().to_ne_bytes())
    }

    pub fn i32_to_f32(v: i32) -> f32 {
        f32::from_bits(v as u32)
    }

    pub fn i64_to_double(low: u32, high: u32) -> f64 {
        let h = high.to_be_bytes();
        let l = low.to_be_bytes();
        let bits = u64::from_be_bytes([h[0], h[1], h[2], h[3], l[0], l[1], l[2], l[3]]);
        f64::from_bits(bits)
    }

    pub fn double_to_i64(v: f64) -> i64 {
        v.to_bits() as i64
    }

    // Binary32 variants of the two value edges: the same 8 wire bytes
    // decode to the f64 value, then round once to the module real; the
    // reverse widens losslessly before the bit conversion. Only the
    // float-precision=f32 build references them (feature spec 23).
    pub fn i64_to_f32(low: u32, high: u32) -> f32 {
        f32::from_bits(Self::f64_halves_to_f32_bits(low, high))
    }

    fn f64_halves_to_f32_bits(low: u32, high: u32) -> u32 {
        let sign = high >> 31;
        let exp11 = high >> 20 & 2047;
        if exp11 == 2047 {
            if (high & 1048575) == 0 && low == 0 {
                return sign << 31 | 2139095040;
            }
            return sign << 31 | 2139095040 | 4194304 | high >> 10 & 1023;
        }
        if exp11 == 0 {
            return sign << 31;
        }
        let mant_high = high & 1048575;
        let mut sig24 = 8388608 | mant_high << 3 | low >> 29;
        let dropped = low & 536870911;
        let half = 268435456;
        if dropped > half || dropped == half && (sig24 & 1) == 1 {
            sig24 = sig24.wrapping_add(1);
        }
        let mut e2 = exp11;
        if sig24 == 16777216 {
            sig24 = 8388608;
            e2 = e2.wrapping_add(1);
        }
        if e2 >= 1151 {
            return sign << 31 | 2139095040;
        }
        if e2 >= 897 {
            return sign << 31 | (e2 - 896) << 23 | sig24 & 8388607;
        }
        sign << 31 | Self::subnormal_target(mant_high, low, 896 - e2)
    }

    fn subnormal_target(mant_high: u32, low: u32, k: u32) -> u32 {
        if k >= 24 { return 0; }
        let top = (1048576 | mant_high) << 2 | low >> 30;
        let rest = low & 1073741823;
        let half_rest = 536870912;
        let mut h = if k == 0 { top } else { top >> k };
        if k == 0 {
            if rest > half_rest || rest == half_rest && (h & 1) == 1 { h = h.wrapping_add(1); }
        } else {
            let r = top & ((1 << k) - 1);
            let half_r = 1 << (k - 1);
            if r > half_r || r == half_r && rest > 0 || r == half_r && rest == 0 && (h & 1) == 1 { h = h.wrapping_add(1); }
        }
        if h == 8388608 { return 8388608; }
        h
    }

    pub fn f32_to_i64(v: f32) -> i64 {
        Self::double_to_i64(v as f64)
    }
}
';

    /** Business u32 text read with sign reinterpretation: Haxe Int is
        u32 in business modules, so a negative Int stored as its two's
        complement bits must print as the signed i32 the source authored
        (T5). Resident modules already render i32 and never call this. */
    public static final INT_TEXT_SOURCE = '
pub struct IntText;

impl IntText {
    pub fn int_text(v: u32) -> String {
        i32::from_ne_bytes(v.to_ne_bytes()).to_string()
    }
}
';

    public static final CONSOLE_SOURCE = '
use crate::runtime::u_string::UStr;

pub struct Console;

impl Console {
    pub fn log(message: &UStr) {
        println!("{}", message.to_utf8_lossy());
    }
    pub fn error(message: &UStr) {
        eprintln!("{}", message.to_utf8_lossy());
    }
}
';

    public static final PROCESS_SOURCE = '
pub struct Process;

use crate::runtime::u_string::{UStr, UString};
use crate::std::process::{ProcessEnv, ProcessResult};

impl Process {
    pub fn exit(code: i32) -> ! {
        std::process::exit(code);
    }

    pub fn args() -> Vec<UString> {
        let mut raw = std::env::args();
        raw.next();
        raw.map(|argument| UString::from(argument.as_str())).collect()
    }

    pub fn cwd() -> UString {
        let path = std::env::current_dir().unwrap_or_else(|error| panic!("{}", error));
        UString::from(path.to_string_lossy().as_ref())
    }

    pub fn run(command: &UStr, args: &Vec<UString>, cwd: &UStr, env: &Vec<ProcessEnv>) -> ProcessResult {
        let mut child = std::process::Command::new(command.to_utf8_lossy());
        for arg in args {
            child.arg(arg.to_utf8_lossy());
        }
        child.current_dir(cwd.to_utf8_lossy());
        for entry in env {
            child.env(entry.name.to_utf8_lossy(), entry.value.to_utf8_lossy());
        }
        let output = child.output().unwrap_or_else(|error| panic!("{}", error));
        ProcessResult {
            code: u32::try_from(output.status.code().unwrap_or(1)).unwrap_or(1),
            stdout: UString::from(String::from_utf8_lossy(&output.stdout).as_ref()),
            stderr: UString::from(String::from_utf8_lossy(&output.stderr).as_ref()),
        }
    }
}
';

    public static final PROCESS_LITE_SOURCE = '
pub struct Process;

use crate::runtime::u_string::UString;

impl Process {
    pub fn exit(code: i32) -> ! {
        std::process::exit(code);
    }

    pub fn args() -> Vec<UString> {
        let mut raw = std::env::args();
        raw.next();
        raw.map(|argument| UString::from(argument.as_str())).collect()
    }

    pub fn cwd() -> UString {
        let path = std::env::current_dir().unwrap_or_else(|error| panic!("{}", error));
        UString::from(path.to_string_lossy().as_ref())
    }
}
';

    /**
        The process-local environment overlay of std.Env
        (docs/specs/stdlib/17-platform-modules.md). Rust can write the
        process environment, but cargo runs the generated tests in
        parallel and std::env::set_var is unsafe under concurrency
        (edition 2024); every std.Env call routes through this overlay,
        which records the writes and falls back to the host for the keys
        it has never seen. Get and set therefore operate on one
        environment view.
    **/
    public static final ENV_SOURCE = '
use std::cell::RefCell;
use std::collections::HashMap;
use std::collections::HashSet;

use crate::runtime::u_string::{UStr, UString};

thread_local! {
    static SET_VALUES: RefCell<HashMap<String, String>> = RefCell::new(HashMap::new());
    static REMOVED_KEYS: RefCell<HashSet<String>> = RefCell::new(HashSet::new());
}

pub struct Env;

impl Env {
    pub fn get(key: &UStr) -> Option<UString> {
        let host_key = key.to_utf8_lossy();
        if REMOVED_KEYS.with(|removed| removed.borrow().contains(host_key.as_str())) {
            return None;
        }
        if let Some(value) = SET_VALUES.with(|set| set.borrow().get(host_key.as_str()).cloned()) {
            return Some(UString::from(value.as_str()));
        }
        match std::env::var(host_key) {
            Ok(value) => Some(UString::from(value.as_str())),
            Err(_) => None,
        }
    }

    pub fn set(key: &UStr, value: &UStr) {
        let host_key = key.to_utf8_lossy();
        REMOVED_KEYS.with(|removed| {
            removed.borrow_mut().remove(host_key.as_str());
        });
        let host_value = value.to_utf8_lossy();
        SET_VALUES.with(|set| {
            set.borrow_mut().insert(host_key, host_value);
        });
    }

    pub fn remove(key: &UStr) {
        let host_key = key.to_utf8_lossy();
        SET_VALUES.with(|set| {
            set.borrow_mut().remove(host_key.as_str());
        });
        REMOVED_KEYS.with(|removed| {
            removed.borrow_mut().insert(host_key);
        });
    }
}
';

    /**
        The std.Fs backing module (docs/specs/stdlib/17-platform-modules.md).
        Each fallible method maps to the std::fs operation the spec rules
        and returns Result<T, FsError>: a host failure stays a value in the
        domain the emitter maps onto std.FsException, never a panic
        (docs/specs/features/06-errors-and-results.md). is_directory stays
        total because the spec rules a missing path as false. The calls
        lower through the normal shim path, so the calling file carries no
        host import.
    **/
    public static final FS_SOURCE = '
pub struct Fs;

use crate::runtime::u_string::{UStr, UString};

/// One normalized kind of a host filesystem failure. The host error set is
/// open and OS-specific, so std.Fs identity is (operation, path, kind) and
/// the host text is display detail only.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FsErrorKind {
    NotFound,
    PermissionDenied,
    NotDirectory,
    IsDirectory,
    AlreadyExists,
    InvalidInput,
    Unavailable,
    Other,
}

/// A host filesystem failure carried as a value. `operation`/`path`/`kind`
/// are the comparable identity; `native_detail` is the raw host error text,
/// empty for Unavailable (a synthesized kind with no host text).
#[derive(Debug, Clone, PartialEq)]
pub struct FsError {
    pub operation: UString,
    pub path: UString,
    pub kind: FsErrorKind,
    pub native_detail: UString,
}

impl FsError {
    fn classify(error: &std::io::Error) -> FsErrorKind {
        match error.kind() {
            std::io::ErrorKind::NotFound => FsErrorKind::NotFound,
            std::io::ErrorKind::PermissionDenied => FsErrorKind::PermissionDenied,
            std::io::ErrorKind::NotADirectory => FsErrorKind::NotDirectory,
            std::io::ErrorKind::IsADirectory => FsErrorKind::IsDirectory,
            std::io::ErrorKind::AlreadyExists => FsErrorKind::AlreadyExists,
            std::io::ErrorKind::InvalidInput => FsErrorKind::InvalidInput,
            std::io::ErrorKind::Unsupported => FsErrorKind::Unavailable,
            _ => FsErrorKind::Other,
        }
    }

    fn host(operation: &str, path: &UStr, error: std::io::Error) -> FsError {
        let path_text = path.to_utf8_lossy();
        let kind = FsError::classify(&error);
        // Unavailable is the synthesized kind: it carries no host text.
        let native_detail = match kind {
            FsErrorKind::Unavailable => String::new(),
            _ => error.to_string(),
        };
        FsError {
            operation: UString::from(operation),
            path: UString::from(path_text.as_str()),
            kind,
            native_detail: UString::from(native_detail.as_str()),
        }
    }
}

impl std::fmt::Display for FsError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter) -> std::fmt::Result {
        write!(formatter, "{}: {}", self.path, self.native_detail)
    }
}

impl std::error::Error for FsError {}

impl Fs {
    pub fn exists(path: &UStr) -> bool {
        std::path::Path::new(path.to_utf8_lossy().as_str()).exists()
    }

    pub fn read_text(path: &UStr) -> Result<UString, FsError> {
        let bytes = std::fs::read(path.to_utf8_lossy().as_str())
            .map_err(|e| FsError::host("readText", path, e))?;
        Ok(UString::from(String::from_utf8_lossy(&bytes).into_owned().as_str()))
    }

    pub fn write_text(path: &UStr, data: &UStr) -> Result<bool, FsError> {
        std::fs::write(path.to_utf8_lossy().as_str(), data.as_bytes())
            .map(|_| true)
            .map_err(|e| FsError::host("writeText", path, e))
    }

    pub fn append_text(path: &UStr, data: &UStr) -> Result<bool, FsError> {
        use std::io::Write;
        let mut file = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(path.to_utf8_lossy().as_str())
            .map_err(|e| FsError::host("appendText", path, e))?;
        file.write_all(&data.as_bytes())
            .map(|_| true)
            .map_err(|e| FsError::host("appendText", path, e))
    }

    pub fn make_dirs(path: &UStr) -> Result<bool, FsError> {
        std::fs::create_dir_all(path.to_utf8_lossy().as_str())
            .map(|_| true)
            .map_err(|e| FsError::host("makeDirs", path, e))
    }

    pub fn read_dir(path: &UStr) -> Result<Vec<UString>, FsError> {
        let entries = std::fs::read_dir(path.to_utf8_lossy().as_str())
            .map_err(|e| FsError::host("readDir", path, e))?;
        let mut names = Vec::new();
        for entry in entries {
            // F7 (Claude review): match-rewrite removes the loop-body closure so
            // reference/rust stays closure-free (loop-structure rule).
            let entry = match entry { Ok(e) => e, Err(e) => return Err(FsError::host("readDir", path, e)) };
            names.push(UString::from(entry.file_name().to_string_lossy().into_owned().as_str()));
        }
        Ok(names)
    }

    pub fn is_directory(path: &UStr) -> bool {
        match std::fs::metadata(path.to_utf8_lossy().as_str()) {
            Ok(metadata) => metadata.is_dir(),
            Err(_) => false,
        }
    }

    pub fn delete_file(path: &UStr) -> Result<bool, FsError> {
        std::fs::remove_file(path.to_utf8_lossy().as_str())
            .map(|_| true)
            .map_err(|e| FsError::host("deleteFile", path, e))
    }

    pub fn delete_tree(path: &UStr) -> Result<bool, FsError> {
        let text = path.to_utf8_lossy();
        let metadata = std::fs::symlink_metadata(text.as_str())
            .map_err(|e| FsError::host("deleteTree", path, e))?;
        if !metadata.is_dir() {
            return Err(FsError {
                operation: UString::from("deleteTree"),
                path: UString::from(text.as_str()),
                kind: FsErrorKind::NotDirectory,
                native_detail: UString::from("ENOTDIR"),
            });
        }
        std::fs::remove_dir_all(text.as_str())
            .map(|_| true)
            .map_err(|e| FsError::host("deleteTree", path, e))
    }

    pub fn rename(from: &UStr, to: &UStr) -> Result<bool, FsError> {
        std::fs::rename(from.to_utf8_lossy().as_str(), to.to_utf8_lossy().as_str())
            .map(|_| true)
            .map_err(|e| FsError::host("rename", from, e))
    }
}
';

    public static final TEST_SOURCE = 'use std::cell::RefCell;
use std::fs::OpenOptions;
use std::io::Write;

thread_local! {
    static CURRENT_TEST: RefCell<Option<String>> = RefCell::new(None);
}

// Host edges of the test runtime (P6): the runner state, the language
// raise, and the result-file edge. The assertion checks and canonical
// formatting live in runtime.TestCore, compiled beside this module.
pub fn current_test_id() -> String {
    CURRENT_TEST.with(|cur| cur.borrow().clone().unwrap_or_default())
}

// The wall-clock budget of one test in milliseconds, read from the
// environment on every run and never at generation time, so one
// generated tree serves every budget. A value that is absent,
// unparsable, or not positive falls back to 5000. The runner carries
// no timer of its own: it reports the test a harness stopped, so this
// check is the only timeout a body that returned late is caught by.
fn timeout_budget_ms() -> u128 {
    let parsed = std::env::var("BORING_TEST_TIMEOUT_MS")
        .ok()
        .and_then(|raw| raw.trim().parse::<u128>().ok());
    match parsed {
        Some(value) if value > 0 => value,
        _ => 5000,
    }
}

// A test this target excludes (feature spec 19): the entry does not
// run the body and writes the not-applicable record instead, so the
// id stays in the cross-target set.
pub fn record_not_applicable(id: &str, name: &str) {
    record_result(id, name, "not_applicable", None);
}

pub fn run<F: FnOnce()>(id: &str, name: &str, body: F) {
    CURRENT_TEST.with(|cur| {
        *cur.borrow_mut() = Some(id.to_string());
    });
    let budget_ms = timeout_budget_ms();
    let started_at = std::time::Instant::now();
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(body));
    CURRENT_TEST.with(|cur| {
        *cur.borrow_mut() = None;
    });
    match result {
        Ok(_) => {
            if started_at.elapsed().as_millis() >= budget_ms {
                // A body that returned at or past the budget raises
                // through the same path as a failed assertion: the fail
                // line carries the timeout message and the raise travels
                // on, so the runner reports the test as failed too.
                let msg = format!("this test timed out after {}ms (body took {}ms)", budget_ms, started_at.elapsed().as_millis());
                record_result(id, name, "fail", Some(&msg));
                std::panic::resume_unwind(Box::new(msg));
            }
            record_result(id, name, "pass", None);
        }
        Err(err) => {
            let msg = if let Some(s) = err.downcast_ref::<String>() {
                s.clone()
            } else if let Some(s) = err.downcast_ref::<&str>() {
                s.to_string()
            } else {
                "test panicked".to_string()
            };
            record_result(id, name, "fail", Some(&msg));
            std::panic::resume_unwind(err);
        }
    }
}

fn escape_json(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for ch in s.chars() {
        match ch {
            \'"\' => out.push_str(r#"\\""#),
            \'\\\\\' => out.push_str(r#"\\\\"#),
            \'\\n\' => out.push_str(r#"\\n"#),
            \'\\r\' => out.push_str(r#"\\r"#),
            \'\\t\' => out.push_str(r#"\\t"#),
            c if (c as u32) < 0x20 => {
                out.push_str(&format!("\\\\u{:04x}", c as u32));
            }
            c => out.push(c),
        }
    }
    out
}

fn record_result(id: &str, name: &str, verdict: &str, message: Option<&str>) {
    let json_line = if verdict == "not_applicable" {
        format!(
            "{{\\"id\\":\\"{}\\",\\"name\\":\\"{}\\",\\"verdict\\":\\"not_applicable\\"}}\\n",
            escape_json(id),
            escape_json(name),
        )
    } else if verdict == "fail" {
        format!(
            "{{\\"id\\":\\"{}\\",\\"name\\":\\"{}\\",\\"verdict\\":\\"fail\\",\\"message\\":\\"{}\\"}}\\n",
            escape_json(id),
            escape_json(name),
            escape_json(message.unwrap_or("")),
        )
    } else {
        format!(
            "{{\\"id\\":\\"{}\\",\\"name\\":\\"{}\\",\\"verdict\\":\\"pass\\"}}\\n",
            escape_json(id),
            escape_json(name),
        )
    };
    let file_path = std::env::var("BORING_TEST_RESULTS").unwrap_or_else(|_| "out/test-results/rust.jsonl".to_string());
    if let Some(parent) = std::path::Path::new(&file_path).parent() {
        let _ = std::fs::create_dir_all(parent);
    }
    if let Ok(mut file) = OpenOptions::new().create(true).append(true).open(&file_path) {
        let _ = file.write_all(json_line.as_bytes());
    }
}';

    /**
        Business ABI adapters appended to the compiled runtime.UString class
        in u_string.rs
        (docs/specs/stdlib/10-unicode-string-access.md). Business modules
        render haxe Int as u32 while the resident class renders i32, and
        Null and Array results have no call-site cast machinery, so the
        adapters cast once here. substring, substr, and the unit-to-byte
        helper keep their P3 requirement: the UTF-16 unit bounds of the
        haxe substring and substr members lower into them directly.
    **/
    public static final USTRING_ABI_SOURCE = '
// Business ABI adapters over the resident UString class: Int arguments
// arrive unsigned (u32) and results return u32; the class works in i32.
// slice and substring keep i32 bounds because negative bounds are part
// of their clamping rule. The class lives in this same module, so
// the adapters name it directly without an import.
pub fn count(s: &str) -> u32 {
    u32::try_from(UString::u_string_count(s)).unwrap_or(0)
}

// The String.length member counts UTF-16 code units on every target
// (stdlib/15). The storage here is UTF-8, so a walk over chars() counts
// scalar values and gives one count for a surrogate pair; encode_utf16
// yields the units the member reports.
pub fn unit_count(s: &str) -> u32 {
    u32::try_from(s.encode_utf16().count()).unwrap_or(0)
}

// The UTF-16 code-unit vector of a string, built once. Per-character
// loops that read length and per-index units lower against this vector
// instead of rescanning the UTF-8 source on every access, which turns a
// per-character scan into a quadratic blow-up on large blocks.
pub fn units(s: &str) -> Vec<u16> {
    s.encode_utf16().collect()
}

// The single UTF-16 unit at `index` read from a precomputed unit vector,
// the O(1) form of String.charCodeAt. It answers None past the last unit,
// matching the unit_at read it replaces, so the call-site unwrap (or the
// nullable Option context) rides the same machinery unchanged.
pub fn unit_at_from(units: &[u16], index: u32) -> Option<u32> {
    match units.get(usize::try_from(index).unwrap_or(0)) {
        Some(u) => Some(u32::from(*u)),
        None => None,
    }
}

// The single UTF-16 unit at `index` as an owned one-unit String, the
// O(1) form of String.charAt; an out-of-range index yields the empty
// string, matching charAt past the end.
pub fn char_at_from(units: &[u16], index: u32) -> String {
    let i = usize::try_from(index).unwrap_or(0);
    if i < units.len() {
        String::from_utf16_lossy(&units[i..i + 1])
    } else {
        String::new()
    }
}

// The code-point read that std.UString.at lowers to: the index counts
// characters and the value is one code point, so a surrogate pair
// occupies one address and yields its combined code point.
pub fn at(s: &str, index: u32) -> Option<u32> {
    let mut remaining = index;
    for c in s.chars() {
        if remaining == 0 {
            return Some(u32::from(c));
        }
        remaining -= 1;
    }
    None
}

// The unit read that String.charCodeAt lowers to (stdlib spec 15): the
// index counts UTF-16 code units, so each half of a surrogate pair
// carries its own address and the value is the unit, never the combined
// code point. An index past the last unit answers None, never a panic.
pub fn unit_at(s: &str, index: u32) -> Option<u32> {
    let mut remaining = index;
    for unit in s.encode_utf16() {
        if remaining == 0 {
            return Some(u32::from(unit));
        }
        remaining -= 1;
    }
    None
}

pub fn split(s: &str, separator: &str) -> Vec<String> {
    let source: Vec<u16> = s.encode_utf16().collect();
    let needle: Vec<u16> = separator.encode_utf16().collect();
    if needle.is_empty() {
        let mut out = Vec::new();
        for unit in source {
            out.push(String::from_utf16_lossy(&[unit]));
        }
        return out;
    }
    let mut out = Vec::new();
    let mut start = 0usize;
    let mut cursor = 0usize;
    while cursor + needle.len() <= source.len() {
        if &source[cursor..cursor + needle.len()] == needle {
            out.push(String::from_utf16_lossy(&source[start..cursor]));
            cursor += needle.len();
            start = cursor;
        } else {
            cursor += 1;
        }
    }
    out.push(String::from_utf16_lossy(&source[start..]));
    out
}

pub fn slice(s: &str, from: i32, to: i32) -> String {
    UString::u_string_slice(s, from, to)
}

pub fn to_code_points(s: &str) -> Vec<u32> {
    let mut out = Vec::new();
    for code in UString::u_string_to_code_points(s) {
        out.push(u32::try_from(code).unwrap_or(0));
    }
    out
}

pub fn from_code_point(code: u32) -> String {
    UString::u_string_from_code_point(i32::try_from(code).unwrap_or(0))
}

pub fn from_code_points(codes: &Vec<u32>) -> String {
    let mut inner = Vec::with_capacity(codes.len());
    for index in 0..codes.len() {
        inner.push(i32::try_from(codes[index]).unwrap_or(0));
    }
    UString::u_string_from_code_points(&mut inner)
}

// substring keeps i32 bounds for the same clamping reason as slice:
// negative bounds are part of the haxe substring rule.
pub fn substring(s: &str, from: i32, to: i32) -> String {
    let mut start = if from < 0 { 0u32 } else { u32::try_from(from).unwrap_or(0) };
    let mut end = if to < 0 { 0u32 } else { u32::try_from(to).unwrap_or(0) };
    if start > end {
        let tmp = start;
        start = end;
        end = tmp;
    }
    let byte_start = unit_index(s, start, true);
    let byte_end = unit_index(s, end, false);
    s[byte_start..byte_end].to_string()
}

pub fn substring_from(s: &str, from: i32) -> String {
    let start = if from < 0 { 0u32 } else { u32::try_from(from).unwrap_or(0) };
    s[unit_index(s, start, true)..].to_string()
}

// substr keeps i32 bounds like substring, and it addresses the same
// UTF-16 unit sequence: the position and the length count units, and
// the two unit bounds convert to byte boundaries through unit_index
// before the slice. A negative pos counts from the end of the unit
// sequence per the std rule. A negative len is unspecified in the
// std (std/String.hx), so this runtime returns the empty string,
// matching the JavaScript target, and features/08 rules the shared
// domain to non-negative len values.
pub fn substr(s: &str, pos: i32, len: Option<i32>) -> String {
    match len {
        Some(l) if l < 0 => return String::new(),
        _ => {}
    }
    let units = i64::try_from(s.encode_utf16().count()).unwrap_or(0);
    let start = if pos < 0 {
        let back = i64::from(pos).saturating_neg();
        if units > back { units - back } else { 0 }
    } else {
        if i64::from(pos) > units { units } else { i64::from(pos) }
    };
    let end = match len {
        None => units,
        Some(l) => {
            let raw = start + i64::from(l);
            if raw > units { units } else { raw }
        }
    };
    let byte_start = unit_index(s, u32::try_from(start).unwrap_or(0), true);
    let byte_end = unit_index(s, u32::try_from(end).unwrap_or(0), false);
    s[byte_start..byte_end].to_string()
}

// Haxe Std.parseFloat lowers here. The token must match the full decimal
// grammar after trimming the fixed whitespace set; any partial or
// nonfinite spelling yields NaN.
pub fn parse_f64(s: &str) -> f64 {
    let t = trim_fixed(s);
    if !valid_decimal_token(t.as_bytes()) {
        return f64::NAN;
    }
    // parse_f64 keeps the protocol f64 width even under the f32 build;
    // parse_f32 is the separate TiqianFloat-width edge.
    t.parse::<f64>().unwrap_or(f64::NAN)
}

// Binary32 edge of the same lowering for the float-precision=f32 lane.
pub fn parse_f32(s: &str) -> f32 {
    let t = trim_fixed(s);
    if !valid_decimal_token(t.as_bytes()) {
        return f32::NAN;
    }
    t.parse::<f32>().unwrap_or(f32::NAN)
}

// Haxe Std.parseInt lowers here: an optional sign, an optional 0x or 0X
// prefix, digits of the implied radix, and the i32 range gate; every
// other shape yields None.
pub fn parse_i32(s: &str) -> Option<i32> {
    let t = trim_fixed(s);
    let b = t.as_bytes();
    let mut i = 0;
    let negative = i < b.len() && b[i] == 0x2D;
    if i < b.len() && (b[i] == 0x2B || b[i] == 0x2D) {
        i += 1;
    }
    let hexadecimal = i + 1 < b.len() && b[i] == 0x30 && (b[i + 1] == 0x78 || b[i + 1] == 0x58);
    if hexadecimal {
        i += 2;
    }
    let start = i;
    while i < b.len() {
        let matched = if hexadecimal { b[i].is_ascii_hexdigit() } else { b[i].is_ascii_digit() };
        if !matched {
            break;
        }
        i += 1;
    }
    if i == start || i != b.len() {
        return None;
    }
    let radix = if hexadecimal { 16u32 } else { 10u32 };
    let magnitude = match u32::from_str_radix(&t[start..], radix) {
        Ok(value) => value,
        Err(_) => return None,
    };
    let signed = if negative { -i64::from(magnitude) } else { i64::from(magnitude) };
    i32::try_from(signed).ok()
}

// The whitespace set of the Haxe scanners: space plus the ASCII control
// range 9 through 13. Unicode whitespace beyond it stays in the token and
// fails validation.
fn trim_fixed(s: &str) -> &str {
    s.trim_matches(|c: char| c == \' \' || matches!(c, \'\\t\'..=\'\\r\'))
}

fn valid_decimal_token(b: &[u8]) -> bool {
    let mut i = 0;
    if i < b.len() && (b[i] == 0x2B || b[i] == 0x2D) {
        i += 1;
    }
    let mut digits = 0;
    while i < b.len() && b[i].is_ascii_digit() {
        i += 1;
        digits += 1;
    }
    if i < b.len() && b[i] == 0x2E {
        i += 1;
        while i < b.len() && b[i].is_ascii_digit() {
            i += 1;
            digits += 1;
        }
    } else if digits == 0 {
        return false;
    }
    if digits == 0 {
        return false;
    }
    if i < b.len() && (b[i] == 0x65 || b[i] == 0x45) {
        i += 1;
        if i < b.len() && (b[i] == 0x2B || b[i] == 0x2D) {
            i += 1;
        }
        let mut exponent_digits = 0;
        while i < b.len() && b[i].is_ascii_digit() {
            i += 1;
            exponent_digits += 1;
        }
        if exponent_digits == 0 {
            return false;
        }
    }
    i == b.len()
}

// UTF-16 unit boundary to byte boundary, the index space of the haxe
// substring and substr rules. A bound that falls inside a
// surrogate pair moves to the far side: `from` advances past the pair,
// `to` retreats before it, so a Rust slice never splits a pair; the
// subset only produces code-point-aligned bounds, where every target
// agrees.
fn unit_index(s: &str, unit: u32, round_up: bool) -> usize {
    let mut u: u32 = 0;
    for (b, c) in s.char_indices() {
        if u >= unit {
            return b;
        }
        let w = u32::try_from(c.len_utf16()).unwrap_or(0);
        if u + w > unit {
            return if round_up { b + c.len_utf8() } else { b };
        }
        u += w;
    }
    s.len()
}

// String.indexOf with a start position (stdlib spec 15): the start and
// the returned index both count UTF-16 code units, matching the tiqian
// ABI. A negative start is treated as 0 (Haxe/JS semantics); a start
// past the last unit, or one that lands mid-surrogate (rounded up to
// the next char), yields -1. The match index converts back to units so
// the caller sees the same index space as the no-start find() form.
pub fn find_from(s: &str, needle: &str, start: i32) -> i32 {
    let start_unit = if start < 0 { 0u32 } else { u32::try_from(start).unwrap_or(u32::MAX) };
    let byte_start = unit_index(s, start_unit, true);
    let rest = &s[byte_start..];
    match rest.find(needle) {
        Some(byte_rel) => {
            let unit = byte_to_unit(s, byte_start + byte_rel);
            i32::try_from(unit).unwrap_or(-1)
        }
        None => -1,
    }
}

fn byte_to_unit(s: &str, byte: usize) -> u32 {
    let mut units = 0u32;
    for (b, c) in s.char_indices() {
        if b >= byte {
            break;
        }
        units += u32::try_from(c.len_utf16()).unwrap_or(0);
    }
    units
}
';

    /**
        UString and UStr newtype definitions for the Rust target's unit-based
        string storage (docs/specs/stdlib/10-unicode-string-access.md).
        UString is the owned form, UStr the borrowed slice, matching
        String/&str. Both Deref to [u16], so Index, len and slicing come
        from the slice. This replaces the compiled runtime.UString unit
        struct: the resident walk is folded into the ABI adapters below.
    **/
    public static final USTRING_TYPE_SOURCE = '
// Haxe String storage: owned UTF-16 code units, the Rust target\'s
// native string type. UString is the owned form, UStr is the borrowed
// slice form, matching the String/&str relationship. Both Deref to
// [u16], so s[i] reads a u16 unit, s.len() returns the unit count,
// and s[a..b] yields a &[u16] slice; extra Index impls are not needed.
//
// Conversions to Rust String (UTF-8) are explicit and named:
//   to_utf8_lossy() -> String     (always succeeds, replaces unpaired surrogates)
//   to_utf8()       -> Option<String> (None on unpaired surrogates)

use std::fmt;
use std::ops::Deref;
use std::sync::Arc;

pub const USTRING_INLINE_CAP: usize = 10;

#[derive(Clone)]
enum UStringRepr {
    Inline { len: u8, buf: [u16; USTRING_INLINE_CAP] },
    Static(&\'static [u16]),
    Heap(Arc<[u16]>),
}

pub type UStringFault = String;

#[derive(Clone)]
pub struct UString(UStringRepr);

const _: () = assert!(std::mem::size_of::<UString>() == 24);

impl Default for UString {
    #[inline]
    fn default() -> Self {
        Self::new()
    }
}

impl PartialEq for UString {
    #[inline]
    fn eq(&self, other: &Self) -> bool {
        self.as_slice() == other.as_slice()
    }
}

impl Eq for UString {}

impl PartialOrd for UString {
    #[inline]
    fn partial_cmp(&self, other: &Self) -> Option<std::cmp::Ordering> {
        Some(self.cmp(other))
    }
}

impl Ord for UString {
    #[inline]
    fn cmp(&self, other: &Self) -> std::cmp::Ordering {
        self.as_slice().cmp(other.as_slice())
    }
}

impl std::hash::Hash for UString {
    #[inline]
    fn hash<H: std::hash::Hasher>(&self, state: &mut H) {
        self.as_slice().hash(state);
    }
}

#[derive(PartialEq, Eq, PartialOrd, Ord, Hash)]
#[repr(transparent)]
pub struct UStr([u16]);

impl UStr {
    /// The single unsafe core of the UTF-16 string view: reinterpret a
    /// &[u16] slice as &UStr with no copy, no allocation, no validity
    /// check. Every other &UStr construction funnels through here.
    ///
    /// # Safety
    /// UStr is #[repr(transparent)] over [u16], so both types share the
    /// same layout (a slice fat pointer: data address + unit count).
    /// The cast changes no bytes, the returned borrow has exactly the
    /// the lifetime of the input slice, and it aliases the same units. [u16]
    /// imposes no UTF-16 validity requirement, so empty slices, non-empty
    /// slices, and slices holding unpaired surrogate code units are all valid.
    /// This is the same layout argument std relies on for &str over [u8].
    #[inline]
    pub const fn from_slice(units: &[u16]) -> &UStr {
        unsafe { &*(units as *const [u16] as *const UStr) }
    }

    #[inline]
    pub fn new<S: AsRef<[u16]> + ?Sized>(s: &S) -> &UStr {
        Self::from_slice(s.as_ref())
    }

    #[inline]
    pub fn as_slice(&self) -> &[u16] {
        &self.0
    }

    pub fn to_ustring(&self) -> UString {
        UString::from_slice_units(&self.0)
    }

    pub fn to_utf8_lossy(&self) -> String {
        String::from_utf16_lossy(&self.0)
    }

    pub fn to_utf8(&self) -> Option<String> {
        String::from_utf16(&self.0).ok()
    }

    /// Unicode lowercase of the text (String.toLowerCase). Borrowed
    /// receivers (`&UStr`) and owned `UString` (through Deref) both reach
    /// here; the result is an owned Haxe String.
    pub fn to_lowercase(&self) -> UString {
        UString::from_str_utf16(&self.to_utf8_lossy().to_lowercase())
    }

    /// Unicode uppercase of the text (String.toUpperCase). Mirrors
    /// to_lowercase: borrowed receivers and owned UString (through
    /// Deref) both reach here; the result is an owned Haxe String.
    pub fn to_uppercase(&self) -> UString {
        UString::from_str_utf16(&self.to_utf8_lossy().to_uppercase())
    }

    /// The UTF-16 code units as an iterator (String.encodeUtf16). Mirrors
    /// the UString inherent method so `&UStr` receivers resolve too. Items
    /// are owned `u16`, matching the std String encode_utf16 item type.
    pub fn encode_utf16(&self) -> std::iter::Copied<std::slice::Iter<\'_, u16>> {
        self.0.iter().copied()
    }

    /// Trim Unicode whitespace from both ends (String.trim). Borrowed
    /// receivers and owned UString (through Deref) both reach here; the
    /// result is an owned Haxe String. The u16 domain needs its own
    /// whitespace table because char::from_u32 rejects surrogate code units.
    pub fn trim(&self) -> UString {
        let units = self.as_slice();
        let is_ws = |u: u16| -> bool {
            matches!(u, 0x09..=0x0D | 0x20 | 0x85 | 0xA0 | 0x1680
                | 0x2000..=0x200A | 0x2028 | 0x2029 | 0x202F | 0x205F
                | 0x3000 | 0xFEFF)
        };
        let mut start = 0;
        let mut end = units.len();
        while start < end && is_ws(units[start]) {
            start += 1;
        }
        while end > start && is_ws(units[end - 1]) {
            end -= 1;
        }
        UString::from_slice_units(&units[start..end])
    }

    /// Index of the last occurrence of needle in the unit domain
    /// (String.lastIndexOf). The scanner walks back over the haystack;
    /// starts_with keeps the comparison off a bare slice ==, which the
    /// emission pipeline rewrites (PIT-105).
    pub fn rfind(&self, needle: &UStr) -> Option<usize> {
        let hay = self.as_slice();
        let nee = needle.as_slice();
        if nee.len() > hay.len() {
            return None;
        }
        if nee.is_empty() {
            return Some(hay.len());
        }
        let mut i = hay.len() - nee.len();
        loop {
            if hay[i..].starts_with(nee) {
                return Some(i);
            }
            if i == 0 {
                return None;
            }
            i -= 1;
        }
    }

    /// UTF-8 bytes of the text for byte-oriented sinks such as file
    /// writes; unpaired surrogates degrade exactly like to_utf8_lossy.
    pub fn as_bytes(&self) -> Vec<u8> {
        self.to_utf8_lossy().into_bytes()
    }
}

impl UString {
    #[inline]
    pub const fn new() -> UString {
        UString(UStringRepr::Inline { len: 0, buf: [0u16; USTRING_INLINE_CAP] })
    }

    #[inline]
    pub const fn from_static(units: &\'static [u16]) -> UString {
        UString(UStringRepr::Static(units))
    }

    #[inline]
    pub fn as_slice(&self) -> &[u16] {
        match &self.0 {
            UStringRepr::Inline { len, buf } => &buf[..*len as usize],
            UStringRepr::Static(units) => units,
            UStringRepr::Heap(arc) => arc,
        }
    }

    #[inline]
    pub fn from_slice_units(units: &[u16]) -> UString {
        if units.len() <= USTRING_INLINE_CAP {
            let mut buf = [0u16; USTRING_INLINE_CAP];
            buf[..units.len()].copy_from_slice(units);
            UString(UStringRepr::Inline { len: units.len() as u8, buf })
        } else {
            UString(UStringRepr::Heap(Arc::from(units)))
        }
    }

    #[inline]
    pub fn from_utf16_vec(units: Vec<u16>) -> UString {
        if units.len() <= USTRING_INLINE_CAP {
            let mut buf = [0u16; USTRING_INLINE_CAP];
            buf[..units.len()].copy_from_slice(&units);
            UString(UStringRepr::Inline { len: units.len() as u8, buf })
        } else {
            UString(UStringRepr::Heap(Arc::from(units)))
        }
    }

    #[inline]
    pub fn from_str_utf16(s: &str) -> UString {
        if s.is_ascii() {
            let bytes = s.as_bytes();
            if bytes.len() <= USTRING_INLINE_CAP {
                let mut buf = [0u16; USTRING_INLINE_CAP];
                let mut i = 0usize;
                while i < bytes.len() {
                    buf[i] = bytes[i] as u16;
                    i += 1;
                }
                return UString(UStringRepr::Inline { len: bytes.len() as u8, buf });
            }
            struct AsciiUtf16<\'a> {
                bytes: std::slice::Iter<\'a, u8>,
            }
            impl<\'a> Iterator for AsciiUtf16<\'a> {
                type Item = u16;
                #[inline]
                fn next(&mut self) -> Option<u16> {
                    match self.bytes.next() {
                        Some(&b) => Some(b as u16),
                        None => None,
                    }
                }
                #[inline]
                fn size_hint(&self) -> (usize, Option<usize>) {
                    let len = self.bytes.len();
                    (len, Some(len))
                }
            }
            impl<\'a> ExactSizeIterator for AsciiUtf16<\'a> {}
            return UString(UStringRepr::Heap(Arc::<[u16]>::from_iter(AsciiUtf16 {
                bytes: bytes.iter(),
            })));
        }
        let mut buf = [0u16; USTRING_INLINE_CAP];
        let mut len = 0usize;
        let mut iter = s.encode_utf16();
        while let Some(u) = iter.next() {
            if len < USTRING_INLINE_CAP {
                buf[len] = u;
                len += 1;
            } else {
                let mut vec = Vec::with_capacity(len + 1 + s.len());
                vec.extend_from_slice(&buf[..len]);
                vec.push(u);
                vec.extend(iter);
                return UString(UStringRepr::Heap(Arc::from(vec)));
            }
        }
        UString(UStringRepr::Inline { len: len as u8, buf })
    }

    #[inline]
    pub fn as_ustr(&self) -> &UStr {
        UStr::from_slice(self.as_slice())
    }

    pub fn to_utf8_lossy(&self) -> String {
        String::from_utf16_lossy(self.as_slice())
    }

    pub fn to_utf8(&self) -> Option<String> {
        String::from_utf16(self.as_slice()).ok()
    }

    fn append_units(&mut self, rhs: &[u16]) {
        if rhs.is_empty() {
            return;
        }
        match &mut self.0 {
            UStringRepr::Inline { len, buf } => {
                let cur = *len as usize;
                let total = cur + rhs.len();
                if total <= USTRING_INLINE_CAP {
                    buf[cur..total].copy_from_slice(rhs);
                    *len = total as u8;
                } else {
                    let mut vec = Vec::with_capacity(total);
                    vec.extend_from_slice(&buf[..cur]);
                    vec.extend_from_slice(rhs);
                    self.0 = UStringRepr::Heap(Arc::from(vec));
                }
            }
            UStringRepr::Static(units) => {
                let mut vec = Vec::with_capacity(units.len() + rhs.len());
                vec.extend_from_slice(units);
                vec.extend_from_slice(rhs);
                self.0 = UStringRepr::Heap(Arc::from(vec));
            }
            UStringRepr::Heap(arc) => {
                // Keep UString at 24 bytes (Send + Sync, zero unsafe) with immutable
                // Arc<[u16]> storage. Reallocates on Heap +=; hot concatenation loops
                // lower to std String builders instead.
                let mut vec = Vec::with_capacity(arc.len() + rhs.len());
                vec.extend_from_slice(arc);
                vec.extend_from_slice(rhs);
                *arc = Arc::from(vec);
            }
        }
    }
}

impl UString {
    /// UTF-16 units to an owned Haxe String, rejecting an unpaired
    /// surrogate the same way String::from_utf16 does (the Err payload is
    /// the unit index of the unpaired lead). (StringBufferFromUtf16)
    pub fn from_utf16(units: &[u16]) -> Result<UString, usize> {
        match String::from_utf16(units) {
            Ok(_) => Ok(UString::from_slice_units(units)),
            Err(_) => {
                // The declared Err payload is the unit index of the first
                // unpaired surrogate; String::from_utf16 wraps that detail
                // in FromUtf16Error, so rescan here to recover the index.
                let mut i = 0;
                while i < units.len() {
                    let u = units[i];
                    if u >= 0xD800 && u < 0xDC00 {
                        if i + 1 < units.len() && units[i + 1] >= 0xDC00 && units[i + 1] < 0xE000 {
                            i += 2;
                            continue;
                        }
                        return Err(i);
                    }
                    if u >= 0xDC00 && u < 0xE000 {
                        return Err(i);
                    }
                    i += 1;
                }
                Err(units.len())
            }
        }
    }
}

impl From<&str> for UString {
    #[inline]
    fn from(s: &str) -> UString {
        UString::from_str_utf16(s)
    }
}

impl From<&UStr> for UString {
    #[inline]
    fn from(s: &UStr) -> UString {
        UString::from_slice_units(s.as_slice())
    }
}

impl From<&String> for UString {
    #[inline]
    fn from(s: &String) -> UString {
        UString::from(s.as_str())
    }
}

impl Deref for UString {
    type Target = UStr;
    #[inline]
    fn deref(&self) -> &UStr {
        UStr::from_slice(self.as_slice())
    }
}

impl Deref for UStr {
    type Target = [u16];
    #[inline]
    fn deref(&self) -> &[u16] {
        self.as_slice()
    }
}

// Cross-form comparisons: business code compares a borrowed view with an
// owned value (and vice versa) in char and prefix checks; the same unit
// slice decides both directions.
impl PartialOrd<UString> for UStr {
    fn partial_cmp(&self, other: &UString) -> Option<std::cmp::Ordering> { self.as_slice().partial_cmp(other.as_slice()) }
}

impl PartialOrd<UStr> for UString {
    fn partial_cmp(&self, other: &UStr) -> Option<std::cmp::Ordering> { self.as_slice().partial_cmp(other.as_slice()) }
}

impl fmt::Display for UString {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        write!(f, "{}", String::from_utf16_lossy(self.as_slice()))
    }
}

impl fmt::Debug for UString {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        write!(f, "UString({:?})", String::from_utf16_lossy(self.as_slice()))
    }
}

impl fmt::Display for UStr {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        write!(f, "{}", String::from_utf16_lossy(&self.0))
    }
}

impl fmt::Debug for UStr {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        write!(f, "UStr({:?})", String::from_utf16_lossy(&self.0))
    }
}

impl PartialEq<UString> for &UStr {
    fn eq(&self, other: &UString) -> bool {
        self.as_slice() == other.as_slice()
    }
}

impl PartialEq<&UString> for UString {
    fn eq(&self, other: &&UString) -> bool {
        self.as_slice() == other.as_slice()
    }
}

impl PartialEq<UString> for &UString {
    fn eq(&self, other: &UString) -> bool {
        self.as_slice() == other.as_slice()
    }
}

impl PartialEq<&UStr> for UString {
    fn eq(&self, other: &&UStr) -> bool {
        self.as_slice() == other.as_slice()
    }
}

// Resident ABI wrappers (i32 domain) for internal runtime callers
// that compile through the std.UStringRT resident path.
impl UString {
    pub fn u_string_count(s: &UStr) -> i32 {
        i32::try_from(count(s)).unwrap_or(0)
    }
    pub fn u_string_at(s: &UStr, index: i32) -> Option<i32> {
        match at(s, u32::try_from(index).unwrap_or(0)) {
            Some(v) => Some(i32::try_from(v).unwrap_or(0)),
            None => None,
        }
    }
    pub fn u_string_slice(s: &UStr, from: i32, to: i32) -> UString {
        slice(s, from, to)
    }
    pub fn u_string_to_code_points(s: &UStr) -> Vec<i32> {
        let source = to_code_points(s);
        let mut out = Vec::with_capacity(source.len());
        let mut i = 0usize;
        while i < source.len() {
            out.push(i32::try_from(source[i]).unwrap_or(0));
            i += 1;
        }
        out
    }
    pub fn u_string_from_code_point(code: i32) -> UString {
        from_code_point(u32::try_from(code).unwrap_or(0))
    }
    pub fn u_string_from_code_points(codes: &Vec<i32>) -> UString {
        let mut inner = Vec::with_capacity(codes.len());
        for v in codes {
            inner.push(u32::try_from(*v).unwrap_or(0));
        }
        from_code_points(&inner)
    }
}

impl UString {
    /// The UTF-16 code units of this string. UString stores units natively,
    /// so this is the slice itself, with no re-encoding. (String.encodeUtf16)
    /// Items are owned `u16`, matching the std String encode_utf16 item type.
    pub fn encode_utf16(&self) -> std::iter::Copied<std::slice::Iter<\'_, u16>> {
        self.as_slice().iter().copied()
    }

    /// Number of Unicode scalar values in `s` as `i32`.
    #[inline]
    pub fn count(s: &UStr) -> i32 {
        count(s) as i32
    }

    /// Slice of `s` from scalar index `from` to `to` as `UString`.
    #[inline]
    pub fn slice(s: &UStr, from: i32, to: i32) -> UString {
        slice(s, from, to)
    }

    pub fn from_code_point(code: i32) -> Result<String, UStringFault> {
        let cu = u32::try_from(code).map_err(|_| "Invalid Unicode code point".to_string())?;
        let ch = char::from_u32(cu).ok_or_else(|| "Invalid Unicode code point".to_string())?;
        Ok(ch.to_string())
    }

    pub fn at(s: &UStr, index: i32) -> i32 {
        if index < 0 {
            return 0;
        }
        s.as_slice().get(index as usize).copied().map(|u| u as i32).unwrap_or(0)
    }
}

// String append (Haxe String += operand) accepts a borrowed Haxe string,
// a borrowed Rust str, and an owned std String.
impl std::ops::AddAssign<&UStr> for UString {
    fn add_assign(&mut self, rhs: &UStr) {
        self.append_units(rhs.as_slice());
    }
}
impl std::ops::AddAssign<&str> for UString {
    fn add_assign(&mut self, rhs: &str) {
        if rhs.is_empty() {
            return;
        }
        if let UStringRepr::Inline { len, buf } = &mut self.0 {
            let cur = *len as usize;
            let mut next = cur;
            let mut iter = rhs.encode_utf16();
            while let Some(u) = iter.next() {
                if next < USTRING_INLINE_CAP {
                    buf[next] = u;
                    next += 1;
                } else {
                    let mut vec = Vec::with_capacity(next + 1 + rhs.len());
                    vec.extend_from_slice(&buf[..next]);
                    vec.push(u);
                    vec.extend(iter);
                    self.0 = UStringRepr::Heap(Arc::from(vec));
                    return;
                }
            }
            *len = next as u8;
        } else if let UStringRepr::Static(units) = &self.0 {
            let mut vec = Vec::with_capacity(units.len() + rhs.len());
            vec.extend_from_slice(units);
            vec.extend(rhs.encode_utf16());
            self.0 = UStringRepr::Heap(Arc::from(vec));
        } else if let UStringRepr::Heap(arc) = &mut self.0 {
            let mut vec = Vec::with_capacity(arc.len() + rhs.len());
            vec.extend_from_slice(arc);
            vec.extend(rhs.encode_utf16());
            *arc = Arc::from(vec);
        }
    }
}
impl std::ops::AddAssign<&UString> for UString {
    fn add_assign(&mut self, rhs: &UString) {
        self.append_units(rhs.as_slice());
    }
}
impl std::ops::AddAssign<&String> for UString {
    fn add_assign(&mut self, rhs: &String) {
        *self += rhs.as_str();
    }
}
impl std::ops::AddAssign<String> for UString {
    fn add_assign(&mut self, rhs: String) {
        *self += rhs.as_str();
    }
}

// Cross-type comparison: a Haxe string compares against Rust str/String by
// UTF-16 unit sequence, the same order the unit-based storage defines.
impl PartialEq<UString> for UStr {
    fn eq(&self, other: &UString) -> bool {
        self.as_slice() == other.as_slice()
    }
}
impl PartialEq<UStr> for UString {
    fn eq(&self, other: &UStr) -> bool {
        self.as_slice() == other.as_slice()
    }
}
impl PartialEq<str> for UStr {
    fn eq(&self, other: &str) -> bool {
        self.0.iter().copied().eq(other.encode_utf16())
    }
}
impl PartialEq<UStr> for str {
    fn eq(&self, other: &UStr) -> bool {
        other == self
    }
}
impl PartialEq<String> for UStr {
    fn eq(&self, other: &String) -> bool {
        self == other.as_str()
    }
}
impl PartialEq<UStr> for String {
    fn eq(&self, other: &UStr) -> bool {
        other == self.as_str()
    }
}
';

    /**
        Business ABI adapters over UString/UStr: Int arguments arrive
        unsigned (u32) and results return u32. This is the unit-based
        rewrite of the original u_string adapters. slice, substring,
        and substr keep i32 bounds because negative bounds are part of
        their clamping rule.
    **/
    public static final USTRING_ABI_SOURCE_NEW = '
// Business ABI adapters: Int arguments arrive unsigned (u32), results
// return u32. slice, substring, and substr keep i32 bounds because
// negative bounds are part of their clamping rule.

pub fn count(s: &UStr) -> u32 {
    let mut i = 0u32;
    let units = s.as_slice();
    let mut pos = 0;
    while pos < units.len() {
        i += 1;
        let cu = units[pos] as u32;
        if cu >= 0xD800 && cu < 0xDC00 && pos + 1 < units.len() {
            let lo = units[pos + 1] as u32;
            if lo >= 0xDC00 && lo < 0xE000 {
                pos += 2;
                continue;
            }
        }
        pos += 1;
    }
    i
}

// The String.length member counts UTF-16 code units on every target
// (stdlib/15). With UStr storage in units, this is the slice length.
pub fn unit_count(s: &UStr) -> u32 {
    u32::try_from(s.as_slice().len()).unwrap_or(0)
}

// The single UTF-16 unit at `index` read from a precomputed unit vector,
// the O(1) form of String.charCodeAt.
pub fn unit_at_from(units: &[u16], index: u32) -> Option<u32> {
    match units.get(usize::try_from(index).unwrap_or(0)) {
        Some(u) => Some(u32::from(*u)),
        None => None,
    }
}

// The single UTF-16 unit at `index` as an owned one-unit UString, the
// O(1) form of String.charAt; an out-of-range index yields the empty
// string, matching charAt past the end.
pub fn char_at_from(units: &[u16], index: u32) -> UString {
    let i = usize::try_from(index).unwrap_or(0);
    if i < units.len() {
        UString::from_slice_units(&units[i..i + 1])
    } else {
        UString::new()
    }
}

// The code-point read that std.UString.at lowers to: the index counts
// characters and the value is one code point, so a surrogate pair
// occupies one address and yields its combined code point.
pub fn at(s: &UStr, index: u32) -> Option<u32> {
    let mut remaining = index;
    let units = s.as_slice();
    let mut pos = 0;
    while pos < units.len() {
        if remaining == 0 {
            let cu = units[pos] as u32;
            if cu >= 0xD800 && cu < 0xDC00 && pos + 1 < units.len() {
                let lo = units[pos + 1] as u32;
                if lo >= 0xDC00 && lo < 0xE000 {
                    return Some(((cu - 0xD800) << 10 | (lo - 0xDC00)) + 0x10000);
                }
            }
            return Some(cu);
        }
        remaining -= 1;
        let cu = units[pos] as u32;
        if cu >= 0xD800 && cu < 0xDC00 && pos + 1 < units.len() {
            let lo = units[pos + 1] as u32;
            if lo >= 0xDC00 && lo < 0xE000 {
                pos += 2;
                continue;
            }
        }
        pos += 1;
    }
    None
}

// The unit read that String.charCodeAt lowers to (stdlib spec 15): the
// index counts UTF-16 code units, so each half of a surrogate pair
// carries its own address and the value is the unit, never the combined
// code point.
pub fn unit_at(s: &UStr, index: u32) -> Option<u32> {
    match s.as_slice().get(usize::try_from(index).unwrap_or(0)) {
        Some(u) => Some(u32::from(*u)),
        None => None,
    }
}

pub fn split(s: &UStr, separator: &UStr) -> Vec<UString> {
    let source = s.as_slice();
    let needle = separator.as_slice();
    if needle.is_empty() {
        let mut out = Vec::new();
        for unit in source {
            out.push(UString::from_slice_units(&[*unit]));
        }
        return out;
    }
    let mut out = Vec::new();
    let mut start = 0usize;
    let mut cursor = 0usize;
    while cursor + needle.len() <= source.len() {
        if &source[cursor..cursor + needle.len()] == needle {
            out.push(UString::from_slice_units(&source[start..cursor]));
            cursor += needle.len();
            start = cursor;
        } else {
            cursor += 1;
        }
    }
    out.push(UString::from_slice_units(&source[start..]));
    out
}

pub fn slice(s: &UStr, from: i32, to: i32) -> UString {
    let total = count(s);
    let mut start = if from < 0 { 0u32 } else { u32::try_from(from).unwrap_or(0) };
    if start > total {
        start = total;
    }
    let mut stop = u32::try_from(to).unwrap_or(0);
    if stop > total {
        stop = total;
    }
    if to < 0 {
        stop = 0u32;
    }
    if start >= stop {
        return UString::new();
    }
    let mut ordinal = 0u32;
    let mut start_cursor = 0usize;
    let mut cursor = 0usize;
    let units = s.as_slice();
    while ordinal < stop {
        if ordinal == start {
            start_cursor = cursor;
        }
        ordinal += 1;
        let cu = units[cursor] as u32;
        if cu >= 0xD800 && cu < 0xDC00 && cursor + 1 < units.len() {
            let lo = units[cursor + 1] as u32;
            if lo >= 0xDC00 && lo < 0xE000 {
                cursor += 2;
                continue;
            }
        }
        cursor += 1;
    }
    UString::from_slice_units(&s.as_slice()[start_cursor..cursor])
}

pub fn to_code_points(s: &UStr) -> Vec<u32> {
    let mut out = Vec::new();
    let units = s.as_slice();
    let mut pos = 0;
    while pos < units.len() {
        let cu = units[pos] as u32;
        if cu >= 0xD800 && cu < 0xDC00 && pos + 1 < units.len() {
            let lo = units[pos + 1] as u32;
            if lo >= 0xDC00 && lo < 0xE000 {
                out.push(((cu - 0xD800) << 10 | (lo - 0xDC00)) + 0x10000);
                pos += 2;
                continue;
            }
        }
        out.push(cu);
        pos += 1;
    }
    out
}

/// Raw UTF-16 units to an owned Haxe String, with no validity check: a
/// lone surrogate stays an unpaired unit, exactly as Haxe/JS strings
/// carry it. (UStringFromUnits)
pub fn from_units(units: &[u16]) -> UString {
    UString::from_slice_units(units)
}

pub fn from_code_point(code: u32) -> UString {
    if code <= 0xFFFF {
        UString::from_slice_units(&[code as u16])
    } else if code <= 0x10FFFF {
        let adjusted = code - 0x10000;
        UString::from_slice_units(&[(0xD800 | (adjusted >> 10)) as u16, (0xDC00 | (adjusted & 0x3FF)) as u16])
    } else {
        UString::from_slice_units(&[0x003F]) // replacement character
    }
}

pub fn from_code_points(codes: &Vec<u32>) -> UString {
    if codes.len() <= USTRING_INLINE_CAP / 2 {
        let mut buf = [0u16; USTRING_INLINE_CAP];
        let mut len = 0usize;
        for code in codes {
            if *code <= 0xFFFF {
                buf[len] = *code as u16;
                len += 1;
            } else if *code <= 0x10FFFF {
                let adjusted = code - 0x10000;
                buf[len] = (0xD800 | (adjusted >> 10)) as u16;
                buf[len + 1] = (0xDC00 | (adjusted & 0x3FF)) as u16;
                len += 2;
            } else {
                buf[len] = 0x003F;
                len += 1;
            }
        }
        return UString::from_slice_units(&buf[..len]);
    }
    let mut units = Vec::with_capacity(codes.len());
    for code in codes {
        if *code <= 0xFFFF {
            units.push(*code as u16);
        } else if *code <= 0x10FFFF {
            let adjusted = code - 0x10000;
            units.push((0xD800 | (adjusted >> 10)) as u16);
            units.push((0xDC00 | (adjusted & 0x3FF)) as u16);
        } else {
            units.push(0x003F);
        }
    }
    UString::from_utf16_vec(units)
}

// substring keeps i32 bounds for the same clamping reason as slice:
// negative bounds are part of the haxe substring rule.
pub fn substring(s: &UStr, from: i32, to: i32) -> UString {
    let units = s.as_slice();
    let len = units.len() as u32;
    let mut start = if from < 0 { 0u32 } else { u32::try_from(from).unwrap_or(0) };
    let mut end = if to < 0 { 0u32 } else { u32::try_from(to).unwrap_or(0) };
    if start > end {
        let tmp = start;
        start = end;
        end = tmp;
    }
    if start >= len {
        return UString::new();
    }
    if end > len {
        end = len;
    }
    UString::from_slice_units(&units[start as usize..end as usize])
}

pub fn substring_from(s: &UStr, from: i32) -> UString {
    let units = s.as_slice();
    let start = if from < 0 { 0u32 } else { u32::try_from(from).unwrap_or(0) };
    if start as usize >= units.len() {
        return UString::new();
    }
    UString::from_slice_units(&units[start as usize..])
}

// substr: pos and len count units per the std rule.
// A negative pos counts from the end; a negative len returns empty.
pub fn substr(s: &UStr, pos: i32, len: Option<i32>) -> UString {
    match len {
        Some(l) if l < 0 => return UString::new(),
        _ => {}
    }
    let units = s.as_slice();
    let total = i64::try_from(units.len()).unwrap_or(0);
    let start = if pos < 0 {
        let back = i64::from(pos).saturating_neg();
        if total > back { total - back } else { 0 }
    } else {
        if i64::from(pos) > total { total } else { i64::from(pos) }
    };
    let end = match len {
        None => total,
        Some(l) => {
            let raw = start + i64::from(l);
            if raw > total { total } else { raw }
        }
    };
    if start >= end {
        return UString::new();
    }
    UString::from_slice_units(&units[start as usize..end as usize])
}

// Haxe Std.parseFloat lowers here.
pub fn parse_f64(s: &UStr) -> f64 {
    let t = s.to_utf8_lossy();
    let t2 = trim_fixed(&t);
    if !valid_decimal_token(t2.as_bytes()) {
        return f64::NAN;
    }
    // parse_f64 keeps the protocol f64 width even under the f32 build;
    // parse_f32 is the separate TiqianFloat-width edge.
    t2.parse::<f64>().unwrap_or(f64::NAN)
}

pub fn parse_f32(s: &UStr) -> f32 {
    let t = s.to_utf8_lossy();
    let t2 = trim_fixed(&t);
    if !valid_decimal_token(t2.as_bytes()) {
        return f32::NAN;
    }
    t2.parse::<f32>().unwrap_or(f32::NAN)
}

// Haxe Std.parseInt lowers here.
pub fn parse_i32(s: &UStr) -> Option<i32> {
    let t = s.to_utf8_lossy();
    let t2 = trim_fixed(&t);
    let b = t2.as_bytes();
    let mut i = 0;
    let negative = i < b.len() && b[i] == 0x2D;
    if i < b.len() && (b[i] == 0x2B || b[i] == 0x2D) {
        i += 1;
    }
    let hexadecimal = i + 1 < b.len() && b[i] == 0x30 && (b[i + 1] == 0x78 || b[i + 1] == 0x58);
    if hexadecimal {
        i += 2;
    }
    let start = i;
    while i < b.len() {
        let matched = if hexadecimal { b[i].is_ascii_hexdigit() } else { b[i].is_ascii_digit() };
        if !matched {
            break;
        }
        i += 1;
    }
    if i == start || i != b.len() {
        return None;
    }
    let radix = if hexadecimal { 16u32 } else { 10u32 };
    let magnitude = match u32::from_str_radix(&t2[start..], radix) {
        Ok(value) => value,
        Err(_) => return None,
    };
    let signed = if negative { -i64::from(magnitude) } else { i64::from(magnitude) };
    i32::try_from(signed).ok()
}

// std.Process.args() lowers here (stdlib/17): the host arguments after
// the program name, each as a UString, collected with an index loop.
pub fn args_from_host() -> Vec<UString> {
    let mut raw = std::env::args();
    raw.next();
    let mut out = Vec::new();
    while let Some(argument) = raw.next() {
        out.push(UString::from(argument.as_str()));
    }
    out
}

// The whitespace set of the Haxe scanners.
fn trim_fixed(s: &str) -> &str {
    s.trim_matches(|c: char| c == \' \' || matches!(c, \'\\t\'..=\'\\r\'))
}

fn valid_decimal_token(b: &[u8]) -> bool {
    let mut i = 0;
    if i < b.len() && (b[i] == 0x2B || b[i] == 0x2D) {
        i += 1;
    }
    let mut digits = 0;
    while i < b.len() && b[i].is_ascii_digit() {
        i += 1;
        digits += 1;
    }
    if i < b.len() && b[i] == 0x2E {
        i += 1;
        while i < b.len() && b[i].is_ascii_digit() {
            i += 1;
            digits += 1;
        }
    } else if digits == 0 {
        return false;
    }
    if digits == 0 {
        return false;
    }
    if i < b.len() && (b[i] == 0x65 || b[i] == 0x45) {
        i += 1;
        if i < b.len() && (b[i] == 0x2B || b[i] == 0x2D) {
            i += 1;
        }
        let mut exponent_digits = 0;
        while i < b.len() && b[i].is_ascii_digit() {
            i += 1;
            exponent_digits += 1;
        }
        if exponent_digits == 0 {
            return false;
        }
    }
    i == b.len()
}

// String.indexOf with a start position (stdlib spec 15): the start and
// the returned index both count UTF-16 code units.
pub fn find_from(s: &UStr, needle: &UStr, start: i32) -> i32 {
    let units = s.as_slice();
    let n = needle.as_slice();
    let start_unit = if start < 0 { 0u32 } else { u32::try_from(start).unwrap_or(u32::MAX) };
    let begin = usize::try_from(start_unit).unwrap_or(units.len());
    if begin >= units.len() {
        return -1;
    }
    let rest = &units[begin..];
    // naive search
    if n.is_empty() {
        return i32::try_from(start_unit).unwrap_or(-1);
    }
    if rest.len() >= n.len() {
        for i in 0..=(rest.len() - n.len()) {
            if &rest[i..i + n.len()] == n {
                return i32::try_from(u32::try_from(begin + i).unwrap_or(0)).unwrap_or(-1);
            }
        }
    }
    -1
}

#[cfg(test)]
mod ustr_safety_tests {
    use super::*;
    use std::mem::{align_of, size_of};

    #[test]
    fn from_slice_is_zero_copy() {
        let units = [0x68u16, 0x69u16, 0x21u16];
        let slice: &[u16] = &units;
        let view = UStr::from_slice(slice);
        assert_eq!(view.as_slice().as_ptr(), slice.as_ptr());
        assert_eq!(view.as_slice().len(), slice.len());
    }

    #[test]
    fn layout_matches_u16_slice_fat_pointer() {
        assert_eq!(size_of::<&UStr>(), size_of::<&[u16]>());
        assert_eq!(align_of::<&UStr>(), align_of::<&[u16]>());
    }

    #[test]
    fn empty_slice_roundtrips() {
        let empty = UStr::from_slice(&[]);
        assert!(empty.as_slice().is_empty());
        assert_eq!(empty.to_ustring(), UString::new());
    }

    #[test]
    fn surrogate_pair_roundtrips_through_utf8() {
        // U+1F600 GRINNING FACE = surrogate pair D83D DE00 (UTF-8 F0 9F 98 80).
        let units = [0xD83Du16, 0xDE00u16];
        let view = UStr::from_slice(&units);
        assert_eq!(view.as_slice(), &units[..]);
        assert_eq!(view.to_utf8().as_deref(), Some("\u{1F600}"));
    }

    #[test]
    fn const_static_survives_the_whole_program() {
        const KEY: &UStr = UStr::from_slice(&[0x41u16, 0x42u16]);
        assert_eq!(KEY.as_slice(), &[0x41, 0x42]);
    }

    #[test]
    fn new_and_from_slice_agree() {
        let units = [0x66u16, 0x69u16, 0x6cu16, 0x65u16];
        assert_eq!(UStr::new(&units), UStr::from_slice(&units));
    }

    #[test]
    fn ustring_size_and_send_sync() {
        fn assert_send_sync<T: Send + Sync>() {}
        assert_send_sync::<UString>();
        assert_eq!(size_of::<UString>(), 24);
    }

    #[test]
    fn ustring_inline_and_heap_roundtrip_eq_ord_hash() {
        use std::collections::hash_map::DefaultHasher;
        use std::hash::{Hash, Hasher};

        fn hash_of<T: Hash>(value: &T) -> u64 {
            let mut h = DefaultHasher::new();
            value.hash(&mut h);
            h.finish()
        }

        let cases = [0usize, 1, 10, 11, 100];
        for n in cases {
            let mut units: Vec<u16> = Vec::with_capacity(n);
            for i in 0..n {
                units.push(0x41u16 + (i as u16 % 26));
            }
            let s = from_units(&units);
            assert_eq!(s.as_slice(), &units[..]);
            assert_eq!(s.len(), n);
            assert_eq!(s.to_ustring(), s);
            assert_eq!(hash_of(&s), hash_of(&s.as_ustr()));

            let cloned = s.clone();
            assert_eq!(cloned, s);
            if n > USTRING_INLINE_CAP {
                assert_eq!(cloned.as_slice().as_ptr(), s.as_slice().as_ptr());
            }

            let utf8: String = String::from_utf16(&units).unwrap_or_default();
            let from_str_val = UString::from(utf8.as_str());
            assert_eq!(from_str_val, s);
            assert_eq!(from_str_val.as_ustr(), utf8.as_str());
            assert_eq!(hash_of(&from_str_val), hash_of(&s));
        }

        let mut a = UString::from("12345678");
        a += "90";
        assert_eq!(a.len(), 10);
        assert!(matches!(a.0, UStringRepr::Inline { .. }));
        a += "!";
        assert_eq!(a.len(), 11);
        assert!(matches!(a.0, UStringRepr::Heap(_)));
        assert_eq!(a.to_utf8_lossy(), "1234567890!");

        let mut b = UString::from("12345678");
        b += UString::from("90!").as_ustr();
        assert_eq!(a, b);
        assert_eq!(a.cmp(&UString::from("1234567890")), std::cmp::Ordering::Greater);
        assert_eq!(UString::from("abc").cmp(&UString::from("abcdefghijk")), std::cmp::Ordering::Less);
    }

    #[test]
    fn ustring_static_repr_safety_and_growth() {
        use std::collections::hash_map::DefaultHasher;
        use std::hash::{Hash, Hasher};

        fn hash_of<T: Hash>(value: &T) -> u64 {
            let mut h = DefaultHasher::new();
            value.hash(&mut h);
            h.finish()
        }

        const UNITS: &[u16] = &[
            0x0048, 0x0065, 0x006C, 0x006C, 0x006F, 0x0057, 0x006F, 0x0072,
            0x006C, 0x0064, 0x0021, 0x0021,
        ];
        let s = UString::from_static(UNITS);
        assert!(matches!(s.0, UStringRepr::Static(_)));
        let cloned = s.clone();
        assert!(matches!(cloned.0, UStringRepr::Static(_)));
        let owned = UString::from("HelloWorld!!");
        assert_eq!(s, owned);
        assert_eq!(s.cmp(&owned), std::cmp::Ordering::Equal);
        assert_eq!(hash_of(&s), hash_of(&owned));
        assert_eq!(s.to_utf8_lossy(), "HelloWorld!!");

        let mut grown = s;
        grown += "++";
        assert!(matches!(grown.0, UStringRepr::Heap(_)));
        assert_eq!(grown.to_utf8_lossy(), "HelloWorld!!++");
        assert_eq!(cloned.to_utf8_lossy(), "HelloWorld!!");

        let mut grown_units = UString::from_static(UNITS);
        grown_units += UString::from("??").as_ustr();
        assert!(matches!(grown_units.0, UStringRepr::Heap(_)));
        assert_eq!(grown_units.to_utf8_lossy(), "HelloWorld!!??");
    }

    #[test]
    fn ustring_surrogates_and_slicing() {
        let emoji = from_code_point(0x1F600);
        assert_eq!(emoji.len(), 2);
        assert_eq!(emoji.to_utf8(), Some("\u{1F600}".to_string()));
        assert_eq!(count(emoji.as_ustr()), 1);

        let long = UString::from("abcdefghijklmno");
        assert_eq!(slice(long.as_ustr(), 2, 7).to_utf8_lossy(), "cdefg");
        assert_eq!(substring(long.as_ustr(), 10, 15).to_utf8_lossy(), "klmno");
        assert_eq!(substr(long.as_ustr(), -3, None).to_utf8_lossy(), "mno");

        let bad = [0x0041u16, 0xD800u16, 0x0042u16];
        assert_eq!(UString::from_utf16(&bad), Err(1));
        assert_eq!(from_units(&bad).as_slice(), &bad[..]);
    }
}
';

    /**
        Hand-written immutable SortedMapTable / SortedSetTable runtime for
        runtime.SortedTable in sorted_table.rs:
        - Keys and values are stored in `Rc<[K]>` / `Rc<[V]>` so `clone()` is
          O(1) with zero Vec allocations.
        - `locate`, builder `get`, and builder `build` merge-sort compare by
          reference without cloning keys on every step.
    **/
    public static final SORTED_TABLE_SOURCE = '
use crate::runtime::u_string::UStr;
use crate::runtime::u_string::UString;
use std::cell::RefCell;
use std::rc::Rc;

#[derive(Clone, Copy)]
pub struct SortedTable;

impl SortedTable {
    #[inline]
    pub fn sorted_table_compare_ints(a: i32, b: i32) -> i32 {
        if a < b {
            -1
        } else if a > b {
            1
        } else {
            0
        }
    }

    #[inline]
    pub fn sorted_table_compare_strings(a: &UStr, b: &UStr) -> i32 {
        let ua = a.as_slice();
        let ub = b.as_slice();
        let end = ua.len().min(ub.len());
        let mut i = 0usize;
        while i < end {
            let ca = ua[i];
            let cb = ub[i];
            if ca != cb {
                return if ca < cb { -1 } else { 1 };
            }
            i += 1;
        }
        if ua.len() < ub.len() {
            -1
        } else if ua.len() > ub.len() {
            1
        } else {
            0
        }
    }

    #[inline]
    pub fn sorted_table_compare_rust_str(a: &String, b: &String) -> i32 {
        match a.encode_utf16().cmp(b.encode_utf16()) {
            std::cmp::Ordering::Less => -1,
            std::cmp::Ordering::Equal => 0,
            std::cmp::Ordering::Greater => 1,
        }
    }

    #[inline]
    pub fn compare_strings(a: &UStr, b: &UStr) -> i32 {
        Self::sorted_table_compare_strings(a, b)
    }

    pub fn sorted_table_map_builder<K: Clone, V: Clone>(compare: Rc<RefCell<dyn FnMut(&K, &K) -> i32>>) -> SortedMapTableBuilder<K, V> {
        SortedMapTableBuilder::<K, V>::new(Vec::new(), Vec::new(), compare)
    }

    pub fn sorted_table_set_builder<K: Clone>(compare: Rc<RefCell<dyn FnMut(&K, &K) -> i32>>) -> SortedSetTableBuilder<K> {
        SortedSetTableBuilder::<K>::new(Vec::new(), compare)
    }
}

pub enum SortedCompare<K> {
    Fn(fn(&K, &K) -> i32),
    Dyn(Rc<RefCell<dyn FnMut(&K, &K) -> i32>>),
}

impl<K> Clone for SortedCompare<K> {
    #[inline]
    fn clone(&self) -> Self {
        match self {
            Self::Fn(f) => Self::Fn(*f),
            Self::Dyn(c) => Self::Dyn(Rc::clone(c)),
        }
    }
}

#[inline]
fn sorted_table_ord_compare<K: Ord>(a: &K, b: &K) -> i32 {
    match a.cmp(b) {
        std::cmp::Ordering::Less => -1,
        std::cmp::Ordering::Equal => 0,
        std::cmp::Ordering::Greater => 1,
    }
}

pub struct SortedMapTable<K, V> {
    pub keys: Option<Rc<[K]>>,
    pub values: Option<Rc<[V]>>,
    pub compare: SortedCompare<K>,
}

impl<K, V> SortedMapTable<K, V> {
    #[inline]
    pub fn keys_slice(&self) -> &[K] {
        match &self.keys {
            Some(k) => k,
            None => &[],
        }
    }

    #[inline]
    pub fn values_slice(&self) -> &[V] {
        match &self.values {
            Some(v) => v,
            None => &[],
        }
    }
}

impl<K, V> Clone for SortedMapTable<K, V> {
    #[inline]
    fn clone(&self) -> Self {
        Self {
            keys: self.keys.as_ref().map(Rc::clone),
            values: self.values.as_ref().map(Rc::clone),
            compare: self.compare.clone(),
        }
    }
}

impl<K: PartialEq, V: PartialEq> PartialEq for SortedMapTable<K, V> {
    fn eq(&self, other: &Self) -> bool {
        self.keys_slice() == other.keys_slice() && self.values_slice() == other.values_slice()
    }
}
impl<K: Eq, V: Eq> Eq for SortedMapTable<K, V> {}
impl<K: std::fmt::Debug, V: std::fmt::Debug> std::fmt::Debug for SortedMapTable<K, V> {
    fn fmt(&self, f: &mut std::fmt::Formatter<\'_>) -> std::fmt::Result {
        f.debug_map().entries(self.keys_slice().iter().zip(self.values_slice().iter())).finish()
    }
}
impl<K: std::fmt::Display, V: std::fmt::Display> std::fmt::Display for SortedMapTable<K, V> {
    fn fmt(&self, f: &mut std::fmt::Formatter<\'_>) -> std::fmt::Result {
        let keys = self.keys_slice();
        let values = self.values_slice();
        f.write_str("{")?;
        for i in 0..keys.len() {
            if i > 0 { f.write_str(", ")?; }
            write!(f, "{}={}", keys[i], values[i])?;
        }
        f.write_str("}")
    }
}
impl<K: core::hash::Hash, V: core::hash::Hash> core::hash::Hash for SortedMapTable<K, V> {
    fn hash<H: core::hash::Hasher>(&self, state: &mut H) {
        self.keys_slice().hash(state);
        self.values_slice().hash(state);
    }
}

impl<K: Clone + Ord + \'static, V: Clone> SortedMapTable<K, V> {
    pub fn builder() -> SortedMapTableBuilder<K, V> {
        SortedMapTableBuilder {
            keys: RefCell::new(Vec::new()),
            values: RefCell::new(Vec::new()),
            compare: SortedCompare::Fn(sorted_table_ord_compare::<K>),
        }
    }
}

impl<K: Clone + Ord + \'static, V: Clone> Default for SortedMapTable<K, V> {
    fn default() -> Self {
        Self {
            keys: None,
            values: None,
            compare: SortedCompare::Fn(sorted_table_ord_compare::<K>),
        }
    }
}

impl<K: Clone, V: Clone> SortedMapTable<K, V> {
    pub fn new(keys: Vec<K>, values: Vec<V>, compare: Rc<RefCell<dyn FnMut(&K, &K) -> i32>>) -> Self {
        if keys.is_empty() {
            return Self {
                keys: None,
                values: None,
                compare: SortedCompare::Dyn(compare),
            };
        }
        Self {
            keys: Some(Rc::from(keys)),
            values: Some(Rc::from(values)),
            compare: SortedCompare::Dyn(compare),
        }
    }

    #[inline]
    pub fn get(&self, key: &K) -> Option<V> {
        let index = self.locate(key);
        if index < 0 {
            return None;
        }
        Some(self.values_slice()[usize::try_from(index).unwrap_or(0)].clone())
    }

    #[inline]
    pub fn get_ref(&self, key: &K) -> Option<&V> {
        let index = self.locate(key);
        if index < 0 {
            return None;
        }
        Some(&self.values_slice()[usize::try_from(index).unwrap_or(0)])
    }

    #[inline]
    pub fn has(&self, key: &K) -> bool {
        self.locate(key) >= 0
    }

    #[inline]
    pub fn size(&self) -> i32 {
        i32::from_ne_bytes(u32::try_from(self.keys_slice().len() & 4294967295).unwrap_or(0).to_ne_bytes())
    }

    #[inline]
    pub fn key_at(&self, index: i32) -> K {
        self.keys_slice()[usize::try_from(index).unwrap_or(0)].clone()
    }

    #[inline]
    pub fn value_at(&self, index: i32) -> V {
        self.values_slice()[usize::try_from(index).unwrap_or(0)].clone()
    }

    #[inline]
    fn locate(&self, key: &K) -> i32 {
        let keys = self.keys_slice();
        let mut low = 0usize;
        let mut high = keys.len();
        if high == 0 {
            return -1;
        }
        match &self.compare {
            SortedCompare::Fn(f) => {
                while low < high {
                    let mid = low + ((high - low) >> 1);
                    let order = f(&keys[mid], key);
                    if order < 0 {
                        low = mid + 1;
                    } else if order > 0 {
                        high = mid;
                    } else {
                        return i32::try_from(mid).unwrap_or(-1);
                    }
                }
            }
            SortedCompare::Dyn(c) => {
                let mut cmp = c.borrow_mut();
                while low < high {
                    let mid = low + ((high - low) >> 1);
                    let order = cmp(&keys[mid], key);
                    if order < 0 {
                        low = mid + 1;
                    } else if order > 0 {
                        high = mid;
                    } else {
                        return i32::try_from(mid).unwrap_or(-1);
                    }
                }
            }
        }
        -1
    }
}

impl<V: Clone> SortedMapTable<String, V> {
    #[inline]
    pub fn get_str(&self, key: &str) -> Option<V> {
        let index = self.locate_str(key);
        if index < 0 {
            return None;
        }
        Some(self.values_slice()[usize::try_from(index).unwrap_or(0)].clone())
    }

    #[inline]
    pub fn has_str(&self, key: &str) -> bool {
        self.locate_str(key) >= 0
    }

    #[inline]
    fn locate_str(&self, key: &str) -> i32 {
        match self.keys_slice().binary_search_by(|k| k.as_str().cmp(key)) {
            Ok(i) => i32::try_from(i).unwrap_or(-1),
            Err(_) => -1,
        }
    }
}

impl<K: Clone + std::fmt::Debug, V: Clone + std::fmt::Debug> SortedMapTable<K, V> {
    pub fn to_string(&self) -> UString {
        let keys = self.keys_slice();
        let values = self.values_slice();
        let mut out = UString::from("{");
        let mut i = 0usize;
        while i < keys.len() {
            if i > 0 {
                out += ", ";
            }
            out += format!("{:?}={:?}", &keys[i], &values[i]).as_str();
            i += 1;
        }
        out += "}";
        out
    }
}

impl<K: Clone + PartialEq, V: Clone + PartialEq> SortedMapTable<K, V> {
    pub fn content_equals(&self, other: SortedMapTable<K, V>) -> bool {
        let lk = self.keys_slice();
        let rk = other.keys_slice();
        if lk.len() != rk.len() {
            return false;
        }
        lk == rk && self.values_slice() == other.values_slice()
    }
}

pub struct SortedMapTableBuilder<K, V> {
    pub keys: RefCell<Vec<K>>,
    pub values: RefCell<Vec<V>>,
    pub compare: SortedCompare<K>,
}

impl<K: Clone, V: Clone> Clone for SortedMapTableBuilder<K, V> {
    fn clone(&self) -> Self {
        Self {
            keys: RefCell::new(self.keys.borrow().clone()),
            values: RefCell::new(self.values.borrow().clone()),
            compare: self.compare.clone(),
        }
    }
}

impl<K: Clone, V: Clone> SortedMapTableBuilder<K, V> {
    pub fn new(keys: Vec<K>, values: Vec<V>, compare: Rc<RefCell<dyn FnMut(&K, &K) -> i32>>) -> Self {
        Self {
            keys: RefCell::new(keys),
            values: RefCell::new(values),
            compare: SortedCompare::Dyn(compare),
        }
    }

    pub fn put(&mut self, key: &K, value: &V) {
        self.keys.borrow_mut().push((*key).clone());
        self.values.borrow_mut().push((*value).clone());
    }

    #[inline]
    pub fn reserve(&mut self, additional: usize) {
        self.keys.borrow_mut().reserve(additional);
        self.values.borrow_mut().reserve(additional);
    }

    pub fn get(&self, key: &K) -> Option<V> {
        let keys = self.keys.borrow();
        let values = self.values.borrow();
        let mut index = keys.len();
        match &self.compare {
            SortedCompare::Fn(f) => {
                while index > 0 {
                    index -= 1;
                    if f(&keys[index], key) == 0 {
                        return Some(values[index].clone());
                    }
                }
            }
            SortedCompare::Dyn(c) => {
                let mut cmp = c.borrow_mut();
                while index > 0 {
                    index -= 1;
                    if cmp(&keys[index], key) == 0 {
                        return Some(values[index].clone());
                    }
                }
            }
        }
        None
    }

    pub fn build(&self) -> SortedMapTable<K, V> {
        let keys = self.keys.borrow();
        let values = self.values.borrow();
        let total = keys.len();
        if total == 0 {
            return SortedMapTable {
                keys: None,
                values: None,
                compare: self.compare.clone(),
            };
        }
        let strictly_sorted = if total == 1 {
            true
        } else {
            let mut ok = true;
            match &self.compare {
                SortedCompare::Fn(f) => {
                    for i in 1..total {
                        if f(&keys[i - 1], &keys[i]) >= 0 {
                            ok = false;
                            break;
                        }
                    }
                }
                SortedCompare::Dyn(c) => {
                    let mut cmp = c.borrow_mut();
                    for i in 1..total {
                        if cmp(&keys[i - 1], &keys[i]) >= 0 {
                            ok = false;
                            break;
                        }
                    }
                }
            }
            ok
        };
        if strictly_sorted {
            return SortedMapTable {
                keys: Some(Rc::from(keys.as_slice())),
                values: Some(Rc::from(values.as_slice())),
                compare: self.compare.clone(),
            };
        }
        let mut order: Vec<usize> = (0..total).collect();
        let mut tmp: Vec<usize> = vec![0; total];
        let mut call_cmp = |a: &K, b: &K| -> i32 {
            match &self.compare {
                SortedCompare::Fn(f) => f(a, b),
                SortedCompare::Dyn(c) => (c.borrow_mut())(a, b),
            }
        };
        {
            let mut width = 1usize;
            while width < total {
                let step = width.saturating_mul(2);
                let mut start = 0usize;
                while start < total {
                    let mid = (start + width).min(total);
                    let end = (start + step).min(total);
                    let mut left = start;
                    let mut right = mid;
                    let mut k = start;
                    while left < mid && right < end {
                        if call_cmp(&keys[order[left]], &keys[order[right]]) > 0 {
                            tmp[k] = order[right];
                            right += 1;
                        } else {
                            tmp[k] = order[left];
                            left += 1;
                        }
                        k += 1;
                    }
                    while left < mid {
                        tmp[k] = order[left];
                        left += 1;
                        k += 1;
                    }
                    while right < end {
                        tmp[k] = order[right];
                        right += 1;
                        k += 1;
                    }
                    order[start..end].copy_from_slice(&tmp[start..end]);
                    start += step;
                }
                width = step;
            }
        }
        let mut out_keys: Vec<K> = Vec::with_capacity(total);
        let mut out_values: Vec<V> = Vec::with_capacity(total);
        {
            let mut i = 0usize;
            while i < total {
                let mut run = i;
                while run + 1 < total && call_cmp(&keys[order[run + 1]], &keys[order[i]]) == 0 {
                    run += 1;
                }
                let idx = order[run];
                out_keys.push(keys[idx].clone());
                out_values.push(values[idx].clone());
                i = run + 1;
            }
        }
        SortedMapTable {
            keys: Some(Rc::from(out_keys)),
            values: Some(Rc::from(out_values)),
            compare: self.compare.clone(),
        }
    }
}

pub struct SortedSetTable<K> {
    pub keys: Option<Rc<[K]>>,
    pub compare: SortedCompare<K>,
}

impl<K> SortedSetTable<K> {
    #[inline]
    pub fn keys_slice(&self) -> &[K] {
        match &self.keys {
            Some(k) => k,
            None => &[],
        }
    }
}

impl<K> Clone for SortedSetTable<K> {
    #[inline]
    fn clone(&self) -> Self {
        Self {
            keys: self.keys.as_ref().map(Rc::clone),
            compare: self.compare.clone(),
        }
    }
}

impl<K: PartialEq> PartialEq for SortedSetTable<K> {
    fn eq(&self, other: &Self) -> bool {
        self.keys_slice() == other.keys_slice()
    }
}
impl<K: Eq> Eq for SortedSetTable<K> {}
impl<K: std::fmt::Debug> std::fmt::Debug for SortedSetTable<K> {
    fn fmt(&self, f: &mut std::fmt::Formatter<\'_>) -> std::fmt::Result {
        f.debug_list().entries(self.keys_slice().iter()).finish()
    }
}
impl<K: std::fmt::Display> std::fmt::Display for SortedSetTable<K> {
    fn fmt(&self, f: &mut std::fmt::Formatter<\'_>) -> std::fmt::Result {
        let keys = self.keys_slice();
        f.write_str("[")?;
        for i in 0..keys.len() {
            if i > 0 { f.write_str(", ")?; }
            write!(f, "{}", keys[i])?;
        }
        f.write_str("]")
    }
}
impl<K: core::hash::Hash> core::hash::Hash for SortedSetTable<K> {
    fn hash<H: core::hash::Hasher>(&self, state: &mut H) {
        self.keys_slice().hash(state);
    }
}

impl<K: Clone + Ord + \'static> SortedSetTable<K> {
    pub fn builder() -> SortedSetTableBuilder<K> {
        SortedSetTableBuilder {
            keys: RefCell::new(Vec::new()),
            compare: SortedCompare::Fn(sorted_table_ord_compare::<K>),
        }
    }
}

impl<K: Clone + Ord + \'static> Default for SortedSetTable<K> {
    fn default() -> Self {
        Self {
            keys: None,
            compare: SortedCompare::Fn(sorted_table_ord_compare::<K>),
        }
    }
}

impl<K: Clone> SortedSetTable<K> {
    pub fn new(keys: Vec<K>, compare: Rc<RefCell<dyn FnMut(&K, &K) -> i32>>) -> Self {
        let keys = if keys.is_empty() { None } else { Some(Rc::from(keys)) };
        Self {
            keys,
            compare: SortedCompare::Dyn(compare),
        }
    }

    #[inline]
    pub fn has(&self, key: &K) -> bool {
        self.locate(key) >= 0
    }

    #[inline]
    pub fn size(&self) -> i32 {
        i32::from_ne_bytes(u32::try_from(self.keys_slice().len() & 4294967295).unwrap_or(0).to_ne_bytes())
    }

    #[inline]
    pub fn at(&self, index: i32) -> K {
        self.keys_slice()[usize::try_from(index).unwrap_or(0)].clone()
    }

    #[inline]
    fn locate(&self, key: &K) -> i32 {
        let keys = self.keys_slice();
        let mut low = 0usize;
        let mut high = keys.len();
        match &self.compare {
            SortedCompare::Fn(f) => {
                while low < high {
                    let mid = low + ((high - low) >> 1);
                    let order = f(&keys[mid], key);
                    if order < 0 {
                        low = mid + 1;
                    } else if order > 0 {
                        high = mid;
                    } else {
                        return i32::try_from(mid).unwrap_or(-1);
                    }
                }
            }
            SortedCompare::Dyn(c) => {
                let mut cmp = c.borrow_mut();
                while low < high {
                    let mid = low + ((high - low) >> 1);
                    let order = cmp(&keys[mid], key);
                    if order < 0 {
                        low = mid + 1;
                    } else if order > 0 {
                        high = mid;
                    } else {
                        return i32::try_from(mid).unwrap_or(-1);
                    }
                }
            }
        }
        -1
    }
}

impl SortedSetTable<String> {
    #[inline]
    pub fn has_str(&self, key: &str) -> bool {
        self.keys_slice().binary_search_by(|k| k.as_str().cmp(key)).is_ok()
    }
}

impl<K: Clone + std::fmt::Debug> SortedSetTable<K> {
    pub fn to_string(&self) -> UString {
        let keys = self.keys_slice();
        let mut out = UString::from("[");
        let mut i = 0usize;
        while i < keys.len() {
            if i > 0 {
                out += ", ";
            }
            out += format!("{:?}", &keys[i]).as_str();
            i += 1;
        }
        out += "]";
        out
    }
}

impl<K: Clone + PartialEq> SortedSetTable<K> {
    pub fn content_equals(&self, other: SortedSetTable<K>) -> bool {
        self.keys_slice() == other.keys_slice()
    }
}

pub struct SortedSetTableBuilder<K> {
    pub keys: RefCell<Vec<K>>,
    pub compare: SortedCompare<K>,
}

impl<K: Clone> Clone for SortedSetTableBuilder<K> {
    fn clone(&self) -> Self {
        Self {
            keys: RefCell::new(self.keys.borrow().clone()),
            compare: self.compare.clone(),
        }
    }
}

impl<K: Clone> SortedSetTableBuilder<K> {
    pub fn new(keys: Vec<K>, compare: Rc<RefCell<dyn FnMut(&K, &K) -> i32>>) -> Self {
        Self {
            keys: RefCell::new(keys),
            compare: SortedCompare::Dyn(compare),
        }
    }

    pub fn put(&mut self, key: &K) {
        self.keys.borrow_mut().push((*key).clone());
    }

    #[inline]
    pub fn reserve(&mut self, additional: usize) {
        self.keys.borrow_mut().reserve(additional);
    }

    pub fn build(&self) -> SortedSetTable<K> {
        let keys = self.keys.borrow();
        let total = keys.len();
        if total == 0 {
            return SortedSetTable {
                keys: None,
                compare: self.compare.clone(),
            };
        }
        let strictly_sorted = if total == 1 {
            true
        } else {
            let mut ok = true;
            match &self.compare {
                SortedCompare::Fn(f) => {
                    for i in 1..total {
                        if f(&keys[i - 1], &keys[i]) >= 0 {
                            ok = false;
                            break;
                        }
                    }
                }
                SortedCompare::Dyn(c) => {
                    let mut cmp = c.borrow_mut();
                    for i in 1..total {
                        if cmp(&keys[i - 1], &keys[i]) >= 0 {
                            ok = false;
                            break;
                        }
                    }
                }
            }
            ok
        };
        if strictly_sorted {
            return SortedSetTable {
                keys: Some(Rc::from(keys.as_slice())),
                compare: self.compare.clone(),
            };
        }
        let mut order: Vec<usize> = (0..total).collect();
        let mut tmp: Vec<usize> = vec![0; total];
        let mut call_cmp = |a: &K, b: &K| -> i32 {
            match &self.compare {
                SortedCompare::Fn(f) => f(a, b),
                SortedCompare::Dyn(c) => (c.borrow_mut())(a, b),
            }
        };
        {
            let mut width = 1usize;
            while width < total {
                let step = width.saturating_mul(2);
                let mut start = 0usize;
                while start < total {
                    let mid = (start + width).min(total);
                    let end = (start + step).min(total);
                    let mut left = start;
                    let mut right = mid;
                    let mut k = start;
                    while left < mid && right < end {
                        if call_cmp(&keys[order[left]], &keys[order[right]]) > 0 {
                            tmp[k] = order[right];
                            right += 1;
                        } else {
                            tmp[k] = order[left];
                            left += 1;
                        }
                        k += 1;
                    }
                    while left < mid {
                        tmp[k] = order[left];
                        left += 1;
                        k += 1;
                    }
                    while right < end {
                        tmp[k] = order[right];
                        right += 1;
                        k += 1;
                    }
                    order[start..end].copy_from_slice(&tmp[start..end]);
                    start += step;
                }
                width = step;
            }
        }
        let mut out_keys: Vec<K> = Vec::with_capacity(total);
        {
            let mut i = 0usize;
            while i < total {
                let mut run = i;
                while run + 1 < total && call_cmp(&keys[order[run + 1]], &keys[order[i]]) == 0 {
                    run += 1;
                }
                out_keys.push(keys[order[run]].clone());
                i = run + 1;
            }
        }
        SortedSetTable {
            keys: Some(Rc::from(out_keys)),
            compare: self.compare.clone(),
        }
    }
}

#[cfg(test)]
mod sorted_table_sharing_tests {
    use super::*;

    fn str_cmp() -> Rc<RefCell<dyn FnMut(&UString, &UString) -> i32>> {
        Rc::new(RefCell::new(|a: &UString, b: &UString| {
            SortedTable::sorted_table_compare_strings(a.as_ustr(), b.as_ustr())
        }))
    }

    fn int_cmp() -> Rc<RefCell<dyn FnMut(&i32, &i32) -> i32>> {
        Rc::new(RefCell::new(|a: &i32, b: &i32| {
            SortedTable::sorted_table_compare_ints(*a, *b)
        }))
    }

    #[test]
    fn sorted_table_compare_parity() {
        assert_eq!(SortedTable::sorted_table_compare_ints(-5, 3), -1);
        assert_eq!(SortedTable::sorted_table_compare_ints(3, -5), 1);
        assert_eq!(SortedTable::sorted_table_compare_ints(7, 7), 0);

        assert_eq!(SortedTable::sorted_table_compare_strings(UString::from("a").as_ustr(), UString::from("ab").as_ustr()), -1);
        assert_eq!(SortedTable::sorted_table_compare_strings(UString::from("ab").as_ustr(), UString::from("a").as_ustr()), 1);
        assert_eq!(SortedTable::sorted_table_compare_strings(UString::from("ab").as_ustr(), UString::from("ab").as_ustr()), 0);

        // UTF-16 code-unit order: astral lead surrogate (0xD83D) sorts before BMP >= 0xE000 (0xFF21).
        let astral = UString::from("\u{1F600}");
        let fullwidth = UString::from("\u{FF21}");
        assert_eq!(SortedTable::sorted_table_compare_strings(astral.as_ustr(), fullwidth.as_ustr()), -1);
        assert_eq!(SortedTable::sorted_table_compare_strings(fullwidth.as_ustr(), astral.as_ustr()), 1);
    }

    #[test]
    fn sorted_map_table_clone_is_o1_shared_and_dedups_last_put() {
        let mut b = SortedTable::sorted_table_map_builder::<UString, i32>(str_cmp());
        b.put(&UString::from("b"), &1);
        b.put(&UString::from("a"), &2);
        b.put(&UString::from("b"), &3);
        assert_eq!(b.get(&UString::from("b")), Some(3));
        assert_eq!(b.get(&UString::from("missing")), None);

        // Cloned builder mutates independently without altering original builder or built table.
        let mut b_branch = b.clone();
        b_branch.put(&UString::from("c"), &9);
        b_branch.put(&UString::from("a"), &99);

        let t1 = b.build();
        let t2 = t1.clone();
        let t_branch = b_branch.build();

        assert!(match (&t1.keys, &t2.keys) {
            (Some(a), Some(b)) => Rc::ptr_eq(a, b),
            _ => false,
        });
        assert!(match (&t1.values, &t2.values) {
            (Some(a), Some(b)) => Rc::ptr_eq(a, b),
            _ => false,
        });
        assert!(match (&t1.compare, &t2.compare) {
            (SortedCompare::Dyn(a), SortedCompare::Dyn(b)) => Rc::ptr_eq(a, b),
            (SortedCompare::Fn(a), SortedCompare::Fn(b)) => std::ptr::fn_addr_eq(*a, *b),
            _ => false,
        });
        assert_eq!(t1.size(), 2);
        assert_eq!(t1.key_at(0), UString::from("a"));
        assert_eq!(t1.value_at(0), 2);
        assert_eq!(t1.key_at(1), UString::from("b"));
        assert_eq!(t1.value_at(1), 3);
        assert!(t1.has(&UString::from("a")));
        assert!(!t1.has(&UString::from("c")));
        assert_eq!(t1.get(&UString::from("a")), Some(2));
        assert_eq!(t1.get(&UString::from("b")), Some(3));
        assert_eq!(t1.get(&UString::from("c")), None);
        assert!(t1.content_equals(t2));
        assert!(!t1.content_equals(t_branch.clone()));
        assert_eq!(t_branch.size(), 3);
        assert_eq!(t_branch.get(&UString::from("a")), Some(99));
        assert_eq!(t_branch.get(&UString::from("c")), Some(9));

        let empty = SortedTable::sorted_table_map_builder::<UString, i32>(str_cmp()).build();
        assert_eq!(empty.size(), 0);
        assert!(!empty.has(&UString::from("a")));
        assert_eq!(empty.get(&UString::from("a")), None);
        assert_eq!(empty.to_string(), UString::from("{}"));
    }

    #[test]
    fn sorted_map_table_content_equals_checks_keys_and_values() {
        let mut b1 = SortedTable::sorted_table_map_builder::<i32, i32>(int_cmp());
        b1.put(&2, &20);
        b1.put(&1, &10);
        let t1 = b1.build();

        let mut b2 = SortedTable::sorted_table_map_builder::<i32, i32>(int_cmp());
        b2.put(&1, &10);
        b2.put(&2, &20);
        let t2 = b2.build();
        assert!(t1.content_equals(t2));

        let mut b3 = SortedTable::sorted_table_map_builder::<i32, i32>(int_cmp());
        b3.put(&1, &10);
        b3.put(&2, &21);
        assert!(!t1.content_equals(b3.build()));

        let mut b4 = SortedTable::sorted_table_map_builder::<i32, i32>(int_cmp());
        b4.put(&1, &10);
        b4.put(&3, &20);
        assert!(!t1.content_equals(b4.build()));
    }

    #[test]
    fn sorted_set_table_clone_is_o1_shared_and_dedups() {
        let mut b = SortedTable::sorted_table_set_builder::<i32>(int_cmp());
        b.put(&3);
        b.put(&-1);
        b.put(&3);
        b.put(&2);

        let mut b_branch = b.clone();
        b_branch.put(&10);

        let s1 = b.build();
        let s2 = s1.clone();
        let s_branch = b_branch.build();

        assert!(match (&s1.keys, &s2.keys) {
            (Some(a), Some(b)) => Rc::ptr_eq(a, b),
            _ => false,
        });
        assert!(match (&s1.compare, &s2.compare) {
            (SortedCompare::Dyn(a), SortedCompare::Dyn(b)) => Rc::ptr_eq(a, b),
            (SortedCompare::Fn(a), SortedCompare::Fn(b)) => std::ptr::fn_addr_eq(*a, *b),
            _ => false,
        });
        assert_eq!(s1.size(), 3);
        assert_eq!(s1.at(0), -1);
        assert_eq!(s1.at(1), 2);
        assert_eq!(s1.at(2), 3);
        assert!(s1.has(&2));
        assert!(!s1.has(&4));
        assert!(!s1.has(&10));
        assert!(s1.content_equals(s2));
        assert!(!s1.content_equals(s_branch.clone()));
        assert_eq!(s_branch.size(), 4);
        assert!(s_branch.has(&10));

        let empty = SortedTable::sorted_table_set_builder::<i32>(int_cmp()).build();
        assert_eq!(empty.size(), 0);
        assert!(!empty.has(&0));
        assert_eq!(empty.to_string(), UString::from("[]"));
    }
}
';

    /**
        Business ABI adapter appended to the compiled runtime.Graphemes
        class in graphemes.rs
        (docs/specs/stdlib/11-grapheme-clusters.md). The boundary vector
        of boundaries crosses whole from the resident i32 domain into the
        business u32 domain; Array results have no call-site cast
        machinery, so the adapter casts each element once here, the
        pattern of USTRING_ABI_SOURCE above.
    **/
    public static final GRAPHEMES_ABI_SOURCE = '
// Business ABI adapter over the resident Graphemes class: the boundary
// vector crosses whole from the resident i32 domain into the business
// u32 domain, element by element. Every scalar operation keeps its
// call-site cast and does not pass through here.
pub fn boundaries(s: &UStr) -> Vec<u32> {
    let mut out = Vec::new();
    for unit in Graphemes::graphemes_boundaries(s) {
        out.push(u32::try_from(unit).unwrap_or(0));
    }
    out
}
';

    /**
        Zero-unsafe, Send + Sync immutable shared slice backing std.ReadOnlyArray<T>.
        Empty values allocate nothing (None); clones are O(1) atomic refcount bumps.
    **/
    public static final SHARED_SLICE_SOURCE = '
use std::cmp::Ordering;
use std::fmt;
use std::hash::{Hash, Hasher};
use std::ops::Deref;
use std::sync::Arc;

pub struct SharedSlice<T>(Option<Arc<Vec<T>>>);

const _: () = assert!(std::mem::size_of::<SharedSlice<i32>>() == 8);

impl<T> Clone for SharedSlice<T> {
    #[inline]
    fn clone(&self) -> Self {
        match &self.0 {
            None => Self(None),
            Some(arc) => Self(Some(Arc::clone(arc))),
        }
    }
}

impl<T> Default for SharedSlice<T> {
    #[inline]
    fn default() -> Self {
        Self(None)
    }
}

impl<T: std::fmt::Display> std::fmt::Display for SharedSlice<T> {
    fn fmt(&self, f: &mut std::fmt::Formatter<\'_>) -> std::fmt::Result {
        f.write_str("[")?;
        if let Some(arc) = &self.0 {
            for (i, item) in arc.iter().enumerate() {
                if i > 0 { f.write_str(", ")?; }
                write!(f, "{}", item)?;
            }
        }
        f.write_str("]")
    }
}

impl<T> SharedSlice<T> {
    #[inline]
    pub const fn new() -> Self {
        Self(None)
    }

    #[inline]
    pub fn from_vec(v: Vec<T>) -> Self {
        if v.is_empty() {
            Self(None)
        } else {
            Self(Some(Arc::new(v)))
        }
    }

    #[inline]
    pub fn from_slice(s: &[T]) -> Self
    where
        T: Clone,
    {
        if s.is_empty() {
            Self(None)
        } else {
            Self(Some(Arc::new(s.to_vec())))
        }
    }

    #[inline]
    pub fn as_slice(&self) -> &[T] {
        match &self.0 {
            None => &[],
            Some(arc) => arc.as_slice(),
        }
    }

    #[inline]
    pub fn to_vec(&self) -> Vec<T>
    where
        T: Clone,
    {
        self.as_slice().to_vec()
    }

    #[inline]
    pub fn len(&self) -> usize {
        self.as_slice().len()
    }

    #[inline]
    pub fn is_empty(&self) -> bool {
        self.as_slice().is_empty()
    }

    #[inline]
    pub fn ptr_eq(&self, other: &Self) -> bool {
        match (&self.0, &other.0) {
            (None, None) => true,
            (Some(a), Some(b)) => Arc::ptr_eq(a, b),
            _ => false,
        }
    }
}

impl<T> Deref for SharedSlice<T> {
    type Target = [T];

    #[inline]
    fn deref(&self) -> &[T] {
        self.as_slice()
    }
}

impl<T> AsRef<[T]> for SharedSlice<T> {
    #[inline]
    fn as_ref(&self) -> &[T] {
        self.as_slice()
    }
}

impl<T: fmt::Debug> fmt::Debug for SharedSlice<T> {
    fn fmt(&self, f: &mut fmt::Formatter<\'_>) -> fmt::Result {
        fmt::Debug::fmt(self.as_slice(), f)
    }
}

impl<T: PartialEq> PartialEq for SharedSlice<T> {
    #[inline]
    fn eq(&self, other: &Self) -> bool {
        self.as_slice() == other.as_slice()
    }
}

impl<T: Eq> Eq for SharedSlice<T> {}

impl<T: PartialOrd> PartialOrd for SharedSlice<T> {
    #[inline]
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        self.as_slice().partial_cmp(other.as_slice())
    }
}

impl<T: Ord> Ord for SharedSlice<T> {
    #[inline]
    fn cmp(&self, other: &Self) -> Ordering {
        self.as_slice().cmp(other.as_slice())
    }
}

impl<T: Hash> Hash for SharedSlice<T> {
    #[inline]
    fn hash<H: Hasher>(&self, state: &mut H) {
        self.as_slice().hash(state);
    }
}

impl<T: PartialEq> PartialEq<Vec<T>> for SharedSlice<T> {
    #[inline]
    fn eq(&self, other: &Vec<T>) -> bool {
        self.as_slice() == other.as_slice()
    }
}

impl<T: PartialEq> PartialEq<SharedSlice<T>> for Vec<T> {
    #[inline]
    fn eq(&self, other: &SharedSlice<T>) -> bool {
        self.as_slice() == other.as_slice()
    }
}

impl<T: PartialEq> PartialEq<[T]> for SharedSlice<T> {
    #[inline]
    fn eq(&self, other: &[T]) -> bool {
        self.as_slice() == other
    }
}

impl<T: PartialEq> PartialEq<&[T]> for SharedSlice<T> {
    #[inline]
    fn eq(&self, other: &&[T]) -> bool {
        self.as_slice() == *other
    }
}

impl<T> From<Vec<T>> for SharedSlice<T> {
    #[inline]
    fn from(v: Vec<T>) -> Self {
        Self::from_vec(v)
    }
}

impl<T: Clone> From<&[T]> for SharedSlice<T> {
    #[inline]
    fn from(s: &[T]) -> Self {
        Self::from_slice(s)
    }
}

impl<\'a, T> IntoIterator for &\'a SharedSlice<T> {
    type Item = &\'a T;
    type IntoIter = std::slice::Iter<\'a, T>;

    #[inline]
    fn into_iter(self) -> Self::IntoIter {
        self.as_slice().iter()
    }
}

impl<T: Clone> IntoIterator for SharedSlice<T> {
    type Item = T;
    type IntoIter = std::vec::IntoIter<T>;

    #[inline]
    fn into_iter(self) -> Self::IntoIter {
        self.to_vec().into_iter()
    }
}

#[cfg(test)]
mod tests {
    use super::SharedSlice;

    fn assert_send_sync<T: Send + Sync>() {}

    #[test]
    fn shared_slice_is_send_sync() {
        assert_send_sync::<SharedSlice<i32>>();
        assert_send_sync::<SharedSlice<String>>();
    }

    #[test]
    fn empty_is_zero_alloc_and_equal() {
        let a: SharedSlice<i32> = SharedSlice::new();
        let b: SharedSlice<i32> = SharedSlice::default();
        let c: SharedSlice<i32> = SharedSlice::from_vec(Vec::new());
        let d: SharedSlice<i32> = SharedSlice::from_slice(&[]);
        assert!(a.is_empty());
        assert_eq!(a.len(), 0);
        assert_eq!(a, b);
        assert_eq!(a, c);
        assert_eq!(a, d);
        assert!(a.ptr_eq(&b));
        assert!(a.ptr_eq(&c));
        assert!(a.ptr_eq(&d));
    }

    #[test]
    fn clone_shares_buffer_o1() {
        let a = SharedSlice::from_vec(vec![10, 20, 30]);
        let b = a.clone();
        assert!(a.ptr_eq(&b));
        assert_eq!(a.len(), 3);
        assert_eq!(a[0], 10);
        assert_eq!(b[2], 30);
        assert_eq!(a, b);
        assert_eq!(a, vec![10, 20, 30]);
        assert_eq!(a, &[10, 20, 30][..]);
        let mut sum = 0;
        for item in &b {
            sum += *item;
        }
        assert_eq!(sum, 60);
    }

    #[test]
    fn from_slice_and_to_vec_roundtrip() {
        let src = [1i32, 2, 3, 4];
        let shared = SharedSlice::from_slice(&src);
        let owned = shared.to_vec();
        assert_eq!(owned, vec![1, 2, 3, 4]);
    }
}
';

    public static final EREG_SOURCE = '
use crate::runtime::u_string::{UStr, UString};

#[derive(Debug, Clone, PartialEq)]
pub struct EReg {
    pattern: String,
    global: bool,
    ignore_case: bool,
}

impl EReg {
    pub fn new(pattern: &UStr, opt: &UStr) -> Self {
        let opt_s = opt.to_utf8_lossy();
        Self {
            pattern: pattern.to_utf8_lossy(),
            global: opt_s.contains("g"),
            ignore_case: opt_s.contains("i"),
        }
    }

    pub fn is_match(&self, s: &UStr) -> bool {
        let text = s.to_utf8_lossy();
        let pat = self.pattern.as_str();
        let anchored_start = pat.starts_with(\'^\');
        let anchored_end = pat.ends_with(\'$\') && !pat.ends_with("\\\\$");
        let core = &pat[usize::from(anchored_start)..pat.len() - usize::from(anchored_end)];
        let chars: Vec<char> = text.chars().collect();
        let pchars: Vec<char> = core.chars().collect();
        if anchored_start {
            self.match_here(&pchars, 0, &chars, 0, anchored_end).is_some()
        } else {
            (0..=chars.len()).any(|i| self.match_here(&pchars, 0, &chars, i, anchored_end).is_some())
        }
    }

    pub fn replace(&self, s: &UStr, by: &UStr) -> UString {
        let text = s.to_utf8_lossy();
        let repl = by.to_utf8_lossy();
        let pat = self.pattern.as_str();
        let anchored_start = pat.starts_with(\'^\');
        let anchored_end = pat.ends_with(\'$\') && !pat.ends_with("\\\\$");
        let core = &pat[usize::from(anchored_start)..pat.len() - usize::from(anchored_end)];
        let chars: Vec<char> = text.chars().collect();
        let pchars: Vec<char> = core.chars().collect();
        let mut out = String::new();
        let mut i = 0;
        let mut replaced = false;
        while i <= chars.len() {
            if (!replaced || self.global) && (!anchored_start || i == 0) {
                if let Some(end) = self.match_here(&pchars, 0, &chars, i, anchored_end) {
                    out.push_str(&repl);
                    replaced = true;
                    if end > i {
                        i = end;
                        continue;
                    }
                    if i < chars.len() {
                        out.push(chars[i]);
                    }
                    i += 1;
                    continue;
                }
            }
            if i < chars.len() {
                out.push(chars[i]);
            }
            i += 1;
        }
        UString::from(out.as_str())
    }

    fn match_here(&self, pat: &[char], pi: usize, text: &[char], ti: usize, anchored_end: bool) -> Option<usize> {
        if pi >= pat.len() {
            return if !anchored_end || ti == text.len() { Some(ti) } else { None };
        }
        if pat[pi] == \'(\' {
            if let Some((close, alts)) = Self::parse_group(pat, pi) {
                let (quant, next_pi) = Self::parse_quant(pat, close + 1);
                return self.match_group(&alts, quant, pat, next_pi, text, ti, anchored_end);
            }
        }
        let (atom_end, atom) = Self::parse_atom(pat, pi);
        let (quant, next_pi) = Self::parse_quant(pat, atom_end);
        match quant {
            \'*\' => {
                let mut cur = ti;
                let mut stops = vec![ti];
                while cur < text.len() && self.atom_matches(&atom, text[cur]) {
                    cur += 1;
                    stops.push(cur);
                }
                for s in stops.into_iter().rev() {
                    if let Some(end) = self.match_here(pat, next_pi, text, s, anchored_end) {
                        return Some(end);
                    }
                }
                None
            }
            \'+\' => {
                let mut cur = ti;
                let mut stops = Vec::new();
                while cur < text.len() && self.atom_matches(&atom, text[cur]) {
                    cur += 1;
                    stops.push(cur);
                }
                for s in stops.into_iter().rev() {
                    if let Some(end) = self.match_here(pat, next_pi, text, s, anchored_end) {
                        return Some(end);
                    }
                }
                None
            }
            \'?\' => {
                if ti < text.len() && self.atom_matches(&atom, text[ti]) {
                    if let Some(end) = self.match_here(pat, next_pi, text, ti + 1, anchored_end) {
                        return Some(end);
                    }
                }
                self.match_here(pat, next_pi, text, ti, anchored_end)
            }
            _ => {
                if ti < text.len() && self.atom_matches(&atom, text[ti]) {
                    self.match_here(pat, next_pi, text, ti + 1, anchored_end)
                } else {
                    None
                }
            }
        }
    }

    fn match_group(&self, alts: &[Vec<char>], quant: char, pat: &[char], next_pi: usize, text: &[char], ti: usize, anchored_end: bool) -> Option<usize> {
        if quant == \'?\' {
            for alt in alts {
                if let Some(mid) = self.match_here(alt, 0, text, ti, false) {
                    if let Some(end) = self.match_here(pat, next_pi, text, mid, anchored_end) {
                        return Some(end);
                    }
                }
            }
            return self.match_here(pat, next_pi, text, ti, anchored_end);
        }
        for alt in alts {
            if let Some(mid) = self.match_here(alt, 0, text, ti, false) {
                if let Some(end) = self.match_here(pat, next_pi, text, mid, anchored_end) {
                    return Some(end);
                }
            }
        }
        None
    }

    fn parse_group(pat: &[char], start: usize) -> Option<(usize, Vec<Vec<char>>)> {
        let mut depth = 0usize;
        let mut alts = Vec::new();
        let mut cur = Vec::new();
        let mut i = start;
        let mut in_class = false;
        while i < pat.len() {
            let c = pat[i];
            if c == \'\\\\\' && i + 1 < pat.len() {
                if depth > 0 {
                    cur.push(c);
                    cur.push(pat[i + 1]);
                }
                i += 2;
                continue;
            }
            if c == \'[\' {
                in_class = true;
            } else if c == \']\' {
                in_class = false;
            }
            if !in_class {
                if c == \'(\' {
                    if depth > 0 {
                        cur.push(c);
                    }
                    depth += 1;
                    i += 1;
                    continue;
                }
                if c == \')\' {
                    depth = depth.saturating_sub(1);
                    if depth == 0 {
                        alts.push(cur);
                        return Some((i, alts));
                    }
                    cur.push(c);
                    i += 1;
                    continue;
                }
                if c == \'|\' && depth == 1 {
                    alts.push(cur);
                    cur = Vec::new();
                    i += 1;
                    continue;
                }
            }
            if depth > 0 {
                cur.push(c);
            }
            i += 1;
        }
        None
    }

    fn parse_quant(pat: &[char], pi: usize) -> (char, usize) {
        if pi < pat.len() && (pat[pi] == \'*\' || pat[pi] == \'+\' || pat[pi] == \'?\') {
            (pat[pi], pi + 1)
        } else {
            (\' \', pi)
        }
    }

    fn parse_atom(pat: &[char], pi: usize) -> (usize, (bool, bool, Vec<(char, char)>)) {
        if pat[pi] == \'\\\\\' && pi + 1 < pat.len() {
            return (pi + 2, (false, false, vec![(pat[pi + 1], pat[pi + 1])]));
        }
        if pat[pi] == \'.\' {
            return (pi + 1, (true, false, Vec::new()));
        }
        if pat[pi] == \'[\' {
            let mut i = pi + 1;
            let mut negated = false;
            if i < pat.len() && pat[i] == \'^\' {
                negated = true;
                i += 1;
            }
            let mut ranges = Vec::new();
            while i < pat.len() && pat[i] != \']\' {
                let start_c = if pat[i] == \'\\\\\' && i + 1 < pat.len() {
                    i += 1;
                    pat[i]
                } else {
                    pat[i]
                };
                if i + 2 < pat.len() && pat[i + 1] == \'-\' && pat[i + 2] != \']\' {
                    let end_c = pat[i + 2];
                    ranges.push((start_c, end_c));
                    i += 3;
                } else {
                    ranges.push((start_c, start_c));
                    i += 1;
                }
            }
            if i < pat.len() {
                i += 1;
            }
            return (i, (false, negated, ranges));
        }
        (pi + 1, (false, false, vec![(pat[pi], pat[pi])]))
    }

    fn atom_matches(&self, atom: &(bool, bool, Vec<(char, char)>), ch: char) -> bool {
        if atom.0 {
            return ch != \'\\n\';
        }
        let c = if self.ignore_case { ch.to_ascii_lowercase() } else { ch };
        let mut hit = false;
        for &(lo, hi) in &atom.2 {
            let l = if self.ignore_case { lo.to_ascii_lowercase() } else { lo };
            let h = if self.ignore_case { hi.to_ascii_lowercase() } else { hi };
            if c >= l && c <= h {
                hit = true;
                break;
            }
        }
        if atom.1 { !hit } else { hit }
    }
}
';
}
